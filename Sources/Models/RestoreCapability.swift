// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// What an adapter (or a specific captured resource) is able to restore.
public struct RestoreCapabilitySet: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Can launch / activate the application.
    public static let launch        = RestoreCapabilitySet(rawValue: 1 << 0)
    /// Window frames can be positioned via Accessibility.
    public static let geometry      = RestoreCapabilitySet(rawValue: 1 << 1)
    /// Can reopen an editor/IDE workspace or project folder.
    public static let workspacePath = RestoreCapabilitySet(rawValue: 1 << 2)
    /// Can reopen browser tabs.
    public static let tabs          = RestoreCapabilitySet(rawValue: 1 << 3)
    /// Can reopen a terminal in a working directory.
    public static let cwd           = RestoreCapabilitySet(rawValue: 1 << 4)
    /// Can reopen document files (Finder windows, Preview docs, etc).
    public static let documents     = RestoreCapabilitySet(rawValue: 1 << 5)

    public static let all: RestoreCapabilitySet = [.launch, .geometry, .workspacePath, .tabs, .cwd, .documents]

    /// Short human-readable labels, in a stable order, for capability badges.
    public var labels: [String] {
        var out: [String] = []
        if contains(.launch) { out.append("Launch") }
        if contains(.geometry) { out.append("Geometry") }
        if contains(.workspacePath) { out.append("Workspace") }
        if contains(.tabs) { out.append("Tabs") }
        if contains(.cwd) { out.append("Shell cwd") }
        if contains(.documents) { out.append("Documents") }
        return out
    }
}

/// Per-window result of applying saved geometry.
public enum WindowRestoreOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    /// Frame applied exactly on the original display.
    case restoredExact
    /// Frame applied after remapping to a different display (e.g. external → built-in).
    case restoredAdapted
    /// App/resources launched but the window geometry was not (or could not be) applied.
    case restoredLaunchOnly
    /// The window refuses position/size changes (`AXUIElementIsAttributeSettable` == false).
    case attributeUnsupported
    /// KinetiDesk is not trusted for Accessibility.
    case permissionMissing
    /// The app did not answer AX messages within the messaging timeout.
    case appTimedOut
    /// No live window could be matched to the saved one.
    case windowNotFound
    /// Intentionally skipped (excluded app, full-screen window, user choice).
    case skipped

    public var isSuccess: Bool { self == .restoredExact || self == .restoredAdapted }

    public var label: String {
        switch self {
        case .restoredExact: "Restored exactly"
        case .restoredAdapted: "Restored (adapted)"
        case .restoredLaunchOnly: "Launched only"
        case .attributeUnsupported: "Window not movable"
        case .permissionMissing: "Accessibility permission missing"
        case .appTimedOut: "App timed out"
        case .windowNotFound: "Window not found"
        case .skipped: "Skipped"
        }
    }
}

/// Per-app result of launching an app and reopening its resources via an adapter.
public enum AppRestoreOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    case launched
    case alreadyRunning
    case resourcesOpened
    case partiallyRestored
    case notInstalled
    case failed
    case skipped

    /// Short human label for reports and the CLI.
    public var label: String {
        switch self {
        case .launched: "Launched"
        case .alreadyRunning: "Already running"
        case .resourcesOpened: "Reopened"
        case .partiallyRestored: "Partly restored"
        case .notInstalled: "Not installed"
        case .failed: "Failed"
        case .skipped: "Skipped"
        }
    }

    public var isSuccess: Bool {
        switch self {
        case .launched, .alreadyRunning, .resourcesOpened, .partiallyRestored: true
        case .notInstalled, .failed, .skipped: false
        }
    }
}
