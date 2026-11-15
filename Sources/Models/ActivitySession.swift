// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// A foreground signal that contributed to a project inference.
public enum InferenceSignal: String, Codable, Sendable, Hashable, CaseIterable {
    /// Editor workspace path / `kAXDocumentAttribute` inside a project root. Weight 0.45.
    case editorWorkspace
    /// Terminal working directory inside a project root. Weight 0.35 (shared with gitRoot).
    case terminalDirectory
    /// Directory resolved to a git repository root. Shares the 0.35 terminal budget.
    case gitRoot
    /// Window title keyword match. Weight 0.20 (shared with browserTab).
    case windowTitle
    /// Active browser tab URL/title match. Shares the 0.20 title budget.
    case browserTab
    /// Generic document path inside a project root (counts toward the editor budget).
    case documentPath
    /// Manual override by the user — always 100%.
    case userOverride

    /// Maximum contribution of this signal family to the confidence score.
    public var weight: Double {
        switch self {
        case .editorWorkspace, .documentPath: 0.45
        case .terminalDirectory, .gitRoot: 0.35
        case .windowTitle, .browserTab: 0.20
        case .userOverride: 1.0
        }
    }

    public var label: String {
        switch self {
        case .editorWorkspace: "Editor workspace"
        case .terminalDirectory: "Terminal directory"
        case .gitRoot: "Git repository"
        case .windowTitle: "Window title"
        case .browserTab: "Browser tab"
        case .documentPath: "Open document"
        case .userOverride: "Manual override"
        }
    }
}

/// One piece of evidence, e.g. `.terminalDirectory` — "Terminal in ~/Projects/GODSEYE" — +0.35.
public struct InferenceEvidence: Codable, Sendable, Hashable {
    public var signal: InferenceSignal
    public var detail: String
    /// Actual contribution to the score (0…signal.weight).
    public var contribution: Double
    public var appName: String?

    public init(signal: InferenceSignal, detail: String, contribution: Double, appName: String? = nil) {
        self.signal = signal; self.detail = detail; self.contribution = contribution; self.appName = appName
    }
}

/// Result of inferring which project the user is working on.
public struct ProjectInference: Codable, Sendable, Hashable {
    public var projectName: String?
    public var projectRoot: String?
    /// 0…1.
    public var confidence: Double
    public var evidence: [InferenceEvidence]
    /// Runner-up candidates (name, confidence), highest first, for the override dropdown.
    public var alternatives: [ProjectCandidate]

    public init(projectName: String?, projectRoot: String? = nil, confidence: Double,
                evidence: [InferenceEvidence] = [], alternatives: [ProjectCandidate] = []) {
        self.projectName = projectName; self.projectRoot = projectRoot; self.confidence = confidence
        self.evidence = evidence; self.alternatives = alternatives
    }

    public static let none = ProjectInference(projectName: nil, confidence: 0)

    /// "96%" style label.
    public var confidenceLabel: String { "\(Int((confidence * 100).rounded()))%" }
}

public struct ProjectCandidate: Codable, Sendable, Hashable {
    public var name: String
    public var root: String?
    public var confidence: Double
    public init(name: String, root: String?, confidence: Double) {
        self.name = name; self.root = root; self.confidence = confidence
    }
}

/// A clustered block of work attributed to (at most) one project.
public struct ActivitySession: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var start: Date
    public var end: Date
    public var projectName: String?
    public var confidence: Double
    public var evidence: [InferenceEvidence]
    /// Bundle ids ordered by time spent, most first.
    public var dominantBundleIDs: [String]
    /// App names parallel to `dominantBundleIDs`.
    public var dominantAppNames: [String]
    public var eventIDs: [UUID]
    /// True when the user manually set `projectName`.
    public var isUserOverride: Bool

    public init(id: UUID = UUID(), start: Date, end: Date, projectName: String?, confidence: Double,
                evidence: [InferenceEvidence] = [], dominantBundleIDs: [String] = [],
                dominantAppNames: [String] = [], eventIDs: [UUID] = [], isUserOverride: Bool = false) {
        self.id = id; self.start = start; self.end = end; self.projectName = projectName
        self.confidence = confidence; self.evidence = evidence; self.dominantBundleIDs = dominantBundleIDs
        self.dominantAppNames = dominantAppNames; self.eventIDs = eventIDs; self.isUserOverride = isUserOverride
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

/// A project known to KinetiDesk (detected from git roots / editor workspaces or created by the user).
public struct DetectedProject: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    /// Root folder (usually a git repo root).
    public var rootPath: String?
    /// Extra lowercase keywords matched against window titles / tab titles.
    public var keywords: [String]
    public var colorHex: String
    public var firstSeen: Date
    public var lastSeen: Date
    /// Total attributed seconds (maintained by the database).
    public var totalSeconds: Double
    public var isHidden: Bool

    public var id: String { name }

    public init(name: String, rootPath: String? = nil, keywords: [String] = [], colorHex: String = "#5E8BFF",
                firstSeen: Date = Date(), lastSeen: Date = Date(), totalSeconds: Double = 0, isHidden: Bool = false) {
        self.name = name; self.rootPath = rootPath; self.keywords = keywords; self.colorHex = colorHex
        self.firstSeen = firstSeen; self.lastSeen = lastSeen; self.totalSeconds = totalSeconds
        self.isHidden = isHidden
    }
}
