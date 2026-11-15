// OPUS — Tests for frozen models, display topology math, window matching and privacy.
import Foundation
import Testing
@testable import KinetiEngine
import KinetiModels

private func display(_ uuid: String, name: String, x: Double, y: Double, w: Double, h: Double,
                     builtin: Bool = false, main: Bool = false, menuBar: Double = 25) -> DisplayFingerprint {
    DisplayFingerprint(uuid: uuid, name: name, pixelWidth: Int(w * 2), pixelHeight: Int(h * 2), backingScaleFactor: 2,
                       frame: FrameRect(x: x, y: y, width: w, height: h),
                       visibleFrame: FrameRect(x: x, y: y + menuBar, width: w, height: h - menuBar),
                       isBuiltin: builtin, isMain: main)
}

private let lg = display("LG-UUID", name: "LG ULTRAGEAR", x: 0, y: 0, w: 1920, h: 1080, main: true)
private let mbp = display("MBP-UUID", name: "Built-in Retina Display", x: 1920, y: 200, w: 1512, h: 982, builtin: true)

@Suite("Geometry")
struct GeometryTests {
    @Test func normalizedRoundTrip() {
        let vf = lg.visibleFrame
        let frame = FrameRect(x: 960, y: 25, width: 960, height: 1055)
        let n = NormalizedRect(absolute: frame, in: vf)
        #expect(abs(n.x - 0.5) < 0.0001)
        #expect(abs(n.width - 0.5) < 0.0001)
        #expect(n.denormalized(in: vf) == frame)
    }

    @Test func denormalizeClampsOnSmallerDisplay() {
        let n = NormalizedRect(x: 0.9, y: 0.9, width: 0.5, height: 0.5)
        let r = n.denormalized(in: mbp.visibleFrame)
        #expect(r.x + r.width <= mbp.visibleFrame.x + mbp.visibleFrame.width)
        #expect(r.y + r.height <= mbp.visibleFrame.y + mbp.visibleFrame.height)
        #expect(r.x >= mbp.visibleFrame.x)
    }

    @Test func displayContainingPicksLargestOverlap() {
        let straddling = FrameRect(x: 1800, y: 300, width: 600, height: 400) // mostly on the MacBook
        #expect(DisplayTopology.display(containing: straddling, in: [lg, mbp])?.uuid == "MBP-UUID")
        let offscreen = FrameRect(x: -5000, y: 0, width: 100, height: 100)
        #expect(DisplayTopology.display(containing: offscreen, in: [lg, mbp])?.uuid == "LG-UUID")
    }
}

@Suite("Display remapping")
struct DisplayMappingTests {
    @Test func exactWhenSameUUIDConnected() {
        let m = DisplayTopology.mappings(saved: [lg, mbp], current: [lg, mbp])
        #expect(m.allSatisfy { $0.kind == .exact })
    }

    @Test func externalToBuiltinWhenUnplugged() {
        var single = mbp
        single.isMain = true
        let m = DisplayTopology.mappings(saved: [lg, mbp], current: [single])
        let ext = try! #require(m.first { $0.savedDisplayUUID == "LG-UUID" })
        #expect(ext.kind == .adaptedToBuiltin)
        #expect(ext.targetDisplayUUID == "MBP-UUID")
        #expect(ext.note == "Adapted from External Display (LG ULTRAGEAR) to Built-in Display")
    }

    @Test func uuidDriftMatchesByNameAndResolution() {
        var replugged = lg
        replugged.uuid = "LG-NEW-UUID"
        let m = DisplayTopology.mappings(saved: [lg], current: [replugged, mbp])
        #expect(m.first?.kind == .adaptedBySimilarity)
        #expect(m.first?.targetDisplayUUID == "LG-NEW-UUID")
    }

    @Test func differentExternalMonitorPreferredOverBuiltin() {
        let dell = display("DELL", name: "DELL U2723QE", x: 0, y: 0, w: 2560, h: 1440, main: true)
        let m = DisplayTopology.mappings(saved: [lg], current: [mbp, dell])
        #expect(m.first?.targetDisplayUUID == "DELL")
    }

    @Test func targetFrameUsesAbsoluteWhenUnchanged() {
        let frame = FrameRect(x: 100, y: 100, width: 800, height: 600)
        let w = CapturedWindow(bundleID: "a", appName: "A", title: "t", absoluteFrame: frame,
                               normalizedFrame: NormalizedRect(absolute: frame, in: lg.visibleFrame), displayUUID: "LG-UUID")
        let m = DisplayTopology.mappings(saved: [lg], current: [lg, mbp])
        let t = DisplayTopology.targetFrame(for: w, savedDisplays: [lg], current: [lg, mbp], mappings: m)
        #expect(t?.frame == frame)
        #expect(t?.mapping?.isAdapted == false)
    }

    @Test func targetFrameReprojectsOntoBuiltin() {
        // Left half of the LG → left half of the MacBook's visible frame.
        let frame = FrameRect(x: 0, y: 25, width: 960, height: 1055)
        let w = CapturedWindow(bundleID: "a", appName: "A", title: "t", absoluteFrame: frame,
                               normalizedFrame: NormalizedRect(absolute: frame, in: lg.visibleFrame), displayUUID: "LG-UUID")
        let m = DisplayTopology.mappings(saved: [lg, mbp], current: [mbp])
        let t = try! #require(DisplayTopology.targetFrame(for: w, savedDisplays: [lg, mbp], current: [mbp], mappings: m))
        #expect(t.mapping?.kind == .adaptedToBuiltin)
        #expect(t.frame.x == mbp.visibleFrame.x)
        #expect(abs(t.frame.width - mbp.visibleFrame.width / 2) <= 1)
    }
}

@Suite("Window matching")
struct WindowMatchingTests {
    private func live(_ title: String, index: Int, doc: String? = nil) -> AXWindowInfo {
        AXWindowInfo(index: index, title: title, frame: .zero, documentPath: doc, isMinimized: false,
                     isFullScreen: false, isFocused: false, positionSettable: true, sizeSettable: true, subrole: nil)
    }

    @Test func documentBeatsTitleBeatsIndex() {
        let saved = CapturedWindow(bundleID: "x", appName: "X", title: "auth.ts — GODSEYE", absoluteFrame: .zero,
                                   normalizedFrame: NormalizedRect(x: 0, y: 0, width: 1, height: 1), displayUUID: "",
                                   documentPath: "/p/auth.ts", windowIndex: 1)
        let byDoc = AXWindowEngine.matchScore(saved: saved, live: live("other", index: 3, doc: "/p/auth.ts"))
        let byTitle = AXWindowEngine.matchScore(saved: saved, live: live("auth.ts — GODSEYE", index: 3))
        let fuzzy = AXWindowEngine.matchScore(saved: saved, live: live("login.ts — GODSEYE", index: 3))
        let byIndex = AXWindowEngine.matchScore(saved: saved, live: live("Untitled", index: 1))
        #expect(byDoc > byTitle)
        #expect(byTitle > fuzzy)
        #expect(fuzzy > byIndex)
    }

    @Test func documentAttributeParsing() {
        #expect(AXWindowEngine.pathFromDocument("file:///Users/me/a%20b.txt") == "/Users/me/a b.txt")
        #expect(AXWindowEngine.pathFromDocument("/tmp/x") == "/tmp/x")
        #expect(AXWindowEngine.pathFromDocument("untitled") == nil)
    }
}

@Suite("Snapshots & privacy")
struct SnapshotPrivacyTests {
    @Test func promoteToProfileRegeneratesIDs() {
        let w = CapturedWindow(bundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor", title: "GODSEYE",
                               absoluteFrame: .zero, normalizedFrame: NormalizedRect(x: 0, y: 0, width: 1, height: 1),
                               displayUUID: "LG-UUID", isFocused: true)
        let a = AppResource(bundleID: w.bundleID, appName: "Cursor", adapterID: "vscode-cursor",
                            workspacePaths: ["/Users/me/Projects/GODSEYE"])
        let snap = ContextSnapshot(trigger: .manual, label: "GODSEYE · Thu", projectName: "GODSEYE",
                                   stickyNote: "Refresh-token handling still needs testing", apps: [a], windows: [w],
                                   displays: [lg])
        let p = snap.promoteToProfile(name: "GODSEYE Dev")
        #expect(p.name == "GODSEYE Dev")
        #expect(p.sourceSnapshotID == snap.id)
        #expect(p.windows.first?.id != w.id)
        #expect(p.apps.first?.id != a.id)
        #expect(p.windows.first?.isFocused == false)
        #expect(p.notes == "Refresh-token handling still needs testing")
        #expect(p.apps.first?.workspacePaths == ["/Users/me/Projects/GODSEYE"])
        #expect(snap.allPaths == ["/Users/me/Projects/GODSEYE"])
    }

    @Test func redactionAndDomainFilter() {
        let rules = PrivacyRules.default
        #expect(rules.redact("Inbox — me@example.com") == "Inbox — •••")
        #expect(!rules.allowsURL("https://accounts.google.com/signin"))
        #expect(!rules.allowsURL("https://www.mybank.com/"))
        #expect(rules.allowsURL("https://developer.apple.com/documentation"))
        #expect(rules.isExcluded(bundleID: "com.1password.1password"))
    }

    @MainActor @Test func privacyControllerPauseAndSanitize() {
        let pc = PrivacyController()
        #expect(!pc.isPaused)
        pc.pause(minutes: 15)
        #expect(pc.isPaused && pc.isPrivateMode)
        let e = ActivityEvent(start: Date(), bundleID: "com.apple.Safari", appName: "Safari",
                              windowTitle: "mail me@x.io", url: "https://example.com")
        #expect(pc.sanitize(e) == nil)
        pc.resume()
        let clean = pc.sanitize(e)
        #expect(clean?.windowTitle == "mail •••")
        #expect(clean?.url == nil) // tab harvesting is opt-in
        pc.setBrowserTabHarvesting(true)
        #expect(pc.sanitize(e)?.url == "https://example.com")
        pc.excludeTitles(bundleID: "com.apple.Safari")
        #expect(pc.sanitize(e)?.windowTitle == nil)
    }

    @Test func codableRoundTrip() throws {
        let report = RestorationReport(sourceID: UUID(), sourceName: "Dev", sourceKind: .profile, accessibilityTrusted: true,
                                       windowResults: [WindowRestoreResult(id: UUID(), bundleID: "a", appName: "A",
                                                                           title: "t", outcome: .restoredAdapted)])
        let data = try JSONEncoder.kineti.encode(report)
        let back = try JSONDecoder.kineti.decode(RestorationReport.self, from: data)
        #expect(back.windowsRestored == 1)
        #expect(back.sourceName == "Dev")
        #expect(RestoreCapabilitySet([.launch, .tabs]).labels == ["Launch", "Tabs"])
    }

    @Test func pathAbbreviation() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(KinetiPaths.abbreviate(home + "/Projects/X") == "~/Projects/X")
        #expect(KinetiPaths.expand("~/Projects/X") == home + "/Projects/X")
        #expect(KinetiPaths.abbreviate("/opt/x") == "/opt/x")
    }

    @Test func timeoutReturnsFallback() async {
        let v = await withTimeout(0.05, fallback: -1) {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return 1
        }
        #expect(v == -1)
        let fast = await withTimeout(1, fallback: -1) { 7 }
        #expect(fast == 7)
    }
}

@Suite("Idempotent restore")
struct IdempotentRestoreTests {
    private func res(dirs: [String] = [], docs: [String] = [], ws: [String] = [], tabs: [String] = []) -> AppResource {
        AppResource(bundleID: "x", appName: "X", adapterID: "t", workspacePaths: ws, terminalDirectories: dirs,
                    browserTabs: tabs.map { BrowserTab(url: $0, title: $0) }, documentPaths: docs)
    }

    @Test func dropsWhatIsAlreadyOpen() {
        let saved = res(dirs: ["~/code", "/tmp/a"], docs: ["~/notes.md"], ws: ["~/proj/"], tabs: ["https://a", "https://b"])
        let live = res(dirs: [NSHomeDirectory() + "/code"], ws: [NSHomeDirectory() + "/proj"], tabs: ["https://a"])
        let out = WorkspaceRestorer.subtracting(live: live, liveDocuments: [NSHomeDirectory() + "/notes.md"], from: saved)
        #expect(out.terminalDirectories == ["/tmp/a"])
        #expect(out.documentPaths.isEmpty)
        #expect(out.workspacePaths.isEmpty)
        #expect(out.browserTabs.map(\.url) == ["https://b"])
    }

    @Test func nothingOpenKeepsEverything() {
        let saved = res(dirs: ["~/code"], docs: ["/d.txt"])
        let out = WorkspaceRestorer.subtracting(live: res(), liveDocuments: [], from: saved)
        #expect(out.terminalDirectories == [NSHomeDirectory() + "/code"])
        #expect(out.documentPaths == ["/d.txt"])
    }

    @Test func terminalDuplicatesAreCounted() {
        #expect(WorkspaceRestorer.multisetDifference(["/a", "/a", "/b"], ["/a"]) == ["/a", "/b"])
        #expect(WorkspaceRestorer.multisetDifference(["/a"], ["/a", "/a"]).isEmpty)
    }

    @Test func driftTolerance() {
        let a = FrameRect(x: 0, y: 0, width: 1024, height: 800)
        #expect(AXWindowEngine.drift(a, FrameRect(x: 2, y: 0, width: 1024, height: 797)) <= AXWindowEngine.exactTolerance)
        #expect(AXWindowEngine.drift(a, FrameRect(x: 0, y: 0, width: 1024, height: 770)) > AXWindowEngine.exactTolerance)
    }

    @Test func desktopScrollAreaIsNotAWindow() {
        var w = AXWindowInfo(index: 0, title: "", frame: .zero, documentPath: nil, isMinimized: false, isFullScreen: false,
                             isFocused: false, positionSettable: true, sizeSettable: true, subrole: nil, role: "AXScrollArea")
        #expect(!w.isUserWindow)
        w.role = "AXWindow"; w.subrole = "AXStandardWindow"
        #expect(w.isUserWindow)
        w.subrole = "AXFloatingWindow"
        #expect(!w.isUserWindow)
    }
}
