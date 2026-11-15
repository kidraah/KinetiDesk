// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
//
// Every service implemented by worker agents conforms to a protocol in this file.
// The app (`AppState`) and engines only talk to these protocols, so implementations
// in Sources/Adapters and Sources/Services can evolve without touching the UI.
import Foundation

// MARK: - Version & paths

public enum KinetiDeskInfo {
    public static let version = "0.1.0"
    public static let bundleIdentifier = "dev.kinetidesk.KinetiDesk"
}

/// Canonical on-disk locations. Set `KINETIDESK_HOME` to relocate everything (tests, sandboxes).
public enum KinetiPaths {
    private static var overrideRoot: URL? {
        ProcessInfo.processInfo.environment["KINETIDESK_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// `~/Library/Application Support/KinetiDesk/`
    public static var appSupport: URL {
        overrideRoot?.appendingPathComponent("AppSupport", isDirectory: true)
            ?? home.appendingPathComponent("Library/Application Support/KinetiDesk", isDirectory: true)
    }

    /// `~/Library/Application Support/KinetiDesk/context.sqlite` (chmod 0600).
    public static var database: URL { appSupport.appendingPathComponent("context.sqlite") }

    /// `~/Library/Application Support/KinetiDesk/kdesk.sock` — UNIX domain socket for the CLI.
    public static var socket: URL { appSupport.appendingPathComponent("kdesk.sock") }

    /// `~/.config/kinetidesk/`
    public static var configDirectory: URL {
        overrideRoot?.appendingPathComponent("config", isDirectory: true)
            ?? home.appendingPathComponent(".config/kinetidesk", isDirectory: true)
    }

    /// `~/.config/kinetidesk/shell-hook.zsh` (and `.bash` / `.fish`).
    public static func shellHook(extension ext: String) -> URL {
        configDirectory.appendingPathComponent("shell-hook.\(ext)")
    }

    /// `~/.config/kinetidesk/cwd/` — the optional shell hook writes one file per shell,
    /// named by the shell's PID, containing a single line: the absolute cwd.
    public static var shellReportsDirectory: URL { configDirectory.appendingPathComponent("cwd", isDirectory: true) }

    /// Create a directory (and parents) with 0700 permissions if missing.
    public static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Replace the user's home prefix with `~` (for display and portable export).
    public static func abbreviate(_ path: String) -> String {
        let h = home.path
        if path == h { return "~" }
        if path.hasPrefix(h + "/") { return "~" + path.dropFirst(h.count) }
        return path
    }

    /// Expand a leading `~` to the current user's home.
    public static func expand(_ path: String) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.path + path.dropFirst(1) }
        return path
    }
}

// MARK: - Privacy

/// Privacy configuration shared by the capture engine, adapters and database.
/// Value type so it can be handed to adapters as a snapshot.
public struct PrivacyRules: Codable, Sendable, Hashable {
    /// Master switch for ContextSwitch activity tracking.
    public var trackingEnabled: Bool
    /// Apps never recorded at all (not even the app name).
    public var excludedBundleIDs: Set<String>
    /// Apps recorded by name only; window titles dropped.
    public var titleExcludedBundleIDs: Set<String>
    /// Domains (suffix match) whose URLs are never recorded or restored.
    public var excludedDomains: [String]
    /// Regular expressions; matches in window titles are replaced with "•••".
    public var redactionPatterns: [String]
    /// Opt-in: read browser tab URLs via AppleEvents.
    public var browserTabHarvesting: Bool
    /// Auto-delete activity older than N days (7 / 30 / 90). 0 = keep forever.
    public var retentionDays: Int

    public init(trackingEnabled: Bool = true, excludedBundleIDs: Set<String> = PrivacyRules.defaultExcludedBundleIDs,
                titleExcludedBundleIDs: Set<String> = [], excludedDomains: [String] = PrivacyRules.defaultExcludedDomains,
                redactionPatterns: [String] = PrivacyRules.defaultRedactionPatterns, browserTabHarvesting: Bool = false,
                retentionDays: Int = 30) {
        self.trackingEnabled = trackingEnabled; self.excludedBundleIDs = excludedBundleIDs
        self.titleExcludedBundleIDs = titleExcludedBundleIDs; self.excludedDomains = excludedDomains
        self.redactionPatterns = redactionPatterns; self.browserTabHarvesting = browserTabHarvesting
        self.retentionDays = retentionDays
    }

    public static let defaultExcludedBundleIDs: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.lastpass.LastPass",
        "com.dashlane.dashlanephonefinal",
    ]
    public static let defaultExcludedDomains: [String] = [
        "accounts.google.com", "login.microsoftonline.com", "bank", "paypal.com", "1password.com",
    ]
    public static let defaultRedactionPatterns: [String] = [
        #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,           // e-mail addresses
        #"\b(?:\d[ -]*?){13,19}\b"#,                                   // card-like numbers
        #"(?i)\b(token|secret|password|passwd|api[_-]?key)=\S+"#,      // inline secrets
    ]

    public static let `default` = PrivacyRules()

    public func isExcluded(bundleID: String) -> Bool { excludedBundleIDs.contains(bundleID) }

    public func allowsTitle(for bundleID: String) -> Bool {
        !excludedBundleIDs.contains(bundleID) && !titleExcludedBundleIDs.contains(bundleID)
    }

    /// False for URLs whose host matches (suffix or substring for bare words) an excluded domain.
    public func allowsURL(_ urlString: String) -> Bool {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return true }
        for raw in excludedDomains {
            let d = raw.lowercased().trimmingCharacters(in: .whitespaces)
            if d.isEmpty { continue }
            if d.contains(".") {
                if host == d || host.hasSuffix("." + d) { return false }
            } else if host.contains(d) {
                return false
            }
        }
        return true
    }

    /// Apply `redactionPatterns` to a window title.
    public func redact(_ title: String) -> String {
        var out = title
        for pattern in redactionPatterns {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "•••")
        }
        return out
    }
}

// MARK: - App adapters

/// Snapshot of a running application handed to adapters (no AppKit types cross the boundary).
public struct RunningAppInfo: Sendable, Hashable {
    public var pid: Int32
    public var bundleID: String
    public var name: String
    public var bundleURL: URL?
    public var isActive: Bool
    public var isHidden: Bool

    public init(pid: Int32, bundleID: String, name: String, bundleURL: URL? = nil, isActive: Bool = false,
                isHidden: Bool = false) {
        self.pid = pid; self.bundleID = bundleID; self.name = name; self.bundleURL = bundleURL
        self.isActive = isActive; self.isHidden = isHidden
    }
}

public struct CaptureOptions: Sendable, Hashable {
    public var privacy: PrivacyRules
    /// Upper bound for any single AppleEvent / subprocess query (default 400 ms).
    public var appleEventTimeout: TimeInterval

    public init(privacy: PrivacyRules = .default, appleEventTimeout: TimeInterval = 0.4) {
        self.privacy = privacy; self.appleEventTimeout = appleEventTimeout
    }

    public var includeBrowserTabs: Bool { privacy.browserTabHarvesting }
}

public struct RestoreOptions: Sendable, Hashable {
    public var launchMissingApps: Bool
    public var openResources: Bool
    public var privacy: PrivacyRules
    public var appleEventTimeout: TimeInterval

    public init(launchMissingApps: Bool = true, openResources: Bool = true, privacy: PrivacyRules = .default,
                appleEventTimeout: TimeInterval = 0.4) {
        self.launchMissingApps = launchMissingApps; self.openResources = openResources
        self.privacy = privacy; self.appleEventTimeout = appleEventTimeout
    }
}

/// Cheap, per-focus-change context used by activity tracking (must return within ~400 ms).
public struct LiveAppContext: Sendable, Hashable {
    public var workspacePath: String?
    public var workingDirectory: String?
    public var url: String?
    public var urlTitle: String?

    public init(workspacePath: String? = nil, workingDirectory: String? = nil, url: String? = nil,
                urlTitle: String? = nil) {
        self.workspacePath = workspacePath; self.workingDirectory = workingDirectory
        self.url = url; self.urlTitle = urlTitle
    }

    public static let empty = LiveAppContext()
}

/// A capability-aware integration for one family of applications.
///
/// Adapters launch apps and reopen their *internal* resources (workspaces, tabs,
/// cwd). They never move windows — `WorkspaceRestorer` applies geometry afterwards
/// through `AXWindowEngine`, so adapters need no Accessibility permission.
public protocol AppAdapter: Sendable {
    /// Stable identifier persisted in `AppResource.adapterID`, e.g. "vscode-cursor".
    var id: String { get }
    var displayName: String { get }
    /// Bundle ids handled. Empty for the generic fallback adapter.
    var supportedBundleIDs: Set<String> { get }
    /// Maximum capabilities this adapter offers.
    var capabilities: RestoreCapabilitySet { get }

    /// Build the restorable resource for a running app. `windows` are this app's AX-captured
    /// windows (titles already redacted, `documentPath` filled when exposed).
    func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource

    /// Lightweight context for the frontmost app; called on every focus change.
    func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?, options: CaptureOptions) async -> LiveAppContext

    /// Human-readable pre-flight actions, e.g. ["Open ~/Projects/GODSEYE in Cursor"].
    func plannedActions(for resource: AppResource) -> [String]

    /// Launch the app (if needed) and reopen its resources. Must not block the main thread.
    func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult
}

/// Lookup of adapters by bundle id (falls back to the generic adapter).
public protocol AppAdapterProviding: Sendable {
    var adapters: [any AppAdapter] { get }
    func adapter(forBundleID bundleID: String) -> any AppAdapter
    func adapter(id: String) -> (any AppAdapter)?
}

// MARK: - Shell hook

public enum ShellKind: String, Codable, Sendable, CaseIterable {
    case zsh, bash, fish
}

/// Generates the optional shell hook that reports each shell's cwd to `KinetiPaths.shellReportsDirectory`.
public protocol ShellHookGenerating: Sendable {
    func script(for shell: ShellKind) -> String
    /// Write the hook script to `KinetiPaths.shellHook(extension:)` and return its URL.
    /// Never edits the user's rc files; returns the line the user should add instead.
    func install(for shell: ShellKind) throws -> (scriptURL: URL, sourceLine: String)
    /// Latest reported cwd per shell PID (stale entries for dead PIDs are ignored).
    func reportedDirectories() -> [Int32: String]
}

// MARK: - Persistence

public struct SearchHit: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable {
        case event, snapshot, profile, session
    }
    public var kind: Kind
    /// Id of the matched record (UUID string).
    public var recordID: String
    public var title: String
    /// FTS5 `snippet()` output with matches wrapped in «».
    public var snippet: String
    public var date: Date
    public var projectName: String?

    public var id: String { kind.rawValue + ":" + recordID }

    public init(kind: Kind, recordID: String, title: String, snippet: String, date: Date, projectName: String? = nil) {
        self.kind = kind; self.recordID = recordID; self.title = title; self.snippet = snippet
        self.date = date; self.projectName = projectName
    }
}

/// Local SQLite store (WAL, FTS5, 0600). Implementations must be thread-safe;
/// calls are synchronous and expected to be fast (< 10 ms typical).
public protocol ContextStore: Sendable {
    var databaseURL: URL { get }

    // Workspace profiles
    func saveProfile(_ profile: WorkspaceProfile) throws
    func allProfiles() throws -> [WorkspaceProfile]
    func profile(id: UUID) throws -> WorkspaceProfile?
    /// Case-insensitive exact match, then unique prefix match.
    func profile(named name: String) throws -> WorkspaceProfile?
    func deleteProfile(id: UUID) throws

    // Context snapshots
    func saveSnapshot(_ snapshot: ContextSnapshot) throws
    func snapshot(id: UUID) throws -> ContextSnapshot?
    func recentSnapshots(limit: Int) throws -> [ContextSnapshot]
    func latestSnapshot() throws -> ContextSnapshot?
    func deleteSnapshot(id: UUID) throws
    func updateSnapshotNote(id: UUID, note: String?) throws

    // Raw activity spans (insert-or-replace by id; used to open and to close spans)
    func upsertEvent(_ event: ActivityEvent) throws
    func events(from: Date, to: Date) throws -> [ActivityEvent]

    // Clustered sessions
    /// Atomically replace all sessions overlapping [from, to) with `sessions`
    /// (sessions with `isUserOverride` in that range are preserved and win).
    func replaceSessions(from: Date, to: Date, with sessions: [ActivitySession]) throws
    func sessions(from: Date, to: Date) throws -> [ActivitySession]
    /// Manual override; also stamps `projectName` on the session's events.
    func setSessionProject(id: UUID, projectName: String?) throws

    // Projects
    func upsertProject(_ project: DetectedProject) throws
    func allProjects() throws -> [DetectedProject]
    /// Seconds per project name for focus events in range (nil key = unattributed is omitted).
    func projectTotals(from: Date, to: Date) throws -> [String: TimeInterval]

    // Restoration reports
    func saveReport(_ report: RestorationReport) throws
    func recentReports(limit: Int) throws -> [RestorationReport]

    // Search (FTS5 over titles, paths, URLs, notes, labels, profile names)
    func search(_ query: String, limit: Int) throws -> [SearchHit]

    // Privacy
    /// Delete events, sessions, snapshots and reports older than `date`. Returns rows deleted.
    @discardableResult func purgeActivity(olderThan date: Date) throws -> Int
    /// Delete all events for one app (used when the user blacklists it).
    @discardableResult func deleteActivity(bundleID: String) throws -> Int
    /// Wipe events, sessions, snapshots, reports, projects and the FTS index. Keeps profiles and settings.
    func wipeAllHistory() throws

    // Settings (small key/value store; JSON-encode structs)
    func string(forKey key: String) throws -> String?
    func setString(_ value: String?, forKey key: String) throws
}

extension ContextStore {
    public func value<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let s = try? string(forKey: key), let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder.kineti.decode(T.self, from: d)
    }

    public func setValue<T: Encodable>(_ value: T, forKey key: String) {
        guard let d = try? JSONEncoder.kineti.encode(value), let s = String(data: d, encoding: .utf8) else { return }
        try? setString(s, forKey: key)
    }
}

/// Well-known settings keys.
public enum SettingsKey {
    public static let privacyRules = "privacy.rules"
    public static let pausedUntil = "privacy.pausedUntil"        // ISO-8601 or "indefinite"
    public static let firstLaunchDone = "app.firstLaunchDone"
    public static let launchAtLogin = "app.launchAtLogin"
    public static let autoSnapshotMinutes = "context.autoSnapshotMinutes"
    /// "1" when the user allows looking inside Desktop / Documents / Downloads (macOS then asks per folder).
    public static let probeProtectedFolders = "privacy.probeProtectedFolders"
}

extension JSONEncoder {
    /// Shared encoder: ISO-8601 dates, sorted keys.
    public static var kineti: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

extension JSONDecoder {
    public static var kineti: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

// MARK: - Project inference

/// Foreground signals fed to the inference engine.
public struct InferenceSignals: Sendable, Hashable {
    public var editorPaths: [String]
    public var terminalDirectories: [String]
    public var documentPaths: [String]
    public var windowTitles: [String]
    public var browserURLs: [String]
    public var browserTitles: [String]

    public init(editorPaths: [String] = [], terminalDirectories: [String] = [], documentPaths: [String] = [],
                windowTitles: [String] = [], browserURLs: [String] = [], browserTitles: [String] = []) {
        self.editorPaths = editorPaths; self.terminalDirectories = terminalDirectories
        self.documentPaths = documentPaths; self.windowTitles = windowTitles
        self.browserURLs = browserURLs; self.browserTitles = browserTitles
    }

    /// Signals from a snapshot's adapters and windows.
    public init(snapshot: ContextSnapshot) {
        self.init(
            editorPaths: snapshot.apps.flatMap(\.workspacePaths),
            terminalDirectories: snapshot.apps.flatMap(\.terminalDirectories),
            documentPaths: snapshot.apps.flatMap(\.documentPaths) + snapshot.windows.compactMap(\.documentPath),
            windowTitles: snapshot.windows.map(\.title).filter { !$0.isEmpty },
            browserURLs: snapshot.allTabs.map(\.url),
            browserTitles: snapshot.allTabs.map(\.title)
        )
    }

    /// Signals from a run of activity spans.
    public init(events: [ActivityEvent]) {
        let focus = events.filter { $0.kind == .focus }
        self.init(
            editorPaths: [],
            terminalDirectories: focus.compactMap(\.workingDirectory),
            documentPaths: focus.compactMap(\.documentPath),
            windowTitles: focus.compactMap(\.windowTitle),
            browserURLs: focus.compactMap(\.url),
            browserTitles: []
        )
    }

    public var isEmpty: Bool {
        editorPaths.isEmpty && terminalDirectories.isEmpty && documentPaths.isEmpty
            && windowTitles.isEmpty && browserURLs.isEmpty && browserTitles.isEmpty
    }
}

/// Multi-signal project inference with confidence scores.
///
/// Weights: editor workspace / document path ≤ 0.45, terminal cwd / git root ≤ 0.35,
/// window title / browser tab ≤ 0.20. Confidence is the sum of the best evidence per
/// family for the winning project, clamped to 0…1.
public protocol ProjectInferring: Sendable {
    func infer(_ signals: InferenceSignals, knownProjects: [DetectedProject]) -> ProjectInference

    /// Walk up from `path` to a project root (git repo root, or a folder containing
    /// Package.swift / package.json / Cargo.toml / *.xcodeproj). Nil for home, /, system dirs.
    func discoverProject(forPath path: String) -> DetectedProject?

    /// Cluster contiguous spans into sessions. A new session starts when the inferred project
    /// changes or there is a gap > `gap` (or idle/asleep/paused spans).
    func clusterSessions(_ events: [ActivityEvent], knownProjects: [DetectedProject], gap: TimeInterval) -> [ActivitySession]
}

// MARK: - Export

public protocol ProfileExporting: Sendable {
    /// Portable JSON (pretty, sorted keys); home-directory prefixes become `~`.
    func export(_ profile: WorkspaceProfile) throws -> Data
    /// Parse portable JSON; `~` expands to the current home; all ids regenerated.
    func importProfile(from data: Data) throws -> WorkspaceProfile
}

// MARK: - IPC (kdesk ⇄ KinetiDesk.app)

/// Wire protocol: the client connects to `KinetiPaths.socket`, writes ONE JSON-encoded
/// `IPCRequest` followed by `\n`, reads ONE JSON-encoded `IPCResponse` followed by `\n`,
/// and closes. Dates are ISO-8601 (`JSONEncoder.kineti`).
public enum IPCCommand: String, Codable, Sendable, CaseIterable {
    case ping
    case status
    case profileList
    case profileCapture   // argument: profile name
    case profileRestore   // argument: profile name
    case profileDelete    // argument: exact profile name (case-insensitive; no prefix matching)
    case contextLast
    case snapshotList     // argument: optional limit
    case resume           // restore the latest snapshot
    case pause            // argument: optional minutes; nil = indefinitely
    case unpause
    case note             // argument: sticky note text — captures a snapshot with the note
}

public struct IPCRequest: Codable, Sendable, Hashable {
    public var id: UUID
    public var command: IPCCommand
    public var argument: String?
    public var clientVersion: String

    public init(id: UUID = UUID(), command: IPCCommand, argument: String? = nil,
                clientVersion: String = KinetiDeskInfo.version) {
        self.id = id; self.command = command; self.argument = argument; self.clientVersion = clientVersion
    }
}

public struct AppStatus: Codable, Sendable, Hashable {
    public var version: String
    public var trackingEnabled: Bool
    public var paused: Bool
    public var pausedUntil: Date?
    public var accessibilityTrusted: Bool
    public var currentProject: String?
    public var currentConfidence: Double?
    public var frontmostApp: String?

    public init(version: String = KinetiDeskInfo.version, trackingEnabled: Bool, paused: Bool, pausedUntil: Date?,
                accessibilityTrusted: Bool, currentProject: String?, currentConfidence: Double?, frontmostApp: String?) {
        self.version = version; self.trackingEnabled = trackingEnabled; self.paused = paused
        self.pausedUntil = pausedUntil; self.accessibilityTrusted = accessibilityTrusted
        self.currentProject = currentProject; self.currentConfidence = currentConfidence
        self.frontmostApp = frontmostApp
    }
}

public struct IPCResponse: Codable, Sendable, Hashable {
    public var requestID: UUID
    public var ok: Bool
    public var message: String
    public var status: AppStatus?
    public var profiles: [ProfileSummary]?
    public var snapshot: ContextSnapshot?
    public var snapshots: [SnapshotSummary]?
    public var report: RestorationReport?

    public init(requestID: UUID, ok: Bool, message: String, status: AppStatus? = nil,
                profiles: [ProfileSummary]? = nil, snapshot: ContextSnapshot? = nil,
                snapshots: [SnapshotSummary]? = nil, report: RestorationReport? = nil) {
        self.requestID = requestID; self.ok = ok; self.message = message; self.status = status
        self.profiles = profiles; self.snapshot = snapshot; self.snapshots = snapshots; self.report = report
    }

    public static func failure(_ request: IPCRequest, _ message: String) -> IPCResponse {
        IPCResponse(requestID: request.id, ok: false, message: message)
    }
}

/// Implemented by `AppState` in the GUI process.
public protocol IPCRequestHandler: Sendable {
    func handle(_ request: IPCRequest) async -> IPCResponse
}

/// Server side, runs inside KinetiDesk.app. Removes a stale socket file on start,
/// sets the socket to 0600, accepts connections off the main thread.
public protocol IPCServing: Sendable {
    func start(handler: any IPCRequestHandler) throws
    func stop()
}

/// Client side, used by `kdesk`.
public protocol IPCClienting: Sendable {
    /// Throws if the app is not running (no socket / connection refused) or on timeout.
    func send(_ request: IPCRequest, timeout: TimeInterval) throws -> IPCResponse
}
