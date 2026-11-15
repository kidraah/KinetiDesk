// KinetiServices — multi-signal project inference and session clustering.
//
// Pure and deterministic: no global state; filesystem lookups are memoised per call in a
// throwaway resolver. Weights come from `InferenceSignal.weight` (editor/document 0.45,
// terminal/git 0.35, title/browser 0.20); a candidate's score is the sum over the three
// families of the best evidence of that family, clamped to 0…1.
import Foundation
import KinetiModels

public struct ProjectInferenceEngine: ProjectInferring {
    /// Reject paths inside temporary trees (`/var/folders/…/T`, `/tmp`) — scratch clones and
    /// tool sandboxes there are never real projects. Tests that build fixture repos in the temp
    /// directory pass `false`.
    public let ignoresTemporaryDirectories: Bool

    public init(ignoresTemporaryDirectories: Bool = true) {
        self.ignoresTemporaryDirectories = ignoresTemporaryDirectories
    }

    // MARK: ProjectInferring

    public func infer(_ signals: InferenceSignals, knownProjects: [DetectedProject]) -> ProjectInference {
        Inference(resolver: Resolver(ignoresTemp: ignoresTemporaryDirectories), known: knownProjects).run(signals)
    }

    public func discoverProject(forPath path: String) -> DetectedProject? {
        guard let root = Resolver(ignoresTemp: ignoresTemporaryDirectories).root(forPath: path) else { return nil }
        return DetectedProject(name: Resolver.name(ofRoot: root.path), rootPath: root.path)
    }

    /// Spans shorter than this with no signal are absorbed into the surrounding session.
    static let neutralSpan: TimeInterval = 120
    /// Title-only evidence (≤ this confidence) is too weak to flip a running session.
    static let weakConfidence = 0.3
    /// Sessions shorter than this are dropped unless they carry a project.
    static let minimumSession: TimeInterval = 60

    public func clusterSessions(_ events: [ActivityEvent], knownProjects: [DetectedProject],
                                gap: TimeInterval) -> [ActivitySession] {
        let inference = Inference(resolver: Resolver(ignoresTemp: ignoresTemporaryDirectories), known: knownProjects)
        let ordered = events.enumerated().sorted {
            $0.element.start != $1.element.start ? $0.element.start < $1.element.start : $0.offset < $1.offset
        }.map(\.element)

        var finished: [ActivitySession] = []
        var current: SessionBuilder?

        func close() {
            if let built = current?.build(), built.duration >= Self.minimumSession || built.projectName != nil {
                finished.append(built)
            }
            current = nil
        }

        for event in ordered {
            guard event.kind == .focus else { close(); continue }

            let signals = InferenceSignals(events: [event])
            let result = signals.isEmpty ? ProjectInference.none : inference.run(signals)
            let duration = event.duration

            if let c = current, event.start.timeIntervalSince(c.end) > gap { close() }

            guard var builder = current else {
                current = SessionBuilder(first: event, inference: result)
                continue
            }

            let project = result.projectName
            let isNeutral = project == nil
                || (result.confidence <= Self.weakConfidence && builder.project != nil && project != builder.project
                    && duration < Self.neutralSpan)

            if isNeutral {
                if duration < Self.neutralSpan || builder.project == nil {
                    builder.add(event, inference: nil)
                    current = builder
                } else {
                    close()
                    current = SessionBuilder(first: event, inference: result)
                }
            } else if builder.project == nil {
                // A short unattributed lead-in adopts the first project that shows up; a long one stays separate.
                if builder.duration < Self.neutralSpan {
                    builder.add(event, inference: result)
                    current = builder
                } else {
                    close()
                    current = SessionBuilder(first: event, inference: result)
                }
            } else if project == builder.project {
                builder.add(event, inference: result)
                current = builder
            } else {
                close()
                current = SessionBuilder(first: event, inference: result)
            }
        }
        close()
        return finished
    }
}

// MARK: - Session accumulation

private struct SessionBuilder {
    private(set) var start: Date
    private(set) var end: Date
    private(set) var project: String?
    private var eventIDs: [UUID] = []
    private let id: UUID
    private var bundleSeconds: [String: TimeInterval] = [:]
    private var bundleOrder: [String] = []
    private var bundleNames: [String: String] = [:]
    private var weightedConfidence = 0.0
    private var weight = 0.0
    private var bestEvidenceConfidence = -1.0
    private var evidence: [InferenceEvidence] = []

    init(first event: ActivityEvent, inference: ProjectInference) {
        start = event.start; end = event.end; id = event.id
        add(event, inference: inference.projectName == nil ? nil : inference)
    }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    mutating func add(_ event: ActivityEvent, inference: ProjectInference?) {
        eventIDs.append(event.id)
        end = max(end, event.end)
        start = min(start, event.start)
        if bundleSeconds[event.bundleID] == nil { bundleOrder.append(event.bundleID); bundleNames[event.bundleID] = event.appName }
        bundleSeconds[event.bundleID, default: 0] += event.duration
        guard let inference, let name = inference.projectName else { return }
        if project == nil { project = name }
        let w = max(event.duration, 1)
        weightedConfidence += inference.confidence * w
        weight += w
        if inference.confidence > bestEvidenceConfidence {
            bestEvidenceConfidence = inference.confidence
            evidence = inference.evidence
        }
    }

    func build() -> ActivitySession {
        let ranked = bundleOrder.enumerated().sorted {
            let a = bundleSeconds[$0.element] ?? 0, b = bundleSeconds[$1.element] ?? 0
            return a != b ? a > b : $0.offset < $1.offset
        }.map(\.element)
        return ActivitySession(
            id: id, start: start, end: end, projectName: project,
            confidence: weight > 0 ? (weightedConfidence / weight * 10_000).rounded() / 10_000 : 0,
            evidence: evidence, dominantBundleIDs: ranked, dominantAppNames: ranked.map { bundleNames[$0] ?? $0 },
            eventIDs: eventIDs, isUserOverride: false)
    }
}

// MARK: - Filesystem project-root resolution (per call, not shared across threads)

private final class Resolver {
    struct Root: Hashable {
        let path: String
        let isGit: Bool
    }

    private let fm = FileManager.default
    private let home = KinetiPaths.expand("~")
    private let ignoresTemp: Bool

    init(ignoresTemp: Bool) { self.ignoresTemp = ignoresTemp }

    /// Temporary trees whose contents are never treated as projects.
    private static let temporaryPrefixes: [String] = {
        var out = ["/var/folders/", "/private/var/folders/", "/tmp/", "/private/tmp/"]
        let t = (NSTemporaryDirectory() as NSString).standardizingPath
        if !t.isEmpty { out.append(t.hasSuffix("/") ? t : t + "/") }
        return out
    }()
    private var memo: [String: Root?] = [:]
    private lazy var ignored: Set<String> = [
        "/", "/Applications", "/System", "/Library", "/usr", "/var", "/private", "/Users", "/Volumes",
        "/tmp", "/private/tmp", home, home + "/Desktop", home + "/Downloads", home + "/Library",
    ]

    static let manifests = ["Package.swift", "package.json", "Cargo.toml", "go.mod", "pyproject.toml"]

    static func name(ofRoot path: String) -> String { (path as NSString).lastPathComponent }

    /// Absolute, `.`/`..`-free path (symlinks are deliberately not resolved). Accepts `~` and `file://`.
    static func normalize(_ raw: String) -> String? {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("file://") { p = URL(string: p)?.path ?? String(p.dropFirst(7)) }
        p = KinetiPaths.expand(p)
        guard p.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for c in p.split(separator: "/") {
            if c == "." { continue }
            if c == ".." { _ = parts.popLast(); continue }
            parts.append(c)
        }
        return "/" + parts.joined(separator: "/")
    }

    func isIgnored(_ dir: String) -> Bool { ignored.contains(dir) }

    func isGitRoot(_ dir: String) -> Bool {
        ProtectedLocations.canProbe(dir) && fm.fileExists(atPath: dir + "/.git")
    }

    private func hasManifest(_ dir: String) -> Bool {
        guard ProtectedLocations.canProbe(dir) else { return false }
        for m in Self.manifests where fm.fileExists(atPath: dir + "/" + m) { return true }
        if let items = try? fm.contentsOfDirectory(atPath: dir) { return items.contains { $0.hasSuffix(".xcodeproj") } }
        return false
    }

    /// Nearest git root above `path`; otherwise nearest manifest folder. Nil inside ignored folders.
    func root(forPath raw: String) -> Root? {
        guard let path = Self.normalize(raw) else { return nil }
        if ignoresTemp, Self.temporaryPrefixes.contains(where: { path.hasPrefix($0) }) { return nil }
        if let hit = memo[path] { return hit }
        // Never look inside folders macOS guards with its own prompt (Desktop, Documents, Downloads, …).
        guard ProtectedLocations.canProbe(path) else { return nil }
        var isDir: ObjCBool = false
        var dir = path
        if !(fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue) {
            dir = (path as NSString).deletingLastPathComponent
            if dir.isEmpty { dir = "/" }
        }
        var manifest: String?
        var result: Root?
        var depth = 0
        while depth < 64 {
            if isIgnored(dir) { break }
            if isGitRoot(dir) { result = Root(path: dir, isGit: true); break }
            if manifest == nil, hasManifest(dir) { manifest = dir }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { break }
            dir = parent
            depth += 1
        }
        if result == nil, let manifest { result = Root(path: manifest, isGit: false) }
        memo[path] = .some(result)
        return result
    }
}

// MARK: - Scoring

private struct Inference {
    let resolver: Resolver
    let known: [DetectedProject]

    private struct Candidate {
        var name: String
        var root: String?
        var keywords: [String]
        var editor: InferenceEvidence?
        var terminal: InferenceEvidence?
        var title: InferenceEvidence?

        var score: Double {
            (editor?.contribution ?? 0) + (terminal?.contribution ?? 0) + (title?.contribution ?? 0)
        }
        var pathFamilies: Int { (editor == nil ? 0 : 1) + (terminal == nil ? 0 : 1) }
    }

    static func tokens(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        for s in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(s) { cur.unicodeScalars.append(s) } else if !cur.isEmpty { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static let urlNoise: Set<String> = ["https", "http", "www", "com", "org", "net", "io"]

    /// True when `needle` occurs as a contiguous token run in `haystack`.
    private static func contains(_ haystack: [String], _ needle: [String]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        for i in 0...(haystack.count - needle.count) where Array(haystack[i..<(i + needle.count)]) == needle { return true }
        return false
    }

    private func matches(_ c: Candidate, in titleTokens: [String]) -> Bool {
        for term in [c.name] + c.keywords {
            let t = Self.tokens(term)
            if t.joined().count >= 3, Self.contains(titleTokens, t) { return true }
        }
        return false
    }

    private func truncated(_ s: String, _ n: Int = 60) -> String { s.count > n ? String(s.prefix(n)) + "…" : s }

    func run(_ signals: InferenceSignals) -> ProjectInference {
        var candidates: [String: Candidate] = [:]
        var knownRoots: [(root: String, key: String)] = []

        for p in known {
            let root = p.rootPath.flatMap(Resolver.normalize)
            let key = root ?? "name:" + p.name.lowercased()
            if candidates[key] == nil {
                candidates[key] = Candidate(name: p.name, root: root, keywords: p.keywords.map { $0.lowercased() })
            }
            if let root { knownRoots.append((root, key)) }
        }
        knownRoots.sort { $0.root.count > $1.root.count }

        /// Returns the candidate key for a path, creating the candidate when the path sits in a new project.
        func key(forPath raw: String) -> (key: String, isGit: Bool)? {
            guard let path = Resolver.normalize(raw) else { return nil }
            if let k = knownRoots.first(where: { path == $0.root || path.hasPrefix($0.root + "/") }) {
                return (k.key, resolver.isGitRoot(k.root))
            }
            guard let root = resolver.root(forPath: path) else { return nil }
            if candidates[root.path] == nil {
                candidates[root.path] = Candidate(name: Resolver.name(ofRoot: root.path), root: root.path, keywords: [])
            }
            return (root.path, root.isGit)
        }

        func abbreviated(_ k: String) -> String { KinetiPaths.abbreviate(candidates[k]?.root ?? k) }

        // Editor family — workspace folders first so they win ties over plain documents.
        for raw in signals.editorPaths {
            guard let (k, _) = key(forPath: raw) else { continue }
            if candidates[k]?.editor?.signal != .editorWorkspace {
                let detail = "Editor workspace \(abbreviated(k))"
                candidates[k]?.editor = InferenceEvidence(signal: .editorWorkspace, detail: detail,
                                                          contribution: InferenceSignal.editorWorkspace.weight)
            }
        }
        for raw in signals.documentPaths {
            guard let (k, _) = key(forPath: raw) else { continue }
            if candidates[k]?.editor == nil {
                let detail = "Open document in \(abbreviated(k))"
                candidates[k]?.editor = InferenceEvidence(signal: .documentPath, detail: detail,
                                                          contribution: InferenceSignal.documentPath.weight)
            }
        }

        // Terminal family.
        for raw in signals.terminalDirectories {
            guard let (k, isGit) = key(forPath: raw) else { continue }
            if candidates[k]?.terminal == nil {
                let signal: InferenceSignal = isGit ? .gitRoot : .terminalDirectory
                let where_ = abbreviated(k)
                let detail = isGit ? "Terminal in git repository \(where_)" : "Terminal in \(where_)"
                candidates[k]?.terminal = InferenceEvidence(signal: signal, detail: detail, contribution: signal.weight)
            }
        }

        // Title family — only candidates already known from paths or the project list can match.
        let urlTexts = signals.browserURLs
        for (index, text) in signals.windowTitles.enumerated() where index < 64 {
            let t = Self.tokens(text)
            for k in candidates.keys.sorted() where candidates[k]?.title == nil {
                if let c = candidates[k], matches(c, in: t) {
                    candidates[k]?.title = InferenceEvidence(signal: .windowTitle,
                        detail: "Window title “\(truncated(text))” mentions \(c.name)", contribution: InferenceSignal.windowTitle.weight)
                }
            }
        }
        let browserTexts = signals.browserTitles.map { ($0, false) } + urlTexts.map { ($0, true) }
        for (index, entry) in browserTexts.enumerated() where index < 64 {
            let t = Self.tokens(entry.0).filter { !entry.1 || !Self.urlNoise.contains($0) }
            for k in candidates.keys.sorted() where candidates[k]?.title == nil {
                if let c = candidates[k], matches(c, in: t) {
                    candidates[k]?.title = InferenceEvidence(signal: .browserTab,
                        detail: "Browser tab “\(truncated(entry.0))” mentions \(c.name)", contribution: InferenceSignal.browserTab.weight)
                }
            }
        }

        let ranked = candidates.filter { $0.value.score > 0 }.sorted { a, b in
            if a.value.score != b.value.score { return a.value.score > b.value.score }
            if a.value.pathFamilies != b.value.pathFamilies { return a.value.pathFamilies > b.value.pathFamilies }
            if a.value.name != b.value.name { return a.value.name < b.value.name }
            return a.key < b.key
        }
        guard let winner = ranked.first else { return .none }

        func confidence(_ c: Candidate) -> Double { (min(1, c.score) * 10_000).rounded() / 10_000 }
        let w = winner.value
        return ProjectInference(
            projectName: w.name, projectRoot: w.root, confidence: confidence(w),
            evidence: [w.editor, w.terminal, w.title].compactMap { $0 },
            alternatives: ranked.dropFirst().prefix(4).map {
                ProjectCandidate(name: $0.value.name, root: $0.value.root, confidence: confidence($0.value))
            })
    }
}
