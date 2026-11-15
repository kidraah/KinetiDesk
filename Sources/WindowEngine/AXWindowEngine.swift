// OPUS — Defensive Accessibility window engine.
//
// Safeguards:
//  • Every AXUIElement call runs on a dedicated serial dispatch queue (custom actor
//    executor), never on the main thread.
//  • Every application and window element gets `AXUIElementSetMessagingTimeout(…, 0.4)`
//    so a hung app costs at most 400 ms per message instead of freezing KinetiDesk.
//  • `AXUIElementIsAttributeSettable` is checked before any move/resize, and each
//    window gets an explicit `WindowRestoreOutcome`.
//  • No private CGS/SkyLight Space APIs: full-screen windows are reported, never forced.
import AppKit
import ApplicationServices
import Foundation
import KinetiModels

/// Value snapshot of a live AX window (AXUIElement refs never leave the actor).
public struct AXWindowInfo: Sendable, Hashable {
    public var index: Int
    public var title: String
    public var frame: FrameRect
    public var documentPath: String?
    public var isMinimized: Bool
    public var isFullScreen: Bool
    public var isFocused: Bool
    public var positionSettable: Bool
    public var sizeSettable: Bool
    public var subrole: String?
    public var role: String?

    /// A real, user-facing window: role AXWindow (Finder's desktop reports AXScrollArea) and a standard
    /// subrole when one is reported (drops sheets, palettes, popovers, system dialogs).
    public var isUserWindow: Bool {
        (role == nil || role == (kAXWindowRole as String))
            && (subrole == nil || subrole == (kAXStandardWindowSubrole as String))
    }
}

/// A request to place one saved window at a concrete target frame.
public struct WindowPlacement: Sendable, Hashable {
    public var saved: CapturedWindow
    public var target: FrameRect
    /// Non-nil when the target display was remapped ("Adapted from External Display …").
    public var displayNote: String?

    public init(saved: CapturedWindow, target: FrameRect, displayNote: String?) {
        self.saved = saved; self.target = target; self.displayNote = displayNote
    }
}

public actor AXWindowEngine {
    /// Per-message AX timeout (seconds).
    public static let messagingTimeout: Float = 0.4

    private let queue = DispatchSerialQueue(label: "dev.kinetidesk.ax", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public init() {}

    // MARK: Permission

    /// Whether KinetiDesk is trusted for Accessibility. With `prompt`, macOS shows its consent dialog.
    public nonisolated static func isTrusted(prompt: Bool = false) -> Bool {
        // Literal key instead of the imported global (not concurrency-safe in Swift 6).
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    // MARK: Capture

    /// Capture standard windows for the given apps, assigning each to a display and
    /// normalizing its frame. Titles are redacted per `privacy`.
    public func captureWindows(apps: [RunningAppInfo], displays: [DisplayFingerprint], privacy: PrivacyRules,
                               frontmostPID: Int32?) -> [CapturedWindow] {
        guard Self.isTrusted() else { return [] }
        var out: [CapturedWindow] = []
        for app in apps where !privacy.isExcluded(bundleID: app.bundleID) {
            let infos = windowInfos(pid: app.pid, finderFolders: app.bundleID == "com.apple.finder").infos
            for info in infos {
                if !info.isUserWindow { continue }
                if info.frame.width < 40 || info.frame.height < 40 { continue }
                let display = DisplayTopology.display(containing: info.frame, in: displays)
                let normalized = display.map { NormalizedRect(absolute: info.frame, in: $0.visibleFrame) }
                    ?? NormalizedRect(x: 0, y: 0, width: 1, height: 1)
                let title = privacy.allowsTitle(for: app.bundleID) ? privacy.redact(info.title) : ""
                out.append(CapturedWindow(
                    bundleID: app.bundleID, appName: app.name, title: title,
                    absoluteFrame: info.frame, normalizedFrame: normalized,
                    displayUUID: display?.uuid ?? "", documentPath: info.documentPath,
                    windowIndex: info.index, isMinimized: info.isMinimized, isFullScreen: info.isFullScreen,
                    isFocused: app.pid == frontmostPID && info.isFocused
                ))
            }
        }
        return out
    }

    /// The focused window of an app (cheap; used on every focus change).
    public func focusedWindow(pid: Int32) -> AXWindowInfo? {
        guard Self.isTrusted() else { return nil }
        let app = appElement(pid)
        guard let win: AXUIElement = copyElement(app, kAXFocusedWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(win, Self.messagingTimeout)
        return info(for: win, index: 0, focused: true)
    }

    /// Number of standard windows an app currently has; -1 when it timed out / is unavailable.
    public func windowCount(pid: Int32) -> Int {
        let r = windowInfos(pid: pid)
        if r.error == .cannotComplete { return -1 }
        return r.infos.filter(\.isUserWindow).count
    }

    // MARK: Restore

    /// Match each placement to a live window of `pid` and apply its frame.
    /// Windows are raised back-to-front so the saved z-order is recreated.
    public func place(_ placements: [WindowPlacement], pid: Int32) -> [WindowRestoreResult] {
        guard !placements.isEmpty else { return [] }
        guard Self.isTrusted() else {
            return placements.map { result($0, .permissionMissing) }
        }

        let app = appElement(pid)
        var windowsValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsValue)
        if err == .cannotComplete { return placements.map { result($0, .appTimedOut) } }
        if err == .apiDisabled { return placements.map { result($0, .permissionMissing) } }
        let elements = (windowsValue as? [AXUIElement]) ?? []
        var live: [(element: AXUIElement, info: AXWindowInfo)] = []
        for (i, el) in elements.enumerated() {
            AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
            if let info = info(for: el, index: i, focused: false), info.isUserWindow {
                live.append((el, info))
            }
        }

        // Greedy best-match assignment, highest scores first.
        var candidates: [(placement: Int, window: Int, score: Int)] = []
        for (pi, p) in placements.enumerated() {
            for (wi, w) in live.enumerated() {
                candidates.append((pi, wi, Self.matchScore(saved: p.saved, live: w.info)))
            }
        }
        candidates.sort { $0.score > $1.score }
        var assigned: [Int: Int] = [:], claimed = Set<Int>()
        for c in candidates where assigned[c.placement] == nil && !claimed.contains(c.window) {
            assigned[c.placement] = c.window
            claimed.insert(c.window)
        }

        var results: [WindowRestoreResult] = []
        var raiseOrder: [(index: Int, element: AXUIElement)] = []
        for (pi, p) in placements.enumerated() {
            guard let wi = assigned[pi] else {
                results.append(result(p, .windowNotFound)); continue
            }
            let (el, info) = live[wi]
            if p.saved.isFullScreen || info.isFullScreen {
                var r = result(p, .skipped)
                r.spaceNote = "Full-screen window lives in its own Space; left for macOS to manage."
                results.append(r); continue
            }
            if info.isMinimized && !p.saved.isMinimized {
                _ = AXUIElementSetAttributeValue(el, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            guard info.positionSettable else {
                results.append(result(p, .attributeUnsupported, applied: info.frame)); continue
            }
            let outcome = apply(frame: p.target, to: el, sizeSettable: info.sizeSettable)
            switch outcome {
            case .timedOut:
                results.append(result(p, .appTimedOut))
            case .failed:
                results.append(result(p, .attributeUnsupported, applied: readFrame(el)))
            case .applied(let applied):
                let drift = Self.drift(applied, p.target)
                let base: WindowRestoreOutcome = (p.displayNote == nil && drift <= Self.exactTolerance) ? .restoredExact : .restoredAdapted
                var r = result(p, base, applied: applied)
                if !info.sizeSettable {
                    r.spaceNote = "Window size is fixed by the app; position applied."
                } else if drift > Self.exactTolerance {
                    r.spaceNote = "macOS or the app adjusted it to \(Int(applied.width))×\(Int(applied.height)) (saved \(Int(p.target.width))×\(Int(p.target.height)))."
                }
                results.append(r)
                raiseOrder.append((p.saved.windowIndex, el))
            }
            if p.saved.isMinimized && !info.isMinimized {
                _ = AXUIElementSetAttributeValue(el, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            }
        }
        // Raise back-to-front: highest saved index first, index 0 ends on top.
        for item in raiseOrder.sorted(by: { $0.index > $1.index }) {
            _ = AXUIElementPerformAction(item.element, kAXRaiseAction as CFString)
        }
        return results
    }

    /// Points of slack before a placement counts as "adapted" (terminals snap to character cells).
    static let exactTolerance: Double = 6

    /// Largest edge difference between two frames.
    static func drift(_ a: FrameRect, _ b: FrameRect) -> Double {
        max(abs(a.x - b.x), abs(a.y - b.y), abs(a.width - b.width), abs(a.height - b.height))
    }

    // MARK: Matching

    /// Higher is better. Document path > exact title > fuzzy title > z-order.
    static func matchScore(saved: CapturedWindow, live: AXWindowInfo) -> Int {
        var score = 0
        if let d = saved.documentPath, !d.isEmpty, d == live.documentPath { score += 1000 }
        let a = saved.title.lowercased(), b = live.title.lowercased()
        if !a.isEmpty && a == b {
            score += 500
        } else if !a.isEmpty && !b.isEmpty {
            let ta = Set(a.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            let tb = Set(b.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            if !ta.isEmpty && !tb.isEmpty {
                score += Int(300.0 * Double(ta.intersection(tb).count) / Double(ta.union(tb).count))
            }
        }
        score += max(0, 50 - 10 * abs(saved.windowIndex - live.index))
        return score
    }

    // MARK: AX primitives

    private enum ApplyOutcome { case applied(FrameRect), timedOut, failed }

    private func appElement(_ pid: Int32) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
        return app
    }

    private func windowInfos(pid: Int32, finderFolders: Bool = false) -> (infos: [AXWindowInfo], error: AXError) {
        let app = appElement(pid)
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let elements = value as? [AXUIElement] else { return ([], err) }
        let focused: AXUIElement? = copyElement(app, kAXFocusedWindowAttribute)
        var infos: [AXWindowInfo] = []
        for (i, el) in elements.enumerated() {
            AXUIElementSetMessagingTimeout(el, Self.messagingTimeout)
            let isFocused = focused.map { CFEqual($0, el) } ?? false
            if var info = info(for: el, index: i, focused: isFocused) {
                if finderFolders, info.documentPath == nil, info.isUserWindow { info.documentPath = finderFolder(of: el) }
                infos.append(info)
            }
        }
        return (infos, .success)
    }

    private func info(for window: AXUIElement, index: Int, focused: Bool) -> AXWindowInfo? {
        guard let frame = readFrame(window) else { return nil }
        var posSettable = DarwinBoolean(false), sizeSettable = DarwinBoolean(false)
        _ = AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &posSettable)
        _ = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &sizeSettable)
        return AXWindowInfo(
            index: index,
            title: copyString(window, kAXTitleAttribute) ?? "",
            frame: frame,
            documentPath: copyString(window, kAXDocumentAttribute).flatMap(Self.pathFromDocument),
            isMinimized: copyBool(window, kAXMinimizedAttribute) ?? false,
            isFullScreen: copyBool(window, "AXFullScreen") ?? false,
            isFocused: focused,
            positionSettable: posSettable.boolValue,
            sizeSettable: sizeSettable.boolValue,
            subrole: copyString(window, kAXSubroleAttribute),
            role: copyString(window, kAXRoleAttribute)
        )
    }

    /// The folder a Finder window shows, read purely through Accessibility: Finder doesn't publish
    /// `AXDocument`, but every listed item carries an `AXURL`, and its parent is the folder. This avoids
    /// the Automation ("control Finder") prompt entirely. Nil for empty folders and non-browser windows.
    private func finderFolder(of window: AXUIElement) -> String? {
        var budget = 220   // elements visited; keeps a huge window cheap
        func firstItemURL(_ el: AXUIElement, depth: Int) -> URL? {
            guard depth < 10, budget > 0 else { return nil }
            budget -= 1
            // Sidebar entries also have AXURL; real items additionally have AXFilename.
            if let name = copyString(el, "AXFilename"), !name.isEmpty {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, "AXURL" as CFString, &value) == .success {
                    if let u = value as? URL { return u }
                    if let str = value as? String, let u = URL(string: str) { return u }
                }
            }
            var children: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &children) == .success,
                  let list = children as? [AXUIElement] else { return nil }
            for child in list.prefix(14) {
                AXUIElementSetMessagingTimeout(child, Self.messagingTimeout)
                if let u = firstItemURL(child, depth: depth + 1) { return u }
            }
            return nil
        }
        guard let item = firstItemURL(window, depth: 0) else { return nil }
        // Items are file-reference URLs (file:///.file/id=…); resolving one is a name lookup, not a read.
        guard let path = (item as NSURL).filePathURL?.path, path.hasPrefix("/") else { return nil }
        let folder = (path as NSString).deletingLastPathComponent
        return folder.isEmpty ? nil : folder
    }

    /// Position → size → position again: moving first avoids the app clamping the new size
    /// to the old display; the second move corrects for apps that re-anchor on resize.
    private func apply(frame: FrameRect, to window: AXUIElement, sizeSettable: Bool) -> ApplyOutcome {
        var origin = CGPoint(x: frame.x, y: frame.y)
        var size = CGSize(width: frame.width, height: frame.height)
        guard let posValue = AXValueCreate(.cgPoint, &origin), let sizeValue = AXValueCreate(.cgSize, &size) else {
            return .failed
        }
        let e1 = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        if e1 == .cannotComplete { return .timedOut }
        if sizeSettable {
            let e2 = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
            if e2 == .cannotComplete { return .timedOut }
        }
        let e3 = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        if e3 == .cannotComplete { return .timedOut }
        if e1 != .success && e3 != .success { return .failed }
        return .applied(readFrame(window) ?? frame)
    }

    private func readFrame(_ el: AXUIElement) -> FrameRect? {
        guard let posValue = copyAXValue(el, kAXPositionAttribute),
              let sizeValue = copyAXValue(el, kAXSizeAttribute) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &pos), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return FrameRect(x: pos.x, y: pos.y, width: size.width, height: size.height)
    }

    private func copyAXValue(_ el: AXUIElement, _ attr: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        return (value as! AXValue)
    }

    private func copyString(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func copyBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    private func copyElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        return (value as! AXUIElement)
    }

    /// `kAXDocumentAttribute` is usually a `file://` URL string.
    static func pathFromDocument(_ raw: String) -> String? {
        if raw.hasPrefix("file://") { return URL(string: raw)?.path }
        return raw.hasPrefix("/") ? raw : nil
    }

    private func result(_ p: WindowPlacement, _ outcome: WindowRestoreOutcome, applied: FrameRect? = nil) -> WindowRestoreResult {
        WindowRestoreResult(id: p.saved.id, bundleID: p.saved.bundleID, appName: p.saved.appName,
                            title: p.saved.title, outcome: outcome, targetFrame: p.target,
                            appliedFrame: applied, displayNote: p.displayNote)
    }
}
