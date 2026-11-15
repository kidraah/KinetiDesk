// OPUS — Capture the live desktop, build transparent pre-flight plans, and run staged restores.
//
// Restore stages:
//   1. (optional) hide apps that are not part of the profile
//   2. adapters launch apps + reopen resources (concurrently, each bounded)
//   3. wait for each app's windows to appear (bounded polling, off-main AX)
//   4. remap displays, apply geometry via AXWindowEngine, second pass for late windows
//   5. activate the previously frontmost app, return a full RestorationReport
import AppKit
import Foundation
import KinetiModels

/// What a capture produced (shared by snapshots and profiles).
public struct DesktopCapture: Sendable {
    public var apps: [AppResource]
    public var windows: [CapturedWindow]
    public var displays: [DisplayFingerprint]
    public var frontmostBundleID: String?
    public var capturedAt: Date

    public init(apps: [AppResource], windows: [CapturedWindow], displays: [DisplayFingerprint],
                frontmostBundleID: String?, capturedAt: Date) {
        self.apps = apps; self.windows = windows; self.displays = displays
        self.frontmostBundleID = frontmostBundleID; self.capturedAt = capturedAt
    }
}

/// Something that can be restored: a profile or a snapshot.
public struct RestoreSource: Sendable {
    public var id: UUID
    public var name: String
    public var kind: RestorationReport.SourceKind
    public var apps: [AppResource]
    public var windows: [CapturedWindow]
    public var displays: [DisplayFingerprint]
    public var stickyNote: String?
    public var frontmostBundleID: String?
    public var hideOtherApps: Bool

    public init(profile: WorkspaceProfile) {
        id = profile.id; name = profile.name; kind = .profile; apps = profile.apps
        windows = profile.windows; displays = profile.displays
        stickyNote = profile.notes.isEmpty ? nil : profile.notes
        frontmostBundleID = profile.windows.first(where: \.isFocused)?.bundleID
        hideOtherApps = profile.hideOtherApps
    }

    public init(snapshot: ContextSnapshot) {
        id = snapshot.id; name = snapshot.label; kind = .snapshot; apps = snapshot.apps
        windows = snapshot.windows; displays = snapshot.displays; stickyNote = snapshot.stickyNote
        frontmostBundleID = snapshot.frontmostBundleID; hideOtherApps = false
    }
}

/// Progress callbacks for the UI.
public enum RestoreProgress: Sendable {
    case stage(String)
    case app(String, AppRestoreOutcome)
    case windows(String, Int, Int)
}

@MainActor
public final class WorkspaceRestorer {
    private let ax: AXWindowEngine
    private let registry: any AppAdapterProviding

    /// Apps that are never captured (system UI, KinetiDesk itself).
    public static let ignoredBundleIDs: Set<String> = [
        KinetiDeskInfo.bundleIdentifier, "com.apple.dock", "com.apple.systemuiserver",
        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.loginwindow",
        "com.apple.WindowManager", "com.apple.Spotlight",
    ]

    public init(ax: AXWindowEngine, registry: any AppAdapterProviding) {
        self.ax = ax
        self.registry = registry
    }

    // MARK: - Capture

    public func captureDesktop(privacy: PrivacyRules) async -> DesktopCapture {
        let displays = DisplayTopologyMonitor.currentDisplays()
        let frontmost = NSWorkspace.shared.frontmostApplication
        let running = Self.runningApps(privacy: privacy)

        let windows = await ax.captureWindows(apps: running, displays: displays, privacy: privacy,
                                              frontmostPID: frontmost?.processIdentifier)
        let windowsByApp = Dictionary(grouping: windows, by: \.bundleID)
        let options = CaptureOptions(privacy: privacy)
        let axTrusted = AXWindowEngine.isTrusted()
        let registry = self.registry

        // Capture each app concurrently; each adapter is bounded so one slow app can't stall capture.
        var resources: [AppResource] = await withTaskGroup(of: AppResource?.self) { group in
            for app in running {
                let appWindows = windowsByApp[app.bundleID] ?? []
                // With AX, only apps with real windows; without AX, every visible app.
                if axTrusted && appWindows.isEmpty && app.bundleID != "com.apple.finder" { continue }
                if !axTrusted && app.isHidden { continue }
                group.addTask {
                    let adapter = registry.adapter(forBundleID: app.bundleID)
                    let fallback = AppResource(bundleID: app.bundleID, appName: app.name, adapterID: adapter.id,
                                               capabilities: appWindows.isEmpty ? [.launch] : [.launch, .geometry])
                    var resource = await withTimeout(2.5, fallback: fallback) {
                        await adapter.capture(app: app, windows: appWindows, options: options)
                    }
                    if !appWindows.isEmpty { resource.capabilities.insert(.geometry) }
                    // Finder with no windows and nothing to reopen is noise.
                    if app.bundleID == "com.apple.finder" && appWindows.isEmpty && !resource.hasRestorableContent {
                        return nil
                    }
                    return resource
                }
            }
            var out: [AppResource] = []
            for await r in group { if let r { out.append(r) } }
            return out
        }
        // Stable order: frontmost first, then by first window z-order / name.
        let frontID = frontmost?.bundleIdentifier
        resources.sort { a, b in
            if a.bundleID == frontID { return true }
            if b.bundleID == frontID { return false }
            return a.appName.localizedCaseInsensitiveCompare(b.appName) == .orderedAscending
        }
        let keptIDs = Set(resources.map(\.bundleID))
        return DesktopCapture(apps: resources, windows: windows.filter { keptIDs.contains($0.bundleID) },
                              displays: displays, frontmostBundleID: frontID, capturedAt: Date())
    }

    /// Regular (Dock-visible) running apps as Sendable snapshots.
    public static func runningApps(privacy: PrivacyRules) -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.compactMap { app -> RunningAppInfo? in
            guard app.activationPolicy == .regular, let bid = app.bundleIdentifier,
                  !ignoredBundleIDs.contains(bid), !privacy.isExcluded(bundleID: bid),
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
            return RunningAppInfo(pid: app.processIdentifier, bundleID: bid, name: app.localizedName ?? bid,
                                  bundleURL: app.bundleURL, isActive: app.isActive, isHidden: app.isHidden)
        }
    }

    // MARK: - Plan

    public func plan(for source: RestoreSource) -> RestorePlan {
        let current = DisplayTopologyMonitor.currentDisplays()
        let mappings = DisplayTopology.mappings(saved: source.displays, current: current)
        let trusted = AXWindowEngine.isTrusted()
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

        let items = source.apps.map { res -> RestorePlan.Item in
            let adapter = registry.adapter(id: res.adapterID) ?? registry.adapter(forBundleID: res.bundleID)
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: res.bundleID) != nil
            let wins = source.windows.filter { $0.bundleID == res.bundleID }
            var actions = adapter.plannedActions(for: res)
            if !wins.isEmpty {
                let displayNames = Set(wins.compactMap { w in
                    mappings.first { $0.savedDisplayUUID == w.displayUUID }?.targetDisplayName
                })
                let on = displayNames.isEmpty ? "" : " on " + displayNames.sorted().joined(separator: " + ")
                actions.append("Arrange \(wins.count) window\(wins.count == 1 ? "" : "s")\(on)")
            }
            return RestorePlan.Item(id: res.id, bundleID: res.bundleID, appName: res.appName,
                                    adapterID: adapter.id, adapterName: adapter.displayName,
                                    isInstalled: installed, isRunning: running.contains(res.bundleID),
                                    actions: actions, capabilities: res.capabilities.intersection(adapter.capabilities.union(.geometry)),
                                    windowCount: wins.count, isEnabled: installed)
        }

        var warnings: [String] = []
        if !trusted && !source.windows.isEmpty {
            warnings.append("Accessibility permission is off — apps and resources will reopen, but windows won't be arranged.")
        }
        let missing = items.filter { !$0.isInstalled }.map(\.appName)
        if !missing.isEmpty { warnings.append("Not installed: \(missing.joined(separator: ", "))") }
        if source.windows.contains(where: \.isFullScreen) {
            warnings.append("Full-screen windows keep their own Space; KinetiDesk won't force Spaces.")
        }
        for m in mappings where m.isAdapted { warnings.append(m.note) }

        return RestorePlan(sourceID: source.id, sourceName: source.name, sourceKind: source.kind, items: items,
                           displayMappings: mappings, warnings: warnings, stickyNote: source.stickyNote,
                           accessibilityTrusted: trusted)
    }

    // MARK: - Restore

    public func restore(_ source: RestoreSource, plan: RestorePlan, privacy: PrivacyRules,
                        progress: (@MainActor (RestoreProgress) -> Void)? = nil) async -> RestorationReport {
        let started = Date()
        let enabled = Set(plan.items.filter(\.isEnabled).map(\.id))
        let resources = source.apps.filter { enabled.contains($0.id) }
        let options = RestoreOptions(privacy: privacy)
        let registry = self.registry
        var notes: [String] = []

        // Stage 1 — hide unrelated apps.
        if source.hideOtherApps {
            progress?(.stage("Hiding other apps"))
            let keep = Set(resources.map(\.bundleID)).union([KinetiDeskInfo.bundleIdentifier])
            for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && !keep.contains(app.bundleIdentifier ?? "") {
                app.hide()
            }
        }

        // Stage 2 — adapters (concurrent, bounded). Resources that are already open are dropped
        // first, so restoring the same profile twice never duplicates windows, terminals or tabs.
        progress?(.stage("Opening apps and resources"))
        var pending: [AppResource] = []
        for res in resources { pending.append(await unopenedResources(of: res, privacy: privacy)) }
        let appResults: [AppRestoreResult] = await withTaskGroup(of: AppRestoreResult.self) { group in
            for res in pending {
                group.addTask {
                    let adapter = registry.adapter(id: res.adapterID) ?? registry.adapter(forBundleID: res.bundleID)
                    let timedOut = AppRestoreResult(id: res.id, bundleID: res.bundleID, appName: res.appName,
                                                    adapterID: adapter.id, outcome: .failed,
                                                    message: "Timed out launching \(res.appName)")
                    return await withTimeout(20, fallback: timedOut) { await adapter.restore(res, options: options) }
                }
            }
            var out: [AppRestoreResult] = []
            for await r in group {
                out.append(r)
                progress?(.app(r.appName, r.outcome))
            }
            return out
        }
        let order = Dictionary(uniqueKeysWithValues: resources.enumerated().map { ($1.id, $0) })
        let sortedApps = appResults.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }

        // Stage 3+4 — geometry.
        let current = DisplayTopologyMonitor.currentDisplays()
        let mappings = DisplayTopology.mappings(saved: source.displays, current: current)
        let restorableBundles = Set(sortedApps.filter { $0.outcome.isSuccess }.map(\.bundleID))
        let windowsByApp = Dictionary(grouping: source.windows.filter { enabledBundle($0.bundleID, resources) },
                                      by: \.bundleID)
        var windowResults: [WindowRestoreResult] = []
        let trusted = AXWindowEngine.isTrusted()

        for (bundleID, wins) in windowsByApp.sorted(by: { $0.key < $1.key }) {
            let sorted = wins.sorted { $0.windowIndex < $1.windowIndex }
            guard restorableBundles.contains(bundleID) || runningPID(bundleID) != nil else {
                windowResults += sorted.map { Self.result($0, .restoredLaunchOnly, note: "App did not launch") }
                continue
            }
            guard trusted else {
                windowResults += sorted.map { Self.result($0, .permissionMissing) }
                continue
            }
            progress?(.windows(sorted.first?.appName ?? bundleID, 0, sorted.count))
            guard let pid = await waitForApp(bundleID) else {
                windowResults += sorted.map { Self.result($0, .restoredLaunchOnly, note: "App not running") }
                continue
            }
            await waitForWindows(pid: pid, expected: sorted.count)

            let placements = sorted.compactMap { w -> WindowPlacement? in
                guard let t = DisplayTopology.targetFrame(for: w, savedDisplays: source.displays,
                                                          current: current, mappings: mappings) else { return nil }
                return WindowPlacement(saved: w, target: t.frame, displayNote: t.mapping.flatMap { $0.isAdapted ? $0.note : nil })
            }
            var results = await ax.place(placements, pid: pid)

            // Second pass for windows that appeared late (editors restoring state, browsers).
            let missing = results.filter { $0.outcome == .windowNotFound }.map(\.id)
            if !missing.isEmpty {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                let retry = placements.filter { missing.contains($0.saved.id) }
                let second = await ax.place(retry, pid: pid)
                for r in second { if let i = results.firstIndex(where: { $0.id == r.id }) { results[i] = r } }
            }
            for i in results.indices where results[i].outcome == .windowNotFound && results[i].spaceNote == nil {
                results[i].spaceNote = "Not visible to Accessibility — it may be on another Space, minimized to a hidden app, or still loading."
            }
            windowResults += results
            progress?(.windows(sorted.first?.appName ?? bundleID, results.filter { $0.outcome.isSuccess }.count, sorted.count))
        }

        // Stage 5 — focus and notes.
        if let front = source.frontmostBundleID,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: front).first {
            app.activate()
        }
        for m in mappings where m.isAdapted { notes.append(m.note) }
        if source.windows.contains(where: \.isFullScreen) {
            notes.append("Full-screen windows were left in their own Spaces (no private Space APIs are used).")
        }
        if !trusted { notes.append("Grant Accessibility access in System Settings to restore window positions.") }

        return RestorationReport(sourceID: source.id, sourceName: source.name, sourceKind: source.kind,
                                 startedAt: started, finishedAt: Date(), accessibilityTrusted: trusted,
                                 appResults: sortedApps, windowResults: windowResults, displayMappings: mappings,
                                 notes: notes, stickyNote: source.stickyNote)
    }

    // MARK: - Helpers

    /// `resource` minus everything its app already has open right now (workspace folders, terminal
    /// directories, documents, browser tabs). Apps that aren't running are returned unchanged.
    func unopenedResources(of resource: AppResource, privacy: PrivacyRules) async -> AppResource {
        guard resource.hasRestorableContent,
              let app = Self.runningApps(privacy: privacy).first(where: { $0.bundleID == resource.bundleID })
        else { return resource }
        let displays = DisplayTopologyMonitor.currentDisplays()
        let liveWindows = await ax.captureWindows(apps: [app], displays: displays, privacy: privacy, frontmostPID: nil)
        let adapter = registry.adapter(id: resource.adapterID) ?? registry.adapter(forBundleID: resource.bundleID)
        let options = CaptureOptions(privacy: privacy)
        let empty = AppResource(bundleID: app.bundleID, appName: app.name, adapterID: adapter.id)
        let live = await withTimeout(2.5, fallback: empty) {
            await adapter.capture(app: app, windows: liveWindows, options: options)
        }
        return Self.subtracting(live: live, liveDocuments: liveWindows.compactMap(\.documentPath), from: resource)
    }

    /// Pure set difference used by `unopenedResources` (exposed for tests).
    nonisolated static func subtracting(live: AppResource, liveDocuments: [String], from saved: AppResource) -> AppResource {
        func norm(_ p: String) -> String {
            var s = KinetiPaths.expand(p)
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }
        let openPaths = Set((live.workspacePaths + live.documentPaths + liveDocuments).map(norm))
        let openURLs = Set(live.browserTabs.map(\.url))
        var out = saved
        out.workspacePaths.removeAll { openPaths.contains(norm($0)) }
        out.documentPaths.removeAll { openPaths.contains(norm($0)) }
        out.terminalDirectories = Self.multisetDifference(saved.terminalDirectories.map(norm),
                                                          live.terminalDirectories.map(norm))
        out.browserTabs.removeAll { openURLs.contains($0.url) }
        return out
    }

    /// Saved terminal directories minus live ones, counting duplicates: two saved tabs in ~/x
    /// with one already open reopens exactly one.
    nonisolated static func multisetDifference(_ saved: [String], _ live: [String]) -> [String] {
        var remaining = Dictionary(live.map { ($0, 1) }, uniquingKeysWith: +)
        return saved.filter { dir in
            if let n = remaining[dir], n > 0 { remaining[dir] = n - 1; return false }
            return true
        }
    }

    private func enabledBundle(_ bundleID: String, _ resources: [AppResource]) -> Bool {
        resources.contains { $0.bundleID == bundleID }
    }

    private func runningPID(_ bundleID: String) -> Int32? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
    }

    /// Wait up to ~8 s for the app process to exist.
    private func waitForApp(_ bundleID: String) async -> Int32? {
        for _ in 0..<40 {
            if let pid = runningPID(bundleID) { return pid }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return nil
    }

    /// Poll (off-main, bounded) until the app shows `expected` windows or ~6 s pass.
    private func waitForWindows(pid: Int32, expected: Int) async {
        var stable = 0, last = -2
        for _ in 0..<20 {
            let n = await ax.windowCount(pid: pid)
            if n >= expected { return }
            stable = (n == last) ? stable + 1 : 0
            last = n
            if n > 0 && stable >= 6 { return }   // count settled below expected — proceed
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    static func result(_ w: CapturedWindow, _ outcome: WindowRestoreOutcome, note: String? = nil) -> WindowRestoreResult {
        WindowRestoreResult(id: w.id, bundleID: w.bundleID, appName: w.appName, title: w.title,
                            outcome: outcome, spaceNote: note)
    }
}
