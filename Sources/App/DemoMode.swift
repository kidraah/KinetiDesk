// OPUS — `--demo`: a fictional, fully offline KinetiDesk for screenshots, recordings and UI review.
//
//   KinetiDesk --demo [--section resume|workspaces|timeline|projects|privacy] [--day -1]
//                     [--preview "<profile>"] [--restore "<profile>"] [--edit "<profile>"]
//                     [--hud] [--search "<query>"] [--undocked] [--window 1440x900]
//                     [--empty]                               no seeded data: every empty state
//                     [--menubar]                             open the menu-bar extra's menu
//                     [--scroll-to snapshots|permissions]     with --section privacy
//                     [--render <dir> [--render-delay 2.5]]   write each window to <dir>/<n>.png from inside
//                                                             the app (works when the screen is locked)
//
// Safety: demo mode relocates every file (KINETIDESK_HOME) into a fresh temporary sandbox before the
// database opens, never starts activity capture or the kdesk socket, and simulates restores — it can't
// read, write or move anything belonging to the real user. The sandbox is deleted on quit.
import AppKit
import Foundation
import KinetiAdapters
import KinetiEngine
import KinetiModels

enum DemoMode {
    static let isActive = CommandLine.arguments.contains("--demo")

    /// Value following `--name` on the command line.
    static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--" + name), i + 1 < args.count else { return nil }
        let v = args[i + 1]
        return v.hasPrefix("--") ? nil : v
    }

    static func flag(_ name: String) -> Bool { CommandLine.arguments.contains("--" + name) }

    // MARK: Sandbox

    nonisolated(unsafe) private(set) static var sandbox: URL?

    /// Must run before anything touches `KinetiPaths`.
    static func prepareSandbox() {
        let tmp = FileManager.default.temporaryDirectory
        // Sweep sandboxes left by demo instances that were killed (SIGTERM skips applicationShouldTerminate).
        for name in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? []
        where name.hasPrefix("kinetidesk-demo-") {
            if let pid = Int32(name.dropFirst("kinetidesk-demo-".count)), kill(pid, 0) == 0 { continue }
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
        let dir = tmp.appendingPathComponent("kinetidesk-demo-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("KINETIDESK_HOME", dir.path, 1)
        sandbox = dir
        // Refuse to continue if the override didn't take: demo data must never reach the real database.
        precondition(KinetiPaths.database.path.hasPrefix(dir.path), "demo sandbox not applied")
    }

    static func cleanUp() {
        if let sandbox { try? FileManager.default.removeItem(at: sandbox) }
    }

    // MARK: Displays

    static let studioUUID = "DEMO-STUDIO-0001"
    static let builtinUUID = "DEMO-BUILTIN-0002"

    static let studio = DisplayFingerprint(
        uuid: studioUUID, name: "Studio Display", pixelWidth: 5120, pixelHeight: 2880, backingScaleFactor: 2,
        frame: FrameRect(x: 0, y: 0, width: 2560, height: 1440),
        visibleFrame: FrameRect(x: 0, y: 25, width: 2560, height: 1415), isBuiltin: false, isMain: true)

    static let builtin = DisplayFingerprint(
        uuid: builtinUUID, name: "Built-in Retina Display", pixelWidth: 3024, pixelHeight: 1964, backingScaleFactor: 2,
        frame: FrameRect(x: -1512, y: 458, width: 1512, height: 982),
        visibleFrame: FrameRect(x: -1512, y: 491, width: 1512, height: 949), isBuiltin: true, isMain: false)

    static let savedDisplays = [studio, builtin]

    /// What the demo pretends is connected right now (`--undocked`: laptop only).
    static var currentDisplays: [DisplayFingerprint] {
        if flag("undocked") {
            var b = builtin
            b.frame.x = 0; b.frame.y = 0; b.visibleFrame = FrameRect(x: 0, y: 33, width: 1512, height: 949)
            b.isMain = true
            return [b]
        }
        return savedDisplays
    }

    // MARK: Cast

    struct App {
        let id: String, name: String, adapter: String
    }

    static let editor = App(id: "com.google.antigravity-ide", name: "Antigravity IDE", adapter: "vscode-cursor")
    static let pycharm = App(id: "com.jetbrains.pycharm", name: "PyCharm", adapter: "generic-ax")
    static let terminal = App(id: "com.apple.Terminal", name: "Terminal", adapter: "terminal")
    static let safari = App(id: "com.apple.Safari", name: "Safari", adapter: "browser")
    static let chrome = App(id: "com.google.Chrome", name: "Google Chrome", adapter: "browser")
    static let notion = App(id: "notion.id", name: "Notion", adapter: "generic-ax")
    static let finder = App(id: "com.apple.finder", name: "Finder", adapter: "finder")
    static let notes = App(id: "com.apple.Notes", name: "Notes", adapter: "generic-ax")
    static let calendar = App(id: "com.apple.iCal", name: "Calendar", adapter: "generic-ax")
    static let mail = App(id: "com.apple.mail", name: "Mail", adapter: "generic-ax")
    static let docker = App(id: "com.docker.docker", name: "Docker Desktop", adapter: "generic-ax")
    static let preview = App(id: "com.apple.Preview", name: "Preview", adapter: "generic-ax")

    struct Project {
        let name: String, root: String, color: String, keywords: [String]
    }

    static let orbit = Project(name: "orbit-api", root: "~/Code/orbit-api", color: "#5E8BFF", keywords: ["orbit", "api"])
    static let lumen = Project(name: "lumen-web", root: "~/Code/lumen-web", color: "#F2A65A", keywords: ["lumen"])
    static let field = Project(name: "field-notes", root: "~/Research/field-notes", color: "#7CCB8F", keywords: ["field"])
    static let pixel = Project(name: "pixel-forge", root: "~/Design/pixel-forge", color: "#C08CFF", keywords: ["pixel"])
    static let allProjects = [orbit, lumen, field, pixel]

    // MARK: Builders

    static func window(_ app: App, _ title: String, on display: DisplayFingerprint, _ x: Double, _ y: Double,
                       _ w: Double, _ h: Double, index: Int = 0, focused: Bool = false, doc: String? = nil) -> CapturedWindow {
        let n = NormalizedRect(x: x, y: y, width: w, height: h)
        return CapturedWindow(bundleID: app.id, appName: app.name, title: title,
                              absoluteFrame: n.denormalized(in: display.visibleFrame), normalizedFrame: n,
                              displayUUID: display.uuid, documentPath: doc, windowIndex: index, isFocused: focused)
    }

    static func resource(_ app: App, workspaces: [String] = [], dirs: [String] = [], tabs: [(String, String)] = [],
                         docs: [String] = [], hidden: Bool = false) -> AppResource {
        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !workspaces.isEmpty { caps.insert(.workspacePath) }
        if !dirs.isEmpty { caps.insert(.cwd) }
        if !tabs.isEmpty { caps.insert(.tabs) }
        if !docs.isEmpty { caps.insert(.documents) }
        return AppResource(bundleID: app.id, appName: app.name, adapterID: app.adapter, workspacePaths: workspaces,
                           terminalDirectories: dirs,
                           browserTabs: tabs.enumerated().map { BrowserTab(url: $1.0, title: $1.1, isActive: $0 == 0) },
                           documentPaths: docs, capabilities: caps, hideAfterLaunch: hidden)
    }

    struct Desk {
        var apps: [AppResource]
        var windows: [CapturedWindow]
        var front: String
    }

    static let orbitDesk = Desk(apps: [
        resource(editor, workspaces: ["~/Code/orbit-api"]),
        resource(terminal, dirs: ["~/Code/orbit-api", "~/Code/orbit-api/deploy"]),
        resource(safari, tabs: [("https://github.com/orbit-labs/orbit-api/pull/482", "Rate limiter: token bucket per tenant #482"),
                                ("https://docs.orbit.dev/api/limits", "Limits · Orbit API docs"),
                                ("http://localhost:8080/healthz", "healthz")]),
        resource(docker, hidden: true),
    ], windows: [
        window(editor, "ratelimit.go — orbit-api", on: studio, 0, 0, 0.62, 1, focused: true, doc: "~/Code/orbit-api/internal/ratelimit.go"),
        window(terminal, "orbit-api — go test ./... — 120×40", on: studio, 0.62, 0, 0.38, 0.55),
        window(terminal, "deploy — kubectl — 120×24", on: studio, 0.62, 0.55, 0.38, 0.45, index: 1),
        window(safari, "Rate limiter: token bucket per tenant #482", on: builtin, 0, 0, 1, 1),
    ], front: editor.id)

    static let lumenDesk = Desk(apps: [
        resource(editor, workspaces: ["~/Code/lumen-web"]),
        resource(chrome, tabs: [("http://localhost:5173/", "Lumen — dev"),
                                ("https://github.com/orbit-labs/lumen-web/issues/91", "Dark mode flicker on load #91"),
                                ("https://developer.mozilla.org/en-US/docs/Web/CSS/color-scheme", "color-scheme — MDN")]),
        resource(terminal, dirs: ["~/Code/lumen-web"]),
        resource(finder, workspaces: ["~/Code/lumen-web/public"]),
    ], windows: [
        window(editor, "ThemeProvider.tsx — lumen-web", on: studio, 0, 0, 0.5, 1, focused: true, doc: "~/Code/lumen-web/src/ThemeProvider.tsx"),
        window(chrome, "Lumen — dev", on: studio, 0.5, 0, 0.5, 0.68),
        window(terminal, "lumen-web — pnpm dev — 100×20", on: studio, 0.5, 0.68, 0.5, 0.32),
        window(finder, "public", on: builtin, 0.08, 0.1, 0.6, 0.62),
    ], front: editor.id)

    static let fieldDesk = Desk(apps: [
        resource(pycharm, docs: ["~/Research/field-notes/analysis/survey_2026.py"]),
        resource(terminal, dirs: ["~/Research/field-notes"]),
        resource(notion),
        resource(preview, docs: ["~/Research/field-notes/figures/fig3-regression.pdf"]),
    ], windows: [
        window(pycharm, "field-notes – survey_2026.py", on: studio, 0, 0, 0.66, 1, focused: true, doc: "~/Research/field-notes/analysis/survey_2026.py"),
        window(notion, "Field notes · Week 46", on: studio, 0.66, 0, 0.34, 0.6),
        window(terminal, "field-notes — python — 90×24", on: studio, 0.66, 0.6, 0.34, 0.4),
        window(preview, "fig3-regression.pdf", on: builtin, 0.1, 0.05, 0.8, 0.9, doc: "~/Research/field-notes/figures/fig3-regression.pdf"),
    ], front: pycharm.id)

    static let triageDesk = Desk(apps: [
        resource(mail), resource(calendar), resource(notes),
        resource(safari, tabs: [("https://github.com/notifications", "Notifications"),
                                ("https://linear.app/orbit/inbox", "Inbox · Linear")]),
    ], windows: [
        window(mail, "Inbox — 12 unread", on: studio, 0, 0, 0.42, 1, focused: true),
        window(calendar, "Calendar", on: studio, 0.42, 0, 0.58, 0.55),
        window(safari, "Notifications", on: studio, 0.42, 0.55, 0.58, 0.45),
        window(notes, "Today", on: builtin, 0.55, 0.05, 0.42, 0.7),
    ], front: mail.id)

    static let pixelDesk = Desk(apps: [
        resource(notion),
        resource(safari, tabs: [("https://www.figma.com/file/pixel-forge", "Pixel Forge — Icons v3")]),
        resource(finder, workspaces: ["~/Design/pixel-forge/exports"]),
    ], windows: [
        window(safari, "Pixel Forge — Icons v3", on: studio, 0, 0, 0.7, 1, focused: true),
        window(notion, "Icon review checklist", on: studio, 0.7, 0, 0.3, 1),
        window(finder, "exports", on: builtin, 0.05, 0.08, 0.7, 0.7),
    ], front: safari.id)

    static func evidence(_ p: Project, editor: Bool = true) -> [InferenceEvidence] {
        var e = [InferenceEvidence(signal: .terminalDirectory, detail: p.root, contribution: 0.35, appName: "Terminal"),
                 InferenceEvidence(signal: .windowTitle, detail: "“\(p.name)” in window title", contribution: 0.2)]
        if editor {
            e.insert(InferenceEvidence(signal: .editorWorkspace, detail: p.root, contribution: 0.45, appName: "Antigravity IDE"), at: 0)
        }
        return e
    }

    // MARK: Seeding

    static func seed(_ store: any ContextStore) {
        if flag("empty") { try? store.setString("1", forKey: SettingsKey.firstLaunchDone); return }
        let now = Date()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let yesterday = cal.date(byAdding: .day, value: -1, to: today) ?? today

        for p in allProjects {
            try? store.upsertProject(DetectedProject(name: p.name, rootPath: p.root, keywords: p.keywords, colorHex: p.color,
                                                     firstSeen: now.addingTimeInterval(-86400 * 12), lastSeen: now))
        }

        // Activity: yesterday 09:00–18:30, today the ~9 hours up to now.
        seedDay(store, start: yesterday.addingTimeInterval(9 * 3600), end: yesterday.addingTimeInterval(18.5 * 3600), variant: 1)
        let todayStart = max(today.addingTimeInterval(7 * 3600), now.addingTimeInterval(-9 * 3600))
        if now.timeIntervalSince(todayStart) > 1800 {
            seedDay(store, start: todayStart, end: now.addingTimeInterval(-60), variant: 0)
        }

        // Profiles.
        let profiles: [(String, String, String, Project?, Desk, String, Double?)] = [
            ("Orbit API — Deep Work", "server.rack", orbit.color, orbit, orbitDesk,
             "Finish the per-tenant rate limiter, then ask Priya for review.", -26 * 3600),
            ("Lumen Web Sprint", "paintbrush.pointed", lumen.color, lumen, lumenDesk,
             "Dark-mode flicker: check color-scheme meta before hydration.", -3 * 86400),
            ("Field Notes Analysis", "chart.xyaxis.line", field.color, field, fieldDesk, "", nil),
            ("Morning Triage", "tray.full", "#E26D7D", nil, triageDesk, "Inbox zero before standup.", -5 * 3600),
            ("Pixel Forge Review", "square.on.circle", pixel.color, pixel, pixelDesk, "", -6 * 86400),
        ]
        for (i, p) in profiles.enumerated() {
            let prof = WorkspaceProfile(name: p.0, symbol: p.1, colorHex: p.2, notes: p.5, projectName: p.3?.name,
                                        createdAt: now.addingTimeInterval(-86400 * Double(14 - i)),
                                        updatedAt: now.addingTimeInterval(-3600 * Double(2 + i * 7)),
                                        lastRestoredAt: p.6.map { now.addingTimeInterval($0) },
                                        apps: p.4.apps, windows: p.4.windows, displays: savedDisplays,
                                        hideOtherApps: i == 0)
            try? store.saveProfile(prof)
        }

        // Snapshots (newest last so recentSnapshots orders them).
        let snaps: [(TimeInterval, SnapshotTrigger, Project?, Desk, String?)] = [
            (yesterday.addingTimeInterval(9.2 * 3600).timeIntervalSince(now), .automatic, nil, triageDesk, nil),
            (yesterday.addingTimeInterval(11.8 * 3600).timeIntervalSince(now), .automatic, orbit, orbitDesk, nil),
            (yesterday.addingTimeInterval(13.1 * 3600).timeIntervalSince(now), .hud, lumen, lumenDesk,
             "Flicker only in Safari — try preloading the theme class."),
            (yesterday.addingTimeInterval(16.4 * 3600).timeIntervalSince(now), .manual, field, fieldDesk, nil),
            (yesterday.addingTimeInterval(18.4 * 3600).timeIntervalSince(now), .sleep, orbit, orbitDesk,
             "Tests green locally; CI flaky on the Redis job."),
            (-6.5 * 3600, .automatic, nil, triageDesk, nil),
            (-4.2 * 3600, .automatic, lumen, lumenDesk, nil),
            (-2.4 * 3600, .cli, field, fieldDesk, "Rerun the regression with the cleaned 2026 cohort."),
            (-0.6 * 3600, .hud, orbit, orbitDesk,
             "Left off in ratelimit.go: burst refill is off by one — write the failing test first."),
        ]
        for (offset, trigger, project, desk, note) in snaps {
            let at = now.addingTimeInterval(offset)
            let conf: Double? = project == nil ? nil : (project?.name == "orbit-api" ? 0.92 : 0.81)
            let label = [project?.name, at.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · ")
            try? store.saveSnapshot(ContextSnapshot(
                capturedAt: at, trigger: trigger, label: label, projectName: project?.name, projectConfidence: conf,
                evidence: project.map { evidence($0, editor: $0.name != "field-notes") } ?? [], stickyNote: note,
                frontmostBundleID: desk.front, apps: desk.apps, windows: desk.windows, displays: savedDisplays))
        }

        try? store.setString("1", forKey: SettingsKey.firstLaunchDone)
        var rules = PrivacyRules.default
        rules.browserTabHarvesting = true
        store.setValue(rules, forKey: SettingsKey.privacyRules)
    }

    /// One fictional workday: focus events per app plus clustered project sessions.
    private static func seedDay(_ store: any ContextStore, start: Date, end: Date, variant: Int) {
        typealias Step = (App, String, String?, String?, Double)   // app, title, cwd/doc, url, minutes
        let blocks: [(Project?, [Step])] = [
            (nil, [(mail, "Inbox — 12 unread", nil, nil, 9), (calendar, "Calendar", nil, nil, 4),
                   (safari, "Notifications", nil, "https://github.com/notifications", 7)]),
            (orbit, [(editor, "ratelimit.go — orbit-api", "~/Code/orbit-api", nil, 22),
                     (terminal, "orbit-api — go test ./...", "~/Code/orbit-api", nil, 6),
                     (editor, "ratelimit_test.go — orbit-api", "~/Code/orbit-api", nil, 31),
                     (safari, "Rate limiter: token bucket per tenant #482", nil, "https://github.com/orbit-labs/orbit-api/pull/482", 8),
                     (terminal, "deploy — kubectl", "~/Code/orbit-api/deploy", nil, 11),
                     (editor, "bucket.go — orbit-api", "~/Code/orbit-api", nil, 26)]),
            (nil, [(notes, "Today", nil, nil, 3)]),
            (lumen, [(editor, "ThemeProvider.tsx — lumen-web", "~/Code/lumen-web", nil, 24),
                     (chrome, "Lumen — dev", nil, "http://localhost:5173/", 9),
                     (terminal, "lumen-web — pnpm dev", "~/Code/lumen-web", nil, 4),
                     (editor, "useColorScheme.ts — lumen-web", "~/Code/lumen-web", nil, 18),
                     (chrome, "color-scheme — MDN", nil, "https://developer.mozilla.org/", 6)]),
            (field, [(pycharm, "field-notes – survey_2026.py", "~/Research/field-notes/analysis/survey_2026.py", nil, 34),
                     (terminal, "field-notes — python", "~/Research/field-notes", nil, 7),
                     (notion, "Field notes · Week 46", nil, nil, 12),
                     (preview, "fig3-regression.pdf", "~/Research/field-notes/figures/fig3-regression.pdf", nil, 5),
                     (pycharm, "field-notes – cleaning.py", "~/Research/field-notes/analysis/cleaning.py", nil, 21)]),
            (pixel, [(safari, "Pixel Forge — Icons v3", nil, "https://www.figma.com/file/pixel-forge", 16),
                     (notion, "Icon review checklist", nil, nil, 9)]),
            (orbit, [(editor, "bucket.go — orbit-api", "~/Code/orbit-api", nil, 28),
                     (terminal, "orbit-api — go test -run Burst", "~/Code/orbit-api", nil, 9),
                     (editor, "ratelimit.go — orbit-api", "~/Code/orbit-api", nil, 19)]),
        ]
        let order = variant == 0 ? blocks : Array(blocks.reversed().dropLast()) + [blocks[0]]
        let totalMinutes = order.flatMap(\.1).reduce(0) { $0 + $1.4 } + Double(order.count) * 6 + 45
        let scale = min(1.6, max(0.25, end.timeIntervalSince(start) / 60 / totalMinutes))

        var t = start
        var sessions: [ActivitySession] = []
        for (bi, (project, steps)) in order.enumerated() {
            let sStart = t
            var ids: [UUID] = []
            for (app, title, path, url, minutes) in steps {
                let e = t.addingTimeInterval(minutes * 60 * scale)
                guard e <= end else { break }
                let isDir = app.id == terminal.id
                let ev = ActivityEvent(kind: .focus, start: t, end: e, bundleID: app.id, appName: app.name, windowTitle: title,
                                       documentPath: isDir ? nil : path, workingDirectory: isDir ? path : nil, url: url,
                                       projectName: project?.name)
                try? store.upsertEvent(ev)
                ids.append(ev.id)
                t = e
            }
            if !ids.isEmpty {
                let names = Array(Set(steps.map(\.0.name))).sorted()
                sessions.append(ActivitySession(start: sStart, end: t, projectName: project?.name,
                                                confidence: project == nil ? 0 : (project?.name == "pixel-forge" ? 0.55 : 0.86),
                                                evidence: project.map { evidence($0, editor: $0.name != "field-notes" && $0.name != "pixel-forge") } ?? [],
                                                dominantBundleIDs: Array(Set(steps.map(\.0.id))), dominantAppNames: names,
                                                eventIDs: ids))
            }
            // Breaks: a lunch-length idle after the third block, short idles elsewhere.
            let gap = (bi == 2 ? 45.0 : 6.0) * 60 * scale
            let gEnd = min(end, t.addingTimeInterval(gap))
            if gEnd > t {
                try? store.upsertEvent(ActivityEvent(kind: .idle, start: t, end: gEnd, bundleID: "", appName: "Away"))
                t = gEnd
            }
            if t >= end { break }
        }
        try? store.replaceSessions(from: start, to: end, with: sessions)
    }

    // MARK: Desk / plan / restore simulation

    /// What "Capture Now" sees in demo mode.
    static func desktopCapture() -> DesktopCapture {
        DesktopCapture(apps: orbitDesk.apps, windows: orbitDesk.windows, displays: currentDisplays,
                       frontmostBundleID: orbitDesk.front, capturedAt: Date())
    }

    static func plan(for source: RestoreSource, registry: any AppAdapterProviding) -> RestorePlan {
        let current = currentDisplays
        let mappings = DisplayTopology.mappings(saved: source.displays, current: current)
        let items = source.apps.enumerated().map { i, res -> RestorePlan.Item in
            let adapter = registry.adapter(id: res.adapterID) ?? registry.adapter(forBundleID: res.bundleID)
            let wins = source.windows.filter { $0.bundleID == res.bundleID }
            var actions = adapter.plannedActions(for: res)
            if !wins.isEmpty {
                let names = Set(wins.compactMap { w in mappings.first { $0.savedDisplayUUID == w.displayUUID }?.targetDisplayName })
                let on = names.isEmpty ? "" : " on " + names.sorted().joined(separator: " + ")
                actions.append("Arrange \(wins.count) window\(wins.count == 1 ? "" : "s")\(on)")
            }
            return RestorePlan.Item(id: res.id, bundleID: res.bundleID, appName: res.appName, adapterID: adapter.id,
                                    adapterName: adapter.displayName, isInstalled: true, isRunning: i % 2 == 1,
                                    actions: actions, capabilities: res.capabilities.intersection(adapter.capabilities.union(.geometry)),
                                    windowCount: wins.count, isEnabled: true)
        }
        var warnings = mappings.filter(\.isAdapted).map(\.note)
        if source.hideOtherApps { warnings.append("Other apps will be hidden (this profile has “Hide other apps” on).") }
        return RestorePlan(sourceID: source.id, sourceName: source.name, sourceKind: source.kind, items: items,
                           displayMappings: mappings, warnings: warnings, stickyNote: source.stickyNote,
                           accessibilityTrusted: true)
    }

    /// Paced, realistic restore that touches nothing.
    @MainActor static func simulateRestore(_ source: RestoreSource, plan: RestorePlan,
                                progress: @MainActor (RestoreProgress) -> Void) async -> RestorationReport {
        let started = Date()
        let pace = Double(argument("pace") ?? "") ?? 1
        func pause(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * pace * 1_000_000_000)) }
        let enabled = plan.items.filter(\.isEnabled)
        let mappings = plan.displayMappings

        if source.hideOtherApps { progress(.stage("Hiding other apps")); await pause(0.35) }
        progress(.stage("Opening apps and resources"))
        var appResults: [AppRestoreResult] = []
        for item in enabled {
            await pause(0.45)
            let res = source.apps.first { $0.id == item.id }
            let opened = (res?.workspacePaths ?? []) + (res?.terminalDirectories ?? []) + (res?.documentPaths ?? [])
                + (res?.browserTabs.map(\.title) ?? [])
            let outcome: AppRestoreOutcome = opened.isEmpty ? (item.isRunning ? .alreadyRunning : .launched) : .resourcesOpened
            appResults.append(AppRestoreResult(id: item.id, bundleID: item.bundleID, appName: item.appName,
                                               adapterID: item.adapterID, outcome: outcome,
                                               restoredItems: opened.map { $0.hasPrefix("/") || $0.hasPrefix("~") ? $0 : "“\($0)”" }))
            progress(.app(item.appName, outcome))
        }

        var windowResults: [WindowRestoreResult] = []
        let current = currentDisplays
        for item in enabled where item.windowCount > 0 {
            let wins = source.windows.filter { $0.bundleID == item.bundleID }
            progress(.windows(item.appName, 0, wins.count))
            await pause(0.3)
            for w in wins {
                let t = DisplayTopology.targetFrame(for: w, savedDisplays: source.displays, current: current, mappings: mappings)
                let note = t?.mapping.flatMap { $0.isAdapted ? $0.note : nil }
                windowResults.append(WindowRestoreResult(id: w.id, bundleID: w.bundleID, appName: w.appName, title: w.title,
                                                         outcome: note == nil ? .restoredExact : .restoredAdapted,
                                                         targetFrame: t?.frame, appliedFrame: t?.frame, displayNote: note))
            }
            progress(.windows(item.appName, wins.count, wins.count))
        }
        await pause(0.3)
        return RestorationReport(sourceID: source.id, sourceName: source.name, sourceKind: source.kind,
                                 startedAt: started, finishedAt: Date(), accessibilityTrusted: true,
                                 appResults: appResults, windowResults: windowResults, displayMappings: mappings,
                                 notes: mappings.filter(\.isAdapted).map(\.note), stickyNote: source.stickyNote)
    }

    // MARK: Menu bar

    @MainActor static func openStatusMenu() {
        func button(in view: NSView?) -> NSStatusBarButton? {
            guard let view else { return nil }
            if let b = view as? NSStatusBarButton { return b }
            for v in view.subviews { if let b = button(in: v) { return b } }
            return nil
        }
        for w in NSApp.windows where String(describing: type(of: w)).contains("StatusBar") {
            if let b = button(in: w.contentView), b.window?.frame.maxY ?? 0 > 0 {
                b.performClick(nil)
                return
            }
        }
    }

    // MARK: Offscreen capture

    /// Draws every visible window (frame view included) into PNGs: main.png, then panel.png / sheet.png.
    /// Used when window-server captures aren't possible (for example, while the screen is locked).
    @MainActor static func renderWindows(to dir: String) {
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var log: [String] = []
        for (i, w) in NSApp.windows.enumerated() {
            log.append("\(i) \(type(of: w)) \(w.identifier?.rawValue ?? "-") visible=\(w.isVisible) frame=\(w.frame)")
            guard w.isVisible, let frameView = w.contentView?.superview ?? w.contentView, w.frame.width > 200 else { continue }
            let name: String
            if w is NSPanel && w.sheetParent == nil { name = "panel" }
            else if w.sheetParent != nil { name = "sheet" }
            else if w.identifier?.rawValue == "main" || w.title == "KinetiDesk" { name = "main" }
            else { name = "window\(i)" }
            w.displayIfNeeded()
            guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { continue }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: url.appendingPathComponent("\(name).png"))
            }
        }
        try? log.joined(separator: "\n").write(to: url.appendingPathComponent("windows.txt"), atomically: true, encoding: .utf8)
    }
}
