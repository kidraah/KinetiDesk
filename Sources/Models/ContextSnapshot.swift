// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// Why a snapshot was taken.
public enum SnapshotTrigger: String, Codable, Sendable, Hashable, CaseIterable {
    case manual        // user pressed "Capture"
    case automatic     // periodic background capture
    case sleep         // system will sleep / lid closed
    case quit          // KinetiDesk quitting
    case cli           // `kdesk` request
    case hud           // Cmd+Shift+K quick note
    case firstLaunch   // initial "Live Session" capture

    public var label: String {
        switch self {
        case .manual: "Saved by you"
        case .automatic: "Saved automatically"
        case .sleep: "Saved before sleep"
        case .quit: "Saved when KinetiDesk quit"
        case .cli: "Saved from the command line"
        case .hud: "Saved with a quick note"
        case .firstLaunch: "Your first session"
        }
    }
}

/// ContextSwitch observation: "What I was doing on Thursday at 6:42 PM".
public struct ContextSnapshot: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var capturedAt: Date
    public var trigger: SnapshotTrigger
    /// Short label, e.g. "GODSEYE · Thu 6:42 PM".
    public var label: String
    /// Inferred project at capture time.
    public var projectName: String?
    /// 0…1 confidence of `projectName`.
    public var projectConfidence: Double?
    /// Evidence used to infer the project.
    public var evidence: [InferenceEvidence]
    /// Optional user sticky note ("Refresh-token handling still needs testing before merge").
    public var stickyNote: String?
    public var frontmostBundleID: String?
    public var apps: [AppResource]
    public var windows: [CapturedWindow]
    public var displays: [DisplayFingerprint]

    public init(id: UUID = UUID(), capturedAt: Date = Date(), trigger: SnapshotTrigger, label: String,
                projectName: String? = nil, projectConfidence: Double? = nil, evidence: [InferenceEvidence] = [],
                stickyNote: String? = nil, frontmostBundleID: String? = nil, apps: [AppResource] = [],
                windows: [CapturedWindow] = [], displays: [DisplayFingerprint] = []) {
        self.id = id; self.capturedAt = capturedAt; self.trigger = trigger; self.label = label
        self.projectName = projectName; self.projectConfidence = projectConfidence; self.evidence = evidence
        self.stickyNote = stickyNote; self.frontmostBundleID = frontmostBundleID; self.apps = apps
        self.windows = windows; self.displays = displays
    }

    /// Convert this observation into a permanent, reusable `WorkspaceProfile`.
    /// Resource ids and window ids are regenerated so the profile is independent of the snapshot.
    public func promoteToProfile(name: String, symbol: String = "square.grid.2x2",
                                 colorHex: String = "#5E8BFF", now: Date = Date()) -> WorkspaceProfile {
        var idMap: [UUID: UUID] = [:]
        let newWindows = windows.map { w -> CapturedWindow in
            var copy = w
            let fresh = UUID()
            idMap[w.id] = fresh
            copy.id = fresh
            copy.isFocused = false
            return copy
        }
        let newApps = apps.map { a -> AppResource in
            var copy = a
            copy.id = UUID()
            return copy
        }
        var notes = ""
        if let stickyNote, !stickyNote.isEmpty { notes = stickyNote }
        return WorkspaceProfile(
            name: name, symbol: symbol, colorHex: colorHex, notes: notes, projectName: projectName,
            createdAt: now, updatedAt: now, apps: newApps, windows: newWindows, displays: displays,
            sourceSnapshotID: id
        )
    }

    /// Distinct non-empty paths across all apps (workspaces, terminal cwds, documents, window docs).
    public var allPaths: [String] {
        var seen = Set<String>(), out: [String] = []
        let candidates = apps.flatMap { $0.workspacePaths + $0.terminalDirectories + $0.documentPaths }
            + windows.compactMap(\.documentPath)
        for p in candidates where !p.isEmpty && seen.insert(p).inserted { out.append(p) }
        return out
    }

    public var allTabs: [BrowserTab] { apps.flatMap(\.browserTabs) }
}

/// Lightweight row for timelines / CLI.
public struct SnapshotSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var capturedAt: Date
    public var trigger: SnapshotTrigger
    public var label: String
    public var projectName: String?
    public var stickyNote: String?
    public var appNames: [String]

    public init(id: UUID, capturedAt: Date, trigger: SnapshotTrigger, label: String,
                projectName: String?, stickyNote: String?, appNames: [String]) {
        self.id = id; self.capturedAt = capturedAt; self.trigger = trigger; self.label = label
        self.projectName = projectName; self.stickyNote = stickyNote; self.appNames = appNames
    }
}

extension ContextSnapshot {
    public var summary: SnapshotSummary {
        SnapshotSummary(id: id, capturedAt: capturedAt, trigger: trigger, label: label,
                        projectName: projectName, stickyNote: stickyNote, appNames: apps.map(\.appName))
    }
}
