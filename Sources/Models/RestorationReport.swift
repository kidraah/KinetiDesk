// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// How a saved display was mapped onto the current topology.
public struct DisplayMapping: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, Hashable {
        /// Same persistent UUID is connected.
        case exact
        /// Saved display missing; windows remapped to the built-in display.
        case adaptedToBuiltin
        /// Saved display missing; windows remapped to the main display.
        case adaptedToMain
        /// Saved display missing; remapped to a connected display with the closest geometry.
        case adaptedBySimilarity
    }

    public var savedDisplayUUID: String
    public var savedDisplayName: String
    public var targetDisplayUUID: String
    public var targetDisplayName: String
    public var kind: Kind

    public init(savedDisplayUUID: String, savedDisplayName: String, targetDisplayUUID: String,
                targetDisplayName: String, kind: Kind) {
        self.savedDisplayUUID = savedDisplayUUID; self.savedDisplayName = savedDisplayName
        self.targetDisplayUUID = targetDisplayUUID; self.targetDisplayName = targetDisplayName; self.kind = kind
    }

    public var isAdapted: Bool { kind != .exact }

    /// e.g. "Adapted from External Display to Built-in Display".
    public var note: String {
        switch kind {
        case .exact: "\(savedDisplayName): connected"
        case .adaptedToBuiltin: "Adapted from External Display (\(savedDisplayName)) to Built-in Display"
        case .adaptedToMain: "Adapted from \(savedDisplayName) to main display (\(targetDisplayName))"
        case .adaptedBySimilarity: "Adapted from \(savedDisplayName) to \(targetDisplayName)"
        }
    }
}

/// Pre-flight preview of what a restore will do — shown before anything is touched.
public struct RestorePlan: Codable, Sendable, Hashable {
    public struct Item: Codable, Sendable, Hashable, Identifiable {
        public var id: UUID          // AppResource.id
        public var bundleID: String
        public var appName: String
        public var adapterID: String
        public var adapterName: String
        public var isInstalled: Bool
        public var isRunning: Bool
        /// Human-readable actions, e.g. "Open ~/Projects/GODSEYE in Cursor".
        public var actions: [String]
        public var capabilities: RestoreCapabilitySet
        public var windowCount: Int
        /// User may untick items in the preview sheet.
        public var isEnabled: Bool

        public init(id: UUID, bundleID: String, appName: String, adapterID: String, adapterName: String,
                    isInstalled: Bool, isRunning: Bool, actions: [String], capabilities: RestoreCapabilitySet,
                    windowCount: Int, isEnabled: Bool = true) {
            self.id = id; self.bundleID = bundleID; self.appName = appName; self.adapterID = adapterID
            self.adapterName = adapterName; self.isInstalled = isInstalled; self.isRunning = isRunning
            self.actions = actions; self.capabilities = capabilities; self.windowCount = windowCount
            self.isEnabled = isEnabled
        }
    }

    public var sourceID: UUID
    public var sourceName: String
    public var sourceKind: RestorationReport.SourceKind
    public var items: [Item]
    public var displayMappings: [DisplayMapping]
    public var warnings: [String]
    public var stickyNote: String?
    public var accessibilityTrusted: Bool

    public init(sourceID: UUID, sourceName: String, sourceKind: RestorationReport.SourceKind, items: [Item],
                displayMappings: [DisplayMapping], warnings: [String], stickyNote: String?,
                accessibilityTrusted: Bool) {
        self.sourceID = sourceID; self.sourceName = sourceName; self.sourceKind = sourceKind; self.items = items
        self.displayMappings = displayMappings; self.warnings = warnings; self.stickyNote = stickyNote
        self.accessibilityTrusted = accessibilityTrusted
    }
}

/// Result of restoring one app's resources via its adapter.
public struct AppRestoreResult: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID          // AppResource.id
    public var bundleID: String
    public var appName: String
    public var adapterID: String
    public var outcome: AppRestoreOutcome
    /// Human-readable list of what was reopened ("~/Projects/GODSEYE", "https://…").
    public var restoredItems: [String]
    /// Items that failed, with reasons.
    public var failedItems: [String]
    public var message: String?

    public init(id: UUID, bundleID: String, appName: String, adapterID: String, outcome: AppRestoreOutcome,
                restoredItems: [String] = [], failedItems: [String] = [], message: String? = nil) {
        self.id = id; self.bundleID = bundleID; self.appName = appName; self.adapterID = adapterID
        self.outcome = outcome; self.restoredItems = restoredItems; self.failedItems = failedItems
        self.message = message
    }
}

/// Result of applying geometry to one saved window.
public struct WindowRestoreResult: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID          // CapturedWindow.id
    public var bundleID: String
    public var appName: String
    public var title: String
    public var outcome: WindowRestoreOutcome
    public var targetFrame: FrameRect?
    /// Frame read back after applying (may differ if the app enforces min/max sizes).
    public var appliedFrame: FrameRect?
    /// Display adaptation note, if remapped.
    public var displayNote: String?
    /// Informational Space / full-screen note (we never force Spaces).
    public var spaceNote: String?

    public init(id: UUID, bundleID: String, appName: String, title: String, outcome: WindowRestoreOutcome,
                targetFrame: FrameRect? = nil, appliedFrame: FrameRect? = nil, displayNote: String? = nil,
                spaceNote: String? = nil) {
        self.id = id; self.bundleID = bundleID; self.appName = appName; self.title = title
        self.outcome = outcome; self.targetFrame = targetFrame; self.appliedFrame = appliedFrame
        self.displayNote = displayNote; self.spaceNote = spaceNote
    }
}

/// Full per-app and per-window breakdown of a restore.
public struct RestorationReport: Codable, Sendable, Hashable, Identifiable {
    public enum SourceKind: String, Codable, Sendable, Hashable {
        case profile, snapshot
    }

    public var id: UUID
    public var sourceID: UUID
    public var sourceName: String
    public var sourceKind: SourceKind
    public var startedAt: Date
    public var finishedAt: Date
    public var accessibilityTrusted: Bool
    public var appResults: [AppRestoreResult]
    public var windowResults: [WindowRestoreResult]
    public var displayMappings: [DisplayMapping]
    /// Free-form notes ("Adapted from External Display to Built-in Display", Space info, …).
    public var notes: [String]
    public var stickyNote: String?

    public init(id: UUID = UUID(), sourceID: UUID, sourceName: String, sourceKind: SourceKind,
                startedAt: Date = Date(), finishedAt: Date = Date(), accessibilityTrusted: Bool,
                appResults: [AppRestoreResult] = [], windowResults: [WindowRestoreResult] = [],
                displayMappings: [DisplayMapping] = [], notes: [String] = [], stickyNote: String? = nil) {
        self.id = id; self.sourceID = sourceID; self.sourceName = sourceName; self.sourceKind = sourceKind
        self.startedAt = startedAt; self.finishedAt = finishedAt; self.accessibilityTrusted = accessibilityTrusted
        self.appResults = appResults; self.windowResults = windowResults; self.displayMappings = displayMappings
        self.notes = notes; self.stickyNote = stickyNote
    }

    public var windowsRestored: Int { windowResults.filter { $0.outcome.isSuccess }.count }
    public var appsRestored: Int { appResults.filter { $0.outcome.isSuccess }.count }
    public var duration: TimeInterval { finishedAt.timeIntervalSince(startedAt) }

    /// Count per outcome, in `WindowRestoreOutcome.allCases` order, omitting zeros.
    public var windowOutcomeCounts: [(WindowRestoreOutcome, Int)] {
        WindowRestoreOutcome.allCases.compactMap { o in
            let n = windowResults.filter { $0.outcome == o }.count
            return n > 0 ? (o, n) : nil
        }
    }

    /// One-line summary for notifications / CLI.
    public var headline: String {
        "\(sourceName): \(appsRestored)/\(appResults.count) apps, \(windowsRestored)/\(windowResults.count) windows"
    }
}
