// AdapterTests — pure / fixture-based tests. Nothing here needs a specific app, Accessibility or
// Automation permission, and nothing touches the real ~/Library/Application Support/KinetiDesk
// (shell-hook tests inject temp directories).
import Darwin
import Foundation
import KinetiModels
import Testing

@testable import KinetiAdapters

// MARK: - Fixtures

private func makeTempDir(_ label: String = "adapters") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("kd-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // Resolve /var → /private/var so comparisons with libproc paths line up.
    return url.resolvingSymlinksInPath()
}

private func mkdir(_ url: URL, _ components: String...) throws -> URL {
    var u = url
    for c in components { u = u.appendingPathComponent(c, isDirectory: true) }
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

private func touch(_ url: URL, _ contents: String = "") throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: url, atomically: true, encoding: .utf8)
}

private func window(_ bundleID: String = "com.test.app", title: String = "", doc: String? = nil,
                    index: Int = 0) -> CapturedWindow {
    CapturedWindow(bundleID: bundleID, appName: "Test", title: title,
                   absoluteFrame: FrameRect(x: 0, y: 0, width: 800, height: 600),
                   normalizedFrame: NormalizedRect(x: 0, y: 0, width: 0.5, height: 0.5),
                   displayUUID: "D", documentPath: doc, windowIndex: index)
}

private func runningApp(_ bundleID: String, name: String = "Test", pid: Int32 = 1) -> RunningAppInfo {
    RunningAppInfo(pid: pid, bundleID: bundleID, name: name)
}

// MARK: - Registry

@Suite("Registry")
struct RegistryTests {
    @Test func standardRegistryRoutesKnownBundleIDs() {
        let registry = AppAdapterRegistry.standard()
        let expected: [String: String] = [
            "com.microsoft.VSCode": "vscode-cursor",
            "com.microsoft.VSCodeInsiders": "vscode-cursor",
            "com.todesktop.230313mzl4w4u92": "vscode-cursor",
            "dev.zed.Zed": "vscode-cursor",
            "com.exafunction.windsurf": "vscode-cursor",
            "com.apple.Terminal": "terminal",
            "com.googlecode.iterm2": "terminal",
            "com.mitchellh.ghostty": "terminal",
            "dev.warp.Warp-Stable": "terminal",
            "net.kovidgoyal.kitty": "terminal",
            "com.apple.Safari": "browser",
            "com.google.Chrome": "browser",
            "company.thebrowser.Browser": "browser",
            "com.brave.Browser": "browser",
            "com.microsoft.edgemac": "browser",
            "com.apple.finder": "finder",
            "com.apple.dt.Xcode": "xcode",
        ]
        for (bundle, adapterID) in expected {
            #expect(registry.adapter(forBundleID: bundle).id == adapterID, "\(bundle)")
        }
    }

    @Test func unknownBundleFallsBackToGeneric() {
        let registry = AppAdapterRegistry.standard()
        #expect(registry.adapter(forBundleID: "com.example.unknown").id == "generic-ax")
    }

    @Test func lookupByID() {
        let registry = AppAdapterRegistry.standard()
        for id in ["vscode-cursor", "terminal", "browser", "finder", "xcode", "generic-ax"] {
            #expect(registry.adapter(id: id)?.id == id)
        }
        #expect(registry.adapter(id: "nope") == nil)
        #expect(Set(registry.adapters.map(\.id)).count == registry.adapters.count)
    }

    @Test func customRegistryUsesGivenFallback() {
        let registry = AppAdapterRegistry(adapters: [FinderAdapter()], fallback: XcodeAdapter())
        #expect(registry.adapter(forBundleID: "com.apple.finder").id == "finder")
        #expect(registry.adapter(forBundleID: "x.y.z").id == "xcode")
        #expect(registry.adapter(id: "xcode") != nil)
    }

    @Test func capabilities() {
        #expect(GenericAXAdapter().capabilities == [.launch, .geometry, .documents])
        #expect(VSCodeCursorAdapter().capabilities == [.launch, .geometry, .workspacePath, .documents])
        #expect(TerminalAdapter().capabilities == [.launch, .geometry, .cwd])
        #expect(BrowserAdapter().capabilities == [.launch, .geometry, .tabs])
        #expect(FinderAdapter().capabilities == [.geometry, .documents, .workspacePath])
        #expect(XcodeAdapter().capabilities == [.launch, .geometry, .workspacePath, .documents])
        #expect(GenericAXAdapter().supportedBundleIDs.isEmpty)
    }

    @Test func supportedBundleSetsDoNotOverlap() {
        let adapters = AppAdapterRegistry.standard().adapters
        var seen = Set<String>()
        for a in adapters { for b in a.supportedBundleIDs { #expect(seen.insert(b).inserted, "\(b) claimed twice") } }
    }
}

// MARK: - Planned actions

@Suite("PlannedActions")
struct PlannedActionsTests {
    @Test func editorActionsNameWorkspaces() {
        let ws = AdapterSupport.homePath + "/Projects/GODSEYE"
        let r = AppResource(bundleID: "com.todesktop.230313mzl4w4u92", appName: "Cursor", adapterID: "vscode-cursor",
                            workspacePaths: [ws])
        #expect(VSCodeCursorAdapter().plannedActions(for: r) == ["Open ~/Projects/GODSEYE in Cursor"])
    }

    @Test func launchOnlyWhenNothingToOpen() {
        let r = AppResource(bundleID: "com.apple.Safari", appName: "Safari", adapterID: "browser")
        #expect(BrowserAdapter().plannedActions(for: r) == ["Launch Safari"])
        #expect(GenericAXAdapter().plannedActions(for: r) == ["Launch Safari"])
        #expect(TerminalAdapter().plannedActions(for: r) == ["Launch Safari"])
    }

    @Test func terminalAndBrowserActions() {
        let dir = AdapterSupport.homePath + "/Projects/GODSEYE"
        let t = AppResource(bundleID: "com.apple.Terminal", appName: "Terminal", adapterID: "terminal",
                            terminalDirectories: [dir])
        #expect(TerminalAdapter().plannedActions(for: t) == ["Open Terminal in ~/Projects/GODSEYE"])

        let b = AppResource(bundleID: "com.google.Chrome", appName: "Chrome", adapterID: "browser", browserTabs: [
            BrowserTab(url: "https://example.com/a", title: "A", windowIndex: 0),
            BrowserTab(url: "https://swift.org/b", title: "B", windowIndex: 1),
        ])
        let actions = BrowserAdapter().plannedActions(for: b)
        #expect(actions.count == 1)
        #expect(actions[0].contains("2 tabs"))
        #expect(actions[0].contains("2 windows"))
        #expect(actions[0].contains("Chrome"))
    }

    @Test func finderAndXcodeActions() {
        let dir = AdapterSupport.homePath + "/Projects/App/App.xcodeproj"
        let x = AppResource(bundleID: "com.apple.dt.Xcode", appName: "Xcode", adapterID: "xcode", workspacePaths: [dir])
        #expect(XcodeAdapter().plannedActions(for: x) == ["Open ~/Projects/App/App.xcodeproj in Xcode"])
        let f = AppResource(bundleID: "com.apple.finder", appName: "Finder", adapterID: "finder",
                            workspacePaths: [AdapterSupport.homePath + "/Projects"])
        #expect(FinderAdapter().plannedActions(for: f) == ["Open ~/Projects in Finder"])
    }
}

// MARK: - Editors

@Suite("EditorAdapter")
struct EditorAdapterTests {
    private func writeStorage(_ root: URL, dirName: String, json: String) throws -> URL {
        let file = root.appendingPathComponent("\(dirName)/User/globalStorage/storage.json")
        try touch(file, json)
        return file
    }

    @Test func parsesStorageFixture() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let json = """
        {
          "telemetry.machineId": "abc",
          "windowsState": {
            "lastActiveWindow": { "folder": "file:///Users/test/Projects/GOD%20SEYE", "backupPath": "/x" },
            "openedWindows": [
              { "folder": "file:///Users/test/Projects/other" },
              { "folder": "file:///Users/test/Projects/GOD%20SEYE" },
              { "folder": "vscode-remote://ssh-remote%2Bbox/home/me/app" },
              { "workspaceIdentifier": { "id": "1", "configURIPath": "file:///Users/test/ws/team.code-workspace" } }
            ]
          },
          "backupWorkspaces": { "folders": [ { "folderUri": "file:///Users/test/Projects/backup" } ] }
        }
        """
        let file = try writeStorage(tmp, dirName: "Cursor", json: json)
        let folders = VSCodeCursorAdapter.parseStorage(at: file)
        #expect(folders == [
            "/Users/test/Projects/GOD SEYE",
            "/Users/test/Projects/other",
            "/Users/test/ws/team.code-workspace",
            "/Users/test/Projects/backup",
        ])
    }

    @Test func storageParsingNeverThrows() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(VSCodeCursorAdapter.parseStorage(at: tmp.appendingPathComponent("missing.json")).isEmpty)
        let bad = tmp.appendingPathComponent("bad.json")
        try touch(bad, "{ not json")
        #expect(VSCodeCursorAdapter.parseStorage(at: bad).isEmpty)
        let empty = tmp.appendingPathComponent("empty.json")
        try touch(empty, "{\"windowsState\": 5}")
        #expect(VSCodeCursorAdapter.parseStorage(at: empty).isEmpty)
    }

    @Test func storageDirectoryNames() {
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "com.microsoft.VSCode") == "Code")
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "com.microsoft.VSCodeInsiders") == "Code - Insiders")
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "com.todesktop.230313mzl4w4u92") == "Cursor")
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "com.google.antigravity-ide") == "Antigravity IDE")
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "com.exafunction.windsurf") == "Windsurf")
        #expect(VSCodeCursorAdapter.storageDirectoryName(forBundleID: "dev.zed.Zed") == nil)
    }

    @Test func titleParsing() {
        let n = VSCodeCursorAdapter.workspaceNameCandidates(fromTitle:)
        #expect(n("file.ts — GODSEYE") == ["GODSEYE", "file.ts"])
        #expect(n("GODSEYE — Cursor") == ["GODSEYE"])
        #expect(n("● a.ts — proj — Visual Studio Code") == ["proj", "a.ts"])
        #expect(n("a.ts - proj - Visual Studio Code - Insiders") == ["proj", "a.ts"])
        #expect(n("team (Workspace) — Windsurf") == ["team"])
        #expect(n("Welcome — Visual Studio Code").isEmpty)
        #expect(n("main.rs — app [SSH: box]").isEmpty)
        #expect(n("").isEmpty)
        #expect(VSCodeCursorAdapter.workspaceName(fromTitle: "x.ts — GODSEYE") == "GODSEYE")
    }

    @Test func captureResolvesByTitleAndStorage() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let godseye = try mkdir(tmp, "Projects", "GODSEYE")
        let other = try mkdir(tmp, "Projects", "other")
        _ = try writeStorage(tmp, dirName: "Cursor", json: """
        {"windowsState":{"lastActiveWindow":{"folder":"\(godseye.absoluteString)"},
         "openedWindows":[{"folder":"\(other.absoluteString)"}]}}
        """)
        let adapter = VSCodeCursorAdapter(applicationSupport: tmp)
        let bundle = "com.todesktop.230313mzl4w4u92"
        let windows = [
            window(bundle, title: "index.ts — GODSEYE", index: 0),
            window(bundle, title: "other — Cursor", index: 1),
            window(bundle, title: "GODSEYE — Cursor", index: 2), // duplicate
        ]
        let r = await adapter.capture(app: runningApp(bundle, name: "Cursor"), windows: windows, options: CaptureOptions())
        #expect(r.adapterID == "vscode-cursor")
        #expect(r.workspacePaths == [godseye.path, other.path])
        #expect(r.capabilities == [.launch, .geometry, .workspacePath])
        #expect(r.hasRestorableContent)
    }

    @Test func captureWalksDocumentPathToGitRoot() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let repo = try mkdir(tmp, "repo")
        _ = try mkdir(repo, ".git")
        let file = repo.appendingPathComponent("src/deep/main.swift")
        try touch(file, "print(1)")
        let adapter = VSCodeCursorAdapter(applicationSupport: tmp)
        let r = await adapter.capture(app: runningApp("com.microsoft.VSCode", name: "Code"),
                                      windows: [window("com.microsoft.VSCode", title: "main.swift", doc: file.path)],
                                      options: CaptureOptions())
        #expect(r.workspacePaths == [repo.path])
        #expect(r.documentPaths.isEmpty) // inside the workspace → not listed separately
    }

    @Test func deepestStorageFolderWinsForDocuments() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let repo = try mkdir(tmp, "mono")
        _ = try mkdir(repo, ".git")
        let pkg = try mkdir(repo, "packages", "a")
        let file = pkg.appendingPathComponent("x.ts")
        try touch(file)
        _ = try writeStorage(tmp, dirName: "Code", json: """
        {"windowsState":{"openedWindows":[{"folder":"\(pkg.absoluteString)"},{"folder":"\(repo.absoluteString)"}]}}
        """)
        let adapter = VSCodeCursorAdapter(applicationSupport: tmp)
        let r = await adapter.capture(app: runningApp("com.microsoft.VSCode"),
                                      windows: [window("com.microsoft.VSCode", doc: file.path)],
                                      options: CaptureOptions())
        #expect(r.workspacePaths == [pkg.path])
    }

    @Test func excludedAppCapturesNothing() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        var privacy = PrivacyRules()
        privacy.excludedBundleIDs.insert("com.microsoft.VSCode")
        let r = await VSCodeCursorAdapter(applicationSupport: tmp).capture(
            app: runningApp("com.microsoft.VSCode"), windows: [window("com.microsoft.VSCode", title: "a — proj")],
            options: CaptureOptions(privacy: privacy))
        #expect(!r.hasRestorableContent)
        #expect(r.capabilities == [.launch, .geometry])
    }

    @Test func liveContextUsesFocusedWindow() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let proj = try mkdir(tmp, "Projects", "KINETI")
        _ = try writeStorage(tmp, dirName: "Cursor", json: """
        {"windowsState":{"lastActiveWindow":{"folder":"\(proj.absoluteString)"}}}
        """)
        let adapter = VSCodeCursorAdapter(applicationSupport: tmp)
        let bundle = "com.todesktop.230313mzl4w4u92"
        let ctx = await adapter.liveContext(app: runningApp(bundle), focusedWindow: window(bundle, title: "a.swift — KINETI"),
                                            options: CaptureOptions())
        #expect(ctx.workspacePath == proj.path)
        let none = await adapter.liveContext(app: runningApp(bundle), focusedWindow: nil, options: CaptureOptions())
        #expect(none == .empty)
    }
}

// MARK: - Project-root walking

@Suite("ProjectRoot")
struct ProjectRootTests {
    @Test func findsGitRootFromNestedFile() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let repo = try mkdir(tmp, "repo")
        _ = try mkdir(repo, ".git")
        let nested = try mkdir(repo, "a", "b", "c")
        try touch(nested.appendingPathComponent("f.txt"))
        #expect(AdapterSupport.projectRoot(forPath: nested.appendingPathComponent("f.txt").path) == repo.path)
        #expect(AdapterSupport.projectRoot(forPath: nested.path) == repo.path)
        #expect(AdapterSupport.projectRoot(forPath: repo.path) == repo.path)
    }

    @Test func gitFileCountsAsRepoRoot() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let worktree = try mkdir(tmp, "wt")
        try touch(worktree.appendingPathComponent(".git"), "gitdir: /elsewhere")
        let sub = try mkdir(worktree, "sub")
        #expect(AdapterSupport.projectRoot(forPath: sub.path) == worktree.path)
    }

    @Test func gitRootBeatsNearerMarker() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let repo = try mkdir(tmp, "mono")
        _ = try mkdir(repo, ".git")
        let pkg = try mkdir(repo, "pkg")
        try touch(pkg.appendingPathComponent("package.json"), "{}")
        #expect(AdapterSupport.projectRoot(forPath: pkg.path) == repo.path)
    }

    @Test func markerWithoutGit() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let proj = try mkdir(tmp, "swiftpkg")
        try touch(proj.appendingPathComponent("Package.swift"), "// swift")
        let sources = try mkdir(proj, "Sources", "X")
        #expect(AdapterSupport.projectRoot(forPath: sources.path) == proj.path)
        let xc = try mkdir(tmp, "xc")
        _ = try mkdir(xc, "App.xcodeproj")
        #expect(AdapterSupport.projectRoot(forPath: xc.path) == xc.path)
    }

    @Test func noMarkersMeansNil() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let plain = try mkdir(tmp, "plain", "deeper")
        #expect(AdapterSupport.projectRoot(forPath: plain.path) == nil)
    }

    @Test func ignoredDirectories() {
        let h = AdapterSupport.homePath
        for p in ["/", h, h + "/Desktop", h + "/Downloads", h + "/Library/Caches", "/Applications/Foo.app", "/System/Library"] {
            #expect(AdapterSupport.isIgnoredRoot(p), "\(p)")
            #expect(AdapterSupport.projectRoot(forPath: p) == nil, "\(p)")
        }
        #expect(!AdapterSupport.isIgnoredRoot(h + "/Projects/App"))
    }

    @Test func normalizePath() {
        #expect(AdapterSupport.normalizePath("file:///Users/a/My%20Dir/") == "/Users/a/My Dir")
        #expect(AdapterSupport.normalizePath("/a/b/../c") == "/a/c")
        #expect(AdapterSupport.normalizePath("~") == AdapterSupport.homePath)
        #expect(AdapterSupport.normalizePath("relative/path") == nil)
        #expect(AdapterSupport.normalizePath("   ") == nil)
        #expect(AdapterSupport.normalizePath("/") == "/")
    }
}

// MARK: - Browser

@Suite("BrowserAdapter")
struct BrowserAdapterTests {
    private let listing = [
        "0\t1\thttps://github.com/org/repo\tRepo · GitHub",
        "0\t0\thttps://accounts.google.com/signin\tSign in",
        "0\t0\thttps://www.paypal.com/myaccount\tPayPal",
        "0\t0\thttps://mybank.example.com/home\tMy Bank",
        "1\t1\thttps://swift.org/blog\tSwift\tBlog with tab",
        "1\t0\tabout:blank\t",
        "1\t0\tchrome://settings\tSettings",
        "1\t0\tfile:///etc/passwd\tpasswd",
        "garbage line",
        "x\t0\thttps://bad.example\tBad index",
    ].joined(separator: "\n")

    @Test func parseFiltersExcludedDomainsAndNonWebURLs() {
        let tabs = BrowserAdapter.parseTabListing(listing, privacy: .default)
        #expect(tabs.map(\.url) == ["https://github.com/org/repo", "https://swift.org/blog"])
        #expect(tabs[0].isActive && tabs[0].windowIndex == 0)
        #expect(tabs[1].windowIndex == 1)
        #expect(tabs[1].title == "Swift\tBlog with tab") // everything after the third tab is the title
    }

    @Test func customExcludedDomains() {
        var rules = PrivacyRules()
        rules.excludedDomains = ["github.com"]
        let tabs = BrowserAdapter.parseTabListing(listing, privacy: rules)
        #expect(!tabs.map(\.url).contains("https://github.com/org/repo"))
        #expect(tabs.map(\.url).contains("https://accounts.google.com/signin"))
    }

    @Test func titlesAreRedacted() {
        let line = "0\t1\thttps://example.com/x\tMail alice@example.org inbox"
        let tabs = BrowserAdapter.parseTabListing(line, privacy: .default)
        #expect(tabs.count == 1)
        #expect(!tabs[0].title.contains("alice@example.org"))
        #expect(tabs[0].title.contains("•••"))
    }

    @Test func tabLimit() {
        let many = (0..<500).map { "0\t0\thttps://example.com/\($0)\tT\($0)" }.joined(separator: "\n")
        #expect(BrowserAdapter.parseTabListing(many, privacy: .default).count == BrowserAdapter.maxTabs)
        #expect(BrowserAdapter.parseTabListing(many, privacy: .default, limit: 3).count == 3)
    }

    @Test func activeTabParsing() {
        #expect(BrowserAdapter.parseActiveTab("https://swift.org\tSwift", privacy: .default)?.url == "https://swift.org")
        #expect(BrowserAdapter.parseActiveTab("https://swift.org\tSwift", privacy: .default)?.title == "Swift")
        #expect(BrowserAdapter.parseActiveTab("https://accounts.google.com/x\tLogin", privacy: .default) == nil)
        #expect(BrowserAdapter.parseActiveTab("", privacy: .default) == nil)
        #expect(BrowserAdapter.parseActiveTab("chrome://newtab\tNew", privacy: .default) == nil)
    }

    @Test func scriptsSkipPrivateWindows() {
        let chrome = BrowserAdapter.tabListScript(forBundleID: "com.google.Chrome")
        #expect(chrome.contains("incognito"))
        #expect(chrome.contains("com.google.Chrome"))
        let arc = BrowserAdapter.tabListScript(forBundleID: "company.thebrowser.Browser")
        #expect(arc.contains("incognito of w"))
        for id in ["com.brave.Browser", "com.microsoft.edgemac"] {
            #expect(BrowserAdapter.tabListScript(forBundleID: id).contains("mode of w"))
            #expect(BrowserAdapter.activeTabScript(forBundleID: id).contains("incognito"))
        }
        let safari = BrowserAdapter.tabListScript(forBundleID: "com.apple.Safari")
        #expect(safari.contains("current tab"))
        #expect(BrowserAdapter.flavor(forBundleID: "com.apple.Safari") == .safari)
        #expect(BrowserAdapter.flavor(forBundleID: "company.thebrowser.Browser") == .arc)
        #expect(BrowserAdapter.flavor(forBundleID: "com.brave.Browser") == .chromium)
    }

    @Test func captureWithoutOptInReadsNothing() async {
        // browserTabHarvesting defaults to false → no AppleScript is run, no tabs returned.
        let r = await BrowserAdapter().capture(app: runningApp("com.google.Chrome", name: "Chrome"), windows: [],
                                               options: CaptureOptions())
        #expect(r.browserTabs.isEmpty)
        #expect(r.capabilities == [.launch, .geometry])
        let ctx = await BrowserAdapter().liveContext(app: runningApp("com.google.Chrome"), focusedWindow: nil,
                                                     options: CaptureOptions())
        #expect(ctx == .empty)
    }

    @Test func captureOptedInButAppExcludedReadsNothing() async {
        var privacy = PrivacyRules()
        privacy.browserTabHarvesting = true
        privacy.excludedBundleIDs.insert("com.google.Chrome")
        let r = await BrowserAdapter().capture(app: runningApp("com.google.Chrome"), windows: [],
                                               options: CaptureOptions(privacy: privacy))
        #expect(r.browserTabs.isEmpty)
    }
}

// MARK: - Finder / Xcode

@Suite("FinderXcode")
struct FinderXcodeTests {
    @Test func protectedLocationsAreNeverProbed() {
        let home = "/Users/someone"
        for p in ["Downloads", "Downloads/Show/ep1.mkv", "Documents/GitHub/app", "Desktop",
                  "Library/Mobile Documents/com~apple~CloudDocs/x", "Library/CloudStorage/Dropbox/y",
                  "Library/Containers/com.foo/Data"] {
            #expect(ProtectedLocations.isProtected(home + "/" + p, home: home), "\(p)")
        }
        #expect(ProtectedLocations.isProtected("/Volumes/USB/project", home: home))
        for p in ["Code/orbit-api", "Downloads2/x", "Library/Application Support/Code/storage.json", ""] {
            #expect(!ProtectedLocations.isProtected(home + "/" + p, home: home), "\(p)")
        }
        #expect(!ProtectedLocations.isProtected("/tmp/x", home: home))
    }

    @Test func protectedPathsUseHeuristicsInsteadOfTheDisk() {
        // Nothing exists at these paths; inside a protected folder we must not ask the filesystem.
        let dl = NSHomeDirectory() + "/Downloads/kinetidesk-test-does-not-exist"
        #expect(AdapterSupport.exists(dl + "/movie.mkv"))
        #expect(AdapterSupport.isRegularFile(dl + "/movie.mkv"))
        #expect(AdapterSupport.isDirectory(dl))
        #expect(AdapterSupport.projectRoot(forPath: dl + "/repo/src/main.swift") == nil)
        #expect(!AdapterSupport.hasProjectMarker(in: dl))
        #expect(!AdapterSupport.exists("/definitely/not/here"))
    }

    @Test func finderFoldersFromWindowDocumentPaths() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let a = try mkdir(tmp, "A")
        let b = try mkdir(tmp, "B")
        let windows = [
            window("com.apple.finder", doc: b.absoluteString, index: 1),
            window("com.apple.finder", doc: a.absoluteString, index: 0),
            window("com.apple.finder", doc: nil, index: 2),
        ]
        #expect(FinderAdapter.folders(from: windows) == [a.path, b.path])
    }

    @Test func finderCaptureDoesNotRequireLaunch() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let a = try mkdir(tmp, "A")
        let r = await FinderAdapter().capture(app: runningApp("com.apple.finder", name: "Finder"),
                                              windows: [window("com.apple.finder", doc: a.path)],
                                              options: CaptureOptions())
        #expect(r.workspacePaths == [a.path])
        #expect(!r.launchIfNeeded)
        #expect(!r.capabilities.contains(.launch))
    }

    @Test func xcodeContainerDiscovery() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Workspace beats project in the same folder.
        let both = try mkdir(tmp, "both")
        _ = try mkdir(both, "App.xcodeproj")
        _ = try mkdir(both, "App.xcworkspace")
        let src = try mkdir(both, "Sources", "Feature")
        try touch(src.appendingPathComponent("View.swift"))
        #expect(XcodeAdapter.container(forPath: src.appendingPathComponent("View.swift").path) == both.path + "/App.xcworkspace")

        // Project only.
        let proj = try mkdir(tmp, "proj")
        _ = try mkdir(proj, "P.xcodeproj")
        try touch(proj.appendingPathComponent("a/b.swift"))
        #expect(XcodeAdapter.container(forPath: proj.path + "/a/b.swift") == proj.path + "/P.xcodeproj")

        // Swift package.
        let pkg = try mkdir(tmp, "pkg")
        try touch(pkg.appendingPathComponent("Package.swift"), "// swift-tools-version: 6.0")
        try touch(pkg.appendingPathComponent("Sources/M/m.swift"))
        #expect(XcodeAdapter.container(forPath: pkg.path + "/Sources/M/m.swift") == pkg.path)
        #expect(XcodeAdapter.openURL(forContainer: pkg.path).lastPathComponent == "Package.swift")
        #expect(XcodeAdapter.openURL(forContainer: proj.path + "/P.xcodeproj").lastPathComponent == "P.xcodeproj")

        // Embedded workspace inside an xcodeproj resolves to the project.
        let embedded = proj.path + "/P.xcodeproj/project.xcworkspace"
        #expect(XcodeAdapter.container(forPath: embedded) == proj.path + "/P.xcodeproj")

        // Nothing found.
        let none = try mkdir(tmp, "none", "x")
        #expect(XcodeAdapter.container(forPath: none.path) == nil)
        #expect(XcodeAdapter.container(forPath: AdapterSupport.homePath) == nil)
    }

    @Test func xcodeCaptureUsesWindowDocuments() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let proj = try mkdir(tmp, "proj")
        _ = try mkdir(proj, "P.xcodeproj")
        let file = proj.appendingPathComponent("Sources/a.swift")
        try touch(file)
        let r = await XcodeAdapter().capture(
            app: runningApp("com.apple.dt.Xcode", name: "Xcode"),
            windows: [window("com.apple.dt.Xcode", doc: file.path), window("com.apple.dt.Xcode", doc: file.path, index: 1)],
            options: CaptureOptions())
        #expect(r.workspacePaths == [proj.path + "/P.xcodeproj"])
        #expect(r.capabilities.contains(.workspacePath))
    }
}

// MARK: - Terminal

@Suite("TerminalAdapter")
struct TerminalAdapterTests {
    @Test func cwdLookupOnOwnProcess() throws {
        let cwd = try #require(ProcessTree.currentDirectory(of: getpid()))
        let expected = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path
        #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == expected)
        #expect(ProcessTree.name(of: getpid()) != nil)
        #expect(ProcessTree.parentPID(of: getpid()) == getppid())
    }

    @Test func discoversChildShellAndItsCwd() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let work = try mkdir(tmp, "work")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 3; true"]
        p.currentDirectoryURL = work
        try p.run()
        defer { p.terminate() }
        Thread.sleep(forTimeInterval: 0.3)

        #expect(ProcessTree.childPIDs(of: getpid()).contains(p.processIdentifier))
        let shells = ProcessTree.shellDescendants(of: getpid())
        #expect(shells.contains { $0.pid == p.processIdentifier && ProcessTree.shellNames.contains($0.name) }) // /bin/sh reports as "bash"
        let cwd = try #require(ProcessTree.currentDirectory(of: p.processIdentifier))
        #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == work.path)
        #expect(ProcessTree.isDescendant(p.processIdentifier, of: getpid()))

        // Full discovery uses an isolated (empty) hook directory.
        let hooks = ShellHookGenerator(reportsDirectory: tmp.appendingPathComponent("cwd"), configDirectory: tmp)
        let dirs = TerminalAdapter(hooks: hooks).discoverDirectories(terminalPID: getpid())
        #expect(dirs.contains { $0.path == work.path })
    }

    @Test func discoveryMergesHookReports() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let reports = try mkdir(tmp, "cwd")
        let hooked = try mkdir(tmp, "hooked")
        // Report for the test process's *child*: spawn a long-lived non-shell child that is a descendant.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["3"]
        try p.run()
        defer { p.terminate() }
        try touch(reports.appendingPathComponent("\(p.processIdentifier)"), hooked.path + "\n")
        let hooks = ShellHookGenerator(reportsDirectory: reports, configDirectory: tmp)
        let dirs = TerminalAdapter(hooks: hooks).discoverDirectories(terminalPID: getpid())
        #expect(dirs.contains { $0.path == hooked.path })
    }

    @Test func cleanedDropsRootMissingAndDuplicates() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let a = try mkdir(tmp, "a")
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        let input = [
            TerminalAdapter.ShellDirectory(pid: 1, path: "/", reportedAt: nil),
            TerminalAdapter.ShellDirectory(pid: 2, path: a.path, reportedAt: old),
            TerminalAdapter.ShellDirectory(pid: 3, path: a.path, reportedAt: new),
            TerminalAdapter.ShellDirectory(pid: 4, path: tmp.path + "/gone", reportedAt: nil),
        ]
        let out = TerminalAdapter.cleaned(input)
        #expect(out.count == 1)
        #expect(out[0].pid == 3)
    }

    @Test func liveDirectoryPicking() {
        let a = TerminalAdapter.ShellDirectory(pid: 1, path: "/Users/x/Projects/ALPHA", reportedAt: Date(timeIntervalSince1970: 10))
        let b = TerminalAdapter.ShellDirectory(pid: 2, path: "/Users/x/Projects/BETA", reportedAt: Date(timeIntervalSince1970: 20))
        let c = TerminalAdapter.ShellDirectory(pid: 3, path: "/Users/x/other", reportedAt: nil)
        // Title match wins over recency.
        #expect(TerminalAdapter.pickLive(from: [a, b, c], windowTitle: "alpha — zsh — 80x24") == a.path)
        // No title match → most recent hook report.
        #expect(TerminalAdapter.pickLive(from: [a, b, c], windowTitle: "zsh") == b.path)
        #expect(TerminalAdapter.pickLive(from: [a, b, c], windowTitle: nil) == b.path)
        // No hook reports → first.
        #expect(TerminalAdapter.pickLive(from: [c], windowTitle: nil) == c.path)
        #expect(TerminalAdapter.pickLive(from: [], windowTitle: "x") == nil)
    }

    @Test func openStyles() {
        #expect(TerminalAdapter.openStyle(forBundleID: "com.apple.Terminal") == .folder)
        #expect(TerminalAdapter.openStyle(forBundleID: "com.googlecode.iterm2") == .folder)
        #expect(TerminalAdapter.openStyle(forBundleID: "dev.warp.Warp-Stable") == .folder)
        #expect(TerminalAdapter.openStyle(forBundleID: "com.mitchellh.ghostty") == .newInstance(flag: "--working-directory="))
        #expect(TerminalAdapter.openStyle(forBundleID: "net.kovidgoyal.kitty") == .newInstance(flag: "--directory="))
    }
}

// MARK: - Generic adapter & restore edge cases

@Suite("GenericAdapter")
struct GenericAdapterTests {
    @Test func captureKeepsExistingDocuments() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let doc = tmp.appendingPathComponent("notes.txt")
        try touch(doc)
        let windows = [
            window(doc: doc.absoluteString, index: 1),
            window(doc: doc.path, index: 0),
            window(doc: tmp.path + "/missing.txt", index: 2),
            window(doc: nil, index: 3),
        ]
        let r = await GenericAXAdapter().capture(app: runningApp("com.test.app"), windows: windows, options: CaptureOptions())
        #expect(r.documentPaths == [doc.path])
        #expect(r.adapterID == "generic-ax")
        #expect(r.capabilities == [.launch, .geometry, .documents])
        #expect(await GenericAXAdapter().liveContext(app: runningApp("x"), focusedWindow: nil, options: CaptureOptions()) == .empty)
    }

    @Test func restoreOfUninstalledAppReportsNotInstalled() async {
        let r = AppResource(bundleID: "dev.kinetidesk.tests.not-installed", appName: "Ghost", adapterID: "generic-ax",
                            documentPaths: ["/tmp/x.txt"])
        for adapter in [GenericAXAdapter() as any AppAdapter, VSCodeCursorAdapter(), TerminalAdapter(), BrowserAdapter(), XcodeAdapter()] {
            let result = await adapter.restore(r, options: RestoreOptions())
            #expect(result.outcome == .notInstalled, "\(adapter.id)")
            #expect(result.id == r.id)
            #expect(!result.outcome.isSuccess)
        }
    }

    @Test func browserRestoreFiltersExcludedTabsWithoutLaunching() async {
        let r = AppResource(bundleID: "dev.kinetidesk.tests.not-installed", appName: "Ghost", adapterID: "browser",
                            browserTabs: [BrowserTab(url: "https://accounts.google.com/x", title: "t")])
        let result = await BrowserAdapter().restore(r, options: RestoreOptions())
        #expect(result.outcome == .notInstalled)
    }
}

// MARK: - Subprocess helpers

@Suite("Subprocess")
struct SubprocessTests {
    @Test func runsAndCapturesOutput() throws {
        let out = try #require(AdapterSupport.runProcessSync("/bin/echo", ["hello"], timeout: 2))
        #expect(out.status == 0)
        #expect(!out.timedOut)
        #expect(out.stdout == "hello\n")
    }

    @Test func killsOnTimeout() throws {
        let start = Date()
        let out = try #require(AdapterSupport.runProcessSync("/bin/sleep", ["10"], timeout: 0.2))
        #expect(out.timedOut)
        #expect(Date().timeIntervalSince(start) < 3)
    }

    @Test func missingExecutableReturnsNil() {
        #expect(AdapterSupport.runProcessSync("/nonexistent/binary", [], timeout: 1) == nil)
    }

    @Test func asyncRunnerAndDeadline() async {
        let out = await AdapterSupport.runProcess("/bin/echo", ["x"], timeout: 2)
        #expect(out?.stdout == "x\n")
        let fast = await AdapterSupport.withDeadline(1) { 42 }
        #expect(fast == 42)
        let slow = await AdapterSupport.withDeadline(0.1) { () -> Int in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return 1
        }
        #expect(slow == nil)
    }
}

// MARK: - Shell hooks

@Suite("ShellHook", .serialized)
struct ShellHookTests {
    private func makeGenerator() throws -> (ShellHookGenerator, URL, URL) {
        let tmp = try makeTempDir("hook")
        let config = tmp.appendingPathComponent("config")
        let reports = config.appendingPathComponent("cwd")
        return (ShellHookGenerator(reportsDirectory: reports, configDirectory: config), tmp, reports)
    }

    @Test func zshScriptContent() throws {
        let (gen, tmp, reports) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let s = gen.script(for: .zsh)
        #expect(s.contains("add-zsh-hook chpwd"))
        #expect(s.contains("add-zsh-hook zshexit"))
        #expect(s.contains("$PWD"))
        #expect(s.contains("mkdir -p"))
        #expect(s.contains("'\(reports.path)'"))
        #expect(s.contains("\"$__kinetidesk_dir/$$\""))
        // initial call after registration
        let lastLine = s.split(separator: "\n").last.map(String.init)
        #expect(lastLine == "__kinetidesk_report")
        #expect(!s.contains("echo ")) // silent
    }

    @Test func bashScriptContent() throws {
        let (gen, tmp, reports) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let s = gen.script(for: .bash)
        #expect(s.contains("PROMPT_COMMAND"))
        #expect(s.contains("$PWD"))
        #expect(s.contains("'\(reports.path)'"))
        #expect(s.contains("mv -f"))
        #expect(s.contains("trap '__kinetidesk_cleanup' EXIT"))
    }

    @Test func fishScriptContent() throws {
        let (gen, tmp, reports) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let s = gen.script(for: .fish)
        #expect(s.contains("--on-variable PWD"))
        #expect(s.contains("$fish_pid"))
        #expect(s.contains("--on-event fish_exit"))
        #expect(s.contains("'\(reports.path)'"))
    }

    @Test func pathsWithQuotesAreEscaped() {
        #expect(ShellHookGenerator.singleQuoted("/a b/it's") == "'/a b/it'\\''s'")
        let gen = ShellHookGenerator(reportsDirectory: URL(fileURLWithPath: "/tmp/o'brien/cwd"),
                                     configDirectory: URL(fileURLWithPath: "/tmp/o'brien"))
        #expect(gen.script(for: .zsh).contains("'/tmp/o'\\''brien/cwd'"))
    }

    @Test func installWritesScriptAndReturnsSourceLine() throws {
        let (gen, tmp, _) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        for shell in ShellKind.allCases {
            let (url, line) = try gen.install(for: shell)
            #expect(url.lastPathComponent == "shell-hook.\(shell.rawValue)")
            #expect(try String(contentsOf: url, encoding: .utf8) == gen.script(for: shell))
            let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(perms == 0o644)
            #expect(line.contains("source"))
            #expect(line.contains(url.path) || line.contains("$HOME"))
        }
        // Idempotent.
        _ = try gen.install(for: .zsh)
    }

    @Test func defaultInstallLocationFollowsKinetiPaths() {
        // Only checks the mapping; does not write.
        #expect(KinetiPaths.shellHook(extension: "zsh").lastPathComponent == "shell-hook.zsh")
        _ = ShellHookGenerator() // public init
    }

    @Test func reportedDirectoriesParsesAndPrunes() throws {
        let (gen, tmp, reports) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)

        let me = getpid()
        let dead: Int32 = 2_000_000_000
        try touch(reports.appendingPathComponent("\(me)"), "/Users/test/Projects/GODSEYE\n")
        try touch(reports.appendingPathComponent("\(dead)"), "/Users/test/old\n")
        try touch(reports.appendingPathComponent("\(getppid())"), "relative/not/absolute\n")
        try touch(reports.appendingPathComponent("not-a-pid"), "/x\n")
        try touch(reports.appendingPathComponent(".\(dead).tmp"), "/x\n")

        let result = gen.reportedDirectories()
        #expect(result == [me: "/Users/test/Projects/GODSEYE"])
        // Stale files are deleted; live and unrelated files are kept.
        #expect(!FileManager.default.fileExists(atPath: reports.appendingPathComponent("\(dead)").path))
        #expect(!FileManager.default.fileExists(atPath: reports.appendingPathComponent(".\(dead).tmp").path))
        #expect(FileManager.default.fileExists(atPath: reports.appendingPathComponent("\(me)").path))
    }

    @Test func missingReportsDirectoryIsEmpty() throws {
        let (gen, tmp, _) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(gen.reportedDirectories().isEmpty)
    }

    /// Source the generated hook in a real shell, change directory, and read the report back.
    private func exerciseHook(shellPath: String, shell: ShellKind, interactiveFlag: String) throws {
        guard FileManager.default.isExecutableFile(atPath: shellPath) else { return }
        let (gen, tmp, reports) = try makeGenerator()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (hook, _) = try gen.install(for: shell)
        let target = try mkdir(tmp, "target dir")

        let p = Process()
        p.executableURL = URL(fileURLWithPath: shellPath)
        let cmd: String
        switch shell {
        case .zsh:
            cmd = "source '\(hook.path)'; source '\(hook.path)'; cd '\(target.path)'; print -r -- $$; cat '\(reports.path)'/$$; :"
        default:
            cmd = "source '\(hook.path)'; source '\(hook.path)'; cd '\(target.path)'; __kinetidesk_report; echo $$; cat '\(reports.path)'/$$; :"
        }
        p.arguments = [interactiveFlag, "-c", cmd]
        var env = ProcessInfo.processInfo.environment
        env["ZDOTDIR"] = tmp.path // keep the user's rc files out of it
        env["HOME"] = tmp.path
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        // [pid, reported cwd] — and nothing else (the hook is silent).
        #expect(lines.count == 2, "\(shell): \(lines)")
        if lines.count == 2 {
            #expect(lines[1] == target.path, "\(shell)")
            // The shell exited → its cleanup removed the report.
            let gone = !FileManager.default.fileExists(atPath: reports.appendingPathComponent(lines[0]).path)
            #expect(gone, "\(shell) cleanup")
        }
    }

    @Test func zshHookWorksInRealShell() throws {
        try exerciseHook(shellPath: "/bin/zsh", shell: .zsh, interactiveFlag: "-i")
    }

    @Test func bashHookWorksInRealShell() throws {
        try exerciseHook(shellPath: "/bin/bash", shell: .bash, interactiveFlag: "-i")
    }
}
