// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import CoreGraphics
import Foundation

// MARK: - Coordinate conventions
//
// All absolute rectangles in KinetiDesk use the **global Quartz / Accessibility
// coordinate space**: origin at the top-left corner of the primary display,
// y increasing downward. This is what `kAXPositionAttribute` reports, so window
// frames never need flipping. Display frames (`DisplayFingerprint.frame` /
// `.visibleFrame`) are converted into the same space at capture time.

/// A plain rectangle with stable, readable JSON (`{"x":…,"y":…,"width":…,"height":…}`).
public struct FrameRect: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)
    }

    public static let zero = FrameRect(x: 0, y: 0, width: 0, height: 0)

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var area: Double { max(0, width) * max(0, height) }

    public func intersectionArea(with other: FrameRect) -> Double {
        let r = cgRect.intersection(other.cgRect)
        return r.isNull ? 0 : Double(r.width * r.height)
    }
}

/// A rectangle expressed as fractions (0…1) of a display's visible frame.
public struct NormalizedRect: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    /// Normalize an absolute frame against a display's visible frame (same coordinate space).
    public init(absolute frame: FrameRect, in visibleFrame: FrameRect) {
        let w = max(visibleFrame.width, 1), h = max(visibleFrame.height, 1)
        self.init(
            x: (frame.x - visibleFrame.x) / w,
            y: (frame.y - visibleFrame.y) / h,
            width: frame.width / w,
            height: frame.height / h
        )
    }

    /// Map back to absolute coordinates inside `visibleFrame`, clamped so the
    /// window stays fully on that display.
    public func denormalized(in visibleFrame: FrameRect) -> FrameRect {
        // Round sizes down and clamp origins *after* rounding so the frame never overshoots the edge.
        let w = (min(max(width, 0.05), 1.0) * visibleFrame.width).rounded(.down)
        let h = (min(max(height, 0.05), 1.0) * visibleFrame.height).rounded(.down)
        let maxX = (visibleFrame.x + visibleFrame.width - w).rounded(.down)
        let maxY = (visibleFrame.y + visibleFrame.height - h).rounded(.down)
        let minX = visibleFrame.x.rounded(.up), minY = visibleFrame.y.rounded(.up)
        let ox = min(max((visibleFrame.x + x * visibleFrame.width).rounded(), minX), maxX)
        let oy = min(max((visibleFrame.y + y * visibleFrame.height).rounded(), minY), maxY)
        return FrameRect(x: ox, y: oy, width: w, height: h)
    }
}

/// A persistent identity for a physical display.
public struct DisplayFingerprint: Codable, Sendable, Hashable, Identifiable {
    /// Persistent hardware UUID from `CGDisplayCreateUUIDFromDisplayID` (survives reboots / replugs).
    public var uuid: String
    /// `NSScreen.localizedName`, e.g. "LG ULTRAGEAR" or "Built-in Retina Display".
    public var name: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var backingScaleFactor: Double
    /// Full display bounds in global top-left coordinates (points).
    public var frame: FrameRect
    /// Usable area excluding menu bar and Dock, in global top-left coordinates (points).
    public var visibleFrame: FrameRect
    public var isBuiltin: Bool
    public var isMain: Bool

    public var id: String { uuid }

    public init(uuid: String, name: String, pixelWidth: Int, pixelHeight: Int, backingScaleFactor: Double,
                frame: FrameRect, visibleFrame: FrameRect, isBuiltin: Bool, isMain: Bool) {
        self.uuid = uuid; self.name = name; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        self.backingScaleFactor = backingScaleFactor; self.frame = frame; self.visibleFrame = visibleFrame
        self.isBuiltin = isBuiltin; self.isMain = isMain
    }
}

/// One application window observed at capture time.
public struct CapturedWindow: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var bundleID: String
    public var appName: String
    /// Window title as reported by AX (already passed through privacy redaction).
    public var title: String
    /// Absolute frame in global top-left coordinates.
    public var absoluteFrame: FrameRect
    /// Frame normalized to the owning display's visible frame.
    public var normalizedFrame: NormalizedRect
    /// `DisplayFingerprint.uuid` of the display containing most of the window.
    public var displayUUID: String
    /// `kAXDocumentAttribute` as a filesystem path, when the app exposes it.
    public var documentPath: String?
    /// Z-order position within its app (0 = front-most window of that app).
    public var windowIndex: Int
    public var isMinimized: Bool
    public var isFullScreen: Bool
    /// True for the focused window of the frontmost app at capture time.
    public var isFocused: Bool

    public init(id: UUID = UUID(), bundleID: String, appName: String, title: String,
                absoluteFrame: FrameRect, normalizedFrame: NormalizedRect, displayUUID: String,
                documentPath: String? = nil, windowIndex: Int = 0, isMinimized: Bool = false,
                isFullScreen: Bool = false, isFocused: Bool = false) {
        self.id = id; self.bundleID = bundleID; self.appName = appName; self.title = title
        self.absoluteFrame = absoluteFrame; self.normalizedFrame = normalizedFrame
        self.displayUUID = displayUUID; self.documentPath = documentPath; self.windowIndex = windowIndex
        self.isMinimized = isMinimized; self.isFullScreen = isFullScreen; self.isFocused = isFocused
    }
}

/// A browser tab captured by `BrowserAdapter`.
public struct BrowserTab: Codable, Sendable, Hashable {
    public var url: String
    public var title: String
    /// Index of the browser window that owned the tab (0 = front window).
    public var windowIndex: Int
    public var isActive: Bool

    public init(url: String, title: String, windowIndex: Int = 0, isActive: Bool = false) {
        self.url = url; self.title = title; self.windowIndex = windowIndex; self.isActive = isActive
    }
}

/// Everything an adapter knows how to restore for one application.
public struct AppResource: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var bundleID: String
    public var appName: String
    /// `AppAdapter.id` that captured / should restore this resource (e.g. "vscode-cursor", "generic-ax").
    public var adapterID: String
    /// Editor / IDE workspace folders, `.xcodeproj` / `.xcworkspace` paths, Finder folders.
    public var workspacePaths: [String]
    /// Terminal working directories (one per tab/window).
    public var terminalDirectories: [String]
    /// Browser tabs (only when the user opted in to tab harvesting).
    public var browserTabs: [BrowserTab]
    /// Plain document files to reopen with the app.
    public var documentPaths: [String]
    /// What this resource can actually restore (subset of the adapter's capabilities).
    public var capabilities: RestoreCapabilitySet
    /// Launch the app if it is not running at restore time.
    public var launchIfNeeded: Bool
    /// Hide the app after restoring (for background utilities).
    public var hideAfterLaunch: Bool

    public init(id: UUID = UUID(), bundleID: String, appName: String, adapterID: String,
                workspacePaths: [String] = [], terminalDirectories: [String] = [],
                browserTabs: [BrowserTab] = [], documentPaths: [String] = [],
                capabilities: RestoreCapabilitySet = [.launch, .geometry],
                launchIfNeeded: Bool = true, hideAfterLaunch: Bool = false) {
        self.id = id; self.bundleID = bundleID; self.appName = appName; self.adapterID = adapterID
        self.workspacePaths = workspacePaths; self.terminalDirectories = terminalDirectories
        self.browserTabs = browserTabs; self.documentPaths = documentPaths
        self.capabilities = capabilities; self.launchIfNeeded = launchIfNeeded
        self.hideAfterLaunch = hideAfterLaunch
    }

    /// True when the resource carries anything beyond "launch the app".
    public var hasRestorableContent: Bool {
        !workspacePaths.isEmpty || !terminalDirectories.isEmpty || !browserTabs.isEmpty || !documentPaths.isEmpty
    }
}
