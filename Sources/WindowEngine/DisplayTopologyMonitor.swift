// OPUS — Persistent display fingerprints, normalized geometry and single-screen remapping.
import AppKit
import CoreGraphics
import Foundation
import KinetiModels

/// Pure, testable topology math (no AppKit state).
public enum DisplayTopology {
    /// The display containing the largest part of `frame`, else the nearest by centre distance.
    public static func display(containing frame: FrameRect, in displays: [DisplayFingerprint]) -> DisplayFingerprint? {
        guard !displays.isEmpty else { return nil }
        let best = displays.max { $0.frame.intersectionArea(with: frame) < $1.frame.intersectionArea(with: frame) }
        if let best, best.frame.intersectionArea(with: frame) > 0 { return best }
        return displays.min {
            hypot($0.frame.midX - frame.midX, $0.frame.midY - frame.midY)
                < hypot($1.frame.midX - frame.midX, $1.frame.midY - frame.midY)
        }
    }

    /// Map every saved display onto a currently connected one.
    ///
    /// Priority: same persistent UUID → same name + resolution (UUID drift) → for a
    /// saved *external* display, an unused connected external with the closest aspect
    /// ratio → the built-in display → the main display.
    public static func mappings(saved: [DisplayFingerprint], current: [DisplayFingerprint]) -> [DisplayMapping] {
        guard !current.isEmpty else { return [] }
        let currentByUUID = Dictionary(current.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        let exactUUIDs = Set(saved.map(\.uuid)).intersection(currentByUUID.keys)
        var usedTargets = exactUUIDs
        let builtin = current.first(where: \.isBuiltin)
        let main = current.first(where: \.isMain) ?? current[0]

        return saved.map { s in
            if let c = currentByUUID[s.uuid] {
                return DisplayMapping(savedDisplayUUID: s.uuid, savedDisplayName: s.name,
                                      targetDisplayUUID: c.uuid, targetDisplayName: c.name, kind: .exact)
            }
            if let twin = current.first(where: {
                !usedTargets.contains($0.uuid) && $0.name == s.name
                    && $0.pixelWidth == s.pixelWidth && $0.pixelHeight == s.pixelHeight
            }) {
                usedTargets.insert(twin.uuid)
                return DisplayMapping(savedDisplayUUID: s.uuid, savedDisplayName: s.name,
                                      targetDisplayUUID: twin.uuid, targetDisplayName: twin.name, kind: .adaptedBySimilarity)
            }
            if !s.isBuiltin {
                let aspect = s.frame.width / max(s.frame.height, 1)
                let externals = current.filter { !$0.isBuiltin && !usedTargets.contains($0.uuid) }
                if let similar = externals.min(by: {
                    abs($0.frame.width / max($0.frame.height, 1) - aspect) < abs($1.frame.width / max($1.frame.height, 1) - aspect)
                }) {
                    usedTargets.insert(similar.uuid)
                    return DisplayMapping(savedDisplayUUID: s.uuid, savedDisplayName: s.name,
                                          targetDisplayUUID: similar.uuid, targetDisplayName: similar.name,
                                          kind: .adaptedBySimilarity)
                }
                if let builtin {
                    return DisplayMapping(savedDisplayUUID: s.uuid, savedDisplayName: s.name,
                                          targetDisplayUUID: builtin.uuid, targetDisplayName: builtin.name,
                                          kind: .adaptedToBuiltin)
                }
            }
            return DisplayMapping(savedDisplayUUID: s.uuid, savedDisplayName: s.name,
                                  targetDisplayUUID: main.uuid, targetDisplayName: main.name, kind: .adaptedToMain)
        }
    }

    /// Concrete target frame for a saved window on the current topology.
    /// Exact display + unchanged visible frame → absolute frame; otherwise the normalized
    /// frame is re-projected into the target display's visible frame.
    public static func targetFrame(for window: CapturedWindow, savedDisplays: [DisplayFingerprint],
                                   current: [DisplayFingerprint], mappings: [DisplayMapping])
        -> (frame: FrameRect, mapping: DisplayMapping?)? {
        guard !current.isEmpty else { return nil }
        let currentByUUID = Dictionary(current.map { ($0.uuid, $0) }, uniquingKeysWith: { a, _ in a })
        let mapping = mappings.first { $0.savedDisplayUUID == window.displayUUID }
        let target = mapping.flatMap { currentByUUID[$0.targetDisplayUUID] }
            ?? currentByUUID[window.displayUUID]
            ?? current.first(where: \.isMain) ?? current[0]
        let saved = savedDisplays.first { $0.uuid == window.displayUUID }

        if target.uuid == window.displayUUID, let saved, saved.visibleFrame == target.visibleFrame {
            return (window.absoluteFrame, mapping)
        }
        return (window.normalizedFrame.denormalized(in: target.visibleFrame), mapping)
    }
}

/// Live view of connected displays. Publishes changes through `onChange`.
@MainActor
public final class DisplayTopologyMonitor {
    public private(set) var displays: [DisplayFingerprint] = []
    public var onChange: (([DisplayFingerprint]) -> Void)?
    private var observer: NSObjectProtocol?

    public init() {
        displays = Self.currentDisplays()
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    public func refresh() {
        let now = Self.currentDisplays()
        guard now != displays else { return }
        displays = now
        onChange?(now)
    }

    /// Fingerprint every connected `NSScreen`, converting frames to global top-left coordinates.
    public static func currentDisplays() -> [DisplayFingerprint] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let primaryHeight = primary.frame.height
        let mainID = CGMainDisplayID()

        func flip(_ r: CGRect) -> FrameRect {
            FrameRect(x: r.origin.x, y: primaryHeight - (r.origin.y + r.height), width: r.width, height: r.height)
        }

        return screens.compactMap { screen -> DisplayFingerprint? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            var pixelW = Int(CGDisplayPixelsWide(displayID)), pixelH = Int(CGDisplayPixelsHigh(displayID))
            if let mode = CGDisplayCopyDisplayMode(displayID) {
                pixelW = mode.pixelWidth; pixelH = mode.pixelHeight
            }
            return DisplayFingerprint(
                uuid: persistentUUID(for: displayID),
                name: screen.localizedName,
                pixelWidth: pixelW, pixelHeight: pixelH,
                backingScaleFactor: Double(screen.backingScaleFactor),
                frame: flip(screen.frame),
                visibleFrame: flip(screen.visibleFrame),
                isBuiltin: CGDisplayIsBuiltin(displayID) != 0,
                isMain: displayID == mainID
            )
        }
    }

    /// Persistent hardware UUID via `CGDisplayCreateUUIDFromDisplayID` → `CFUUIDCreateString`.
    /// Falls back to vendor/model/serial when the UUID is unavailable.
    public nonisolated static func persistentUUID(for displayID: CGDirectDisplayID) -> String {
        if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let string = CFUUIDCreateString(nil, uuid) {
            return string as String
        }
        return "display-\(CGDisplayVendorNumber(displayID))-\(CGDisplayModelNumber(displayID))-\(CGDisplaySerialNumber(displayID))"
    }
}
