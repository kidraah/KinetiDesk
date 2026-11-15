// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// DeskState: a curated, reusable blueprint ("Put my Mac into my GODSEYE Development setup").
public struct WorkspaceProfile: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// SF Symbol name used on cards and in the HUD.
    public var symbol: String
    /// Accent colour as `#RRGGBB`.
    public var colorHex: String
    public var notes: String
    /// Optional project this profile belongs to (matches `DetectedProject.name`).
    public var projectName: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var lastRestoredAt: Date?
    public var apps: [AppResource]
    public var windows: [CapturedWindow]
    /// Display topology at capture time (used for proportional previews and remapping).
    public var displays: [DisplayFingerprint]
    /// Hide (not quit) running apps that are not part of the profile when restoring.
    public var hideOtherApps: Bool
    /// When the profile was promoted from a snapshot, the source snapshot id.
    public var sourceSnapshotID: UUID?

    public init(id: UUID = UUID(), name: String, symbol: String = "square.grid.2x2",
                colorHex: String = "#5E8BFF", notes: String = "", projectName: String? = nil,
                createdAt: Date = Date(), updatedAt: Date = Date(), lastRestoredAt: Date? = nil,
                apps: [AppResource] = [], windows: [CapturedWindow] = [], displays: [DisplayFingerprint] = [],
                hideOtherApps: Bool = false, sourceSnapshotID: UUID? = nil) {
        self.id = id; self.name = name; self.symbol = symbol; self.colorHex = colorHex; self.notes = notes
        self.projectName = projectName; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.lastRestoredAt = lastRestoredAt; self.apps = apps; self.windows = windows
        self.displays = displays; self.hideOtherApps = hideOtherApps; self.sourceSnapshotID = sourceSnapshotID
    }

    /// Union of all per-app capabilities.
    public var capabilities: RestoreCapabilitySet {
        apps.reduce(into: RestoreCapabilitySet()) { $0.formUnion($1.capabilities) }
    }

    public func windows(for bundleID: String) -> [CapturedWindow] {
        windows.filter { $0.bundleID == bundleID }.sorted { $0.windowIndex < $1.windowIndex }
    }

    /// Lightweight summary used by IPC / CLI listings.
    public var summary: ProfileSummary {
        ProfileSummary(id: id, name: name, appCount: apps.count, windowCount: windows.count,
                       displayCount: displays.count, updatedAt: updatedAt, lastRestoredAt: lastRestoredAt,
                       projectName: projectName)
    }
}

public struct ProfileSummary: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var appCount: Int
    public var windowCount: Int
    public var displayCount: Int
    public var updatedAt: Date
    public var lastRestoredAt: Date?
    public var projectName: String?

    public init(id: UUID, name: String, appCount: Int, windowCount: Int, displayCount: Int,
                updatedAt: Date, lastRestoredAt: Date?, projectName: String?) {
        self.id = id; self.name = name; self.appCount = appCount; self.windowCount = windowCount
        self.displayCount = displayCount; self.updatedAt = updatedAt; self.lastRestoredAt = lastRestoredAt
        self.projectName = projectName
    }
}
