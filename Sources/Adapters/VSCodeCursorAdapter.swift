// VS Code family + Zed editors: discover workspace folders, reopen them with the editor.
import Foundation
import KinetiModels

public struct VSCodeCursorAdapter: AppAdapter {
    public let id = "vscode-cursor"
    public let displayName = "Code editors"
    public let supportedBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed",
        "com.exafunction.windsurf",
        "com.google.antigravity-ide",      // Antigravity IDE (VS Code fork)
        "com.vscodium",                    // VSCodium
    ]
    public let capabilities: RestoreCapabilitySet = [.launch, .geometry, .workspacePath, .documents]

    /// `~/Library/Application Support` (injectable for tests).
    let applicationSupport: URL

    public init() {
        self.init(applicationSupport: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true))
    }

    init(applicationSupport: URL) {
        self.applicationSupport = applicationSupport
    }

    // MARK: Pure helpers

    /// Folder of the editor's `User/globalStorage/storage.json` (nil for editors without one, e.g. Zed).
    static func storageDirectoryName(forBundleID bundleID: String) -> String? {
        switch bundleID {
        case "com.microsoft.VSCode": "Code"
        case "com.microsoft.VSCodeInsiders": "Code - Insiders"
        case "com.todesktop.230313mzl4w4u92": "Cursor"
        case "com.exafunction.windsurf": "Windsurf"
        case "com.google.antigravity-ide": "Antigravity IDE"
        case "com.vscodium": "VSCodium"
        default: nil
        }
    }

    func storageURL(forBundleID bundleID: String) -> URL? {
        Self.storageDirectoryName(forBundleID: bundleID).map {
            applicationSupport.appendingPathComponent($0 + "/User/globalStorage/storage.json")
        }
    }

    /// Local workspace folders (or `.code-workspace` files) the editor last had open, most recently
    /// active first. Reads `windowsState.lastActiveWindow` and `windowsState.openedWindows[]`
    /// (`folder` or `workspaceIdentifier.configURIPath`) plus `backupWorkspaces.folders[].folderUri`.
    /// Remote (`vscode-remote://`) entries are dropped. Never throws.
    static func parseStorage(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var out: [String] = []

        func add(_ uri: String?) {
            guard let uri, uri.hasPrefix("file://") || uri.hasPrefix("/"),
                  let path = AdapterSupport.normalizePath(uri) else { return }
            out.append(path)
        }
        func addWindow(_ window: [String: Any]?) {
            guard let window else { return }
            add(window["folder"] as? String)
            if let ws = window["workspaceIdentifier"] as? [String: Any] {
                add(ws["configURIPath"] as? String)
            }
        }

        if let state = root["windowsState"] as? [String: Any] {
            addWindow(state["lastActiveWindow"] as? [String: Any])
            for w in (state["openedWindows"] as? [[String: Any]]) ?? [] { addWindow(w) }
        }
        if let backup = root["backupWorkspaces"] as? [String: Any] {
            for f in (backup["folders"] as? [[String: Any]]) ?? [] { add(f["folderUri"] as? String) }
        }
        return AdapterSupport.unique(out)
    }

    private static let appTitleSuffixes = ["Visual Studio Code - Insiders", "Visual Studio Code", "Antigravity IDE", "VSCodium", "Cursor", "Windsurf", "Zed"]
    private static let titleSeparators = [" — ", " – ", " - "]
    private static let ignoredNames: Set<String> = ["welcome", "settings", "untitled", "untitled (workspace)", "get started"]

    /// Candidate workspace names from a window title, most likely first.
    /// `"file.ts — GODSEYE"` → `["GODSEYE", "file.ts"]`; `"GODSEYE — Cursor"` → `["GODSEYE"]`;
    /// `"● a.ts — proj — Visual Studio Code"` → `["proj", "a.ts"]`. Remote windows yield `[]`.
    static func workspaceNameCandidates(fromTitle title: String) -> [String] {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("[SSH") || t.contains("[WSL") || t.contains("[Dev Container") { return [] }
        t = t.replacingOccurrences(of: "[Extension Development Host]", with: "")
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "●• ").union(.whitespacesAndNewlines))
        for suffix in appTitleSuffixes where t.hasSuffix(suffix) {
            t = String(t.dropLast(suffix.count))
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "—–- ").union(.whitespacesAndNewlines))
            break
        }
        var parts = [t]
        for sep in titleSeparators where t.contains(sep) {
            parts = t.components(separatedBy: sep)
            break
        }
        var names: [String] = []
        for raw in parts.reversed() {
            var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if p.hasSuffix(" (Workspace)") { p = String(p.dropLast(" (Workspace)".count)) }
            if p.isEmpty || ignoredNames.contains(p.lowercased()) { continue }
            names.append(p)
        }
        return names
    }

    /// First candidate from `workspaceNameCandidates(fromTitle:)`.
    static func workspaceName(fromTitle title: String) -> String? {
        workspaceNameCandidates(fromTitle: title).first
    }

    /// Resolve a window to a workspace path, cross-checking the document path and title against the
    /// editor's recent-workspace storage.
    static func resolveWorkspace(documentPath: String?, title: String, storage: [String]) -> String? {
        if let doc = documentPath.flatMap(AdapterSupport.normalizePath) {
            // Deepest storage folder that contains the document wins (monorepo sub-workspaces).
            let containing = storage.filter { AdapterSupport.path(doc, isInside: $0) }
                .max { $0.count < $1.count }
            if let containing { return containing }
            if let root = AdapterSupport.projectRoot(forPath: doc) { return root }
            if AdapterSupport.isDirectory(doc), !AdapterSupport.isIgnoredRoot(doc) { return doc }
        }
        for name in workspaceNameCandidates(fromTitle: title) {
            let lowered = name.lowercased()
            if let hit = storage.first(where: { entryName($0).lowercased() == lowered }) { return hit }
        }
        return nil
    }

    private static func entryName(_ path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.hasSuffix(".code-workspace") ? String(last.dropLast(".code-workspace".count)) : last
    }

    // MARK: AppAdapter

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        guard !options.privacy.isExcluded(bundleID: app.bundleID) else {
            return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id,
                               capabilities: [.launch, .geometry])
        }
        let storage = storageURL(forBundleID: app.bundleID).map(Self.parseStorage(at:)) ?? []
        var workspaces: [String] = []
        for w in windows.sorted(by: { $0.windowIndex < $1.windowIndex }) {
            if let ws = Self.resolveWorkspace(documentPath: w.documentPath, title: w.title, storage: storage),
               !AdapterSupport.isIgnoredRoot(ws) {
                workspaces.append(ws)
            }
        }
        // Windows exist but none could be resolved: fall back to the editor's last active workspace.
        if workspaces.isEmpty, !windows.isEmpty,
           let last = storage.first(where: { AdapterSupport.exists($0) && !AdapterSupport.isIgnoredRoot($0) }) {
            workspaces.append(last)
        }
        workspaces = AdapterSupport.unique(workspaces)
        // Loose files outside every workspace.
        let docs = AdapterSupport.documentFiles(from: windows)
            .filter { doc in !workspaces.contains { AdapterSupport.path(doc, isInside: $0) } }

        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !workspaces.isEmpty { caps.insert(.workspacePath) }
        if !docs.isEmpty { caps.insert(.documents) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, workspacePaths: workspaces,
                           documentPaths: docs, capabilities: caps)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        guard !options.privacy.isExcluded(bundleID: app.bundleID), let w = focusedWindow else { return .empty }
        let storage = storageURL(forBundleID: app.bundleID).map(Self.parseStorage(at:)) ?? []
        let ws = Self.resolveWorkspace(documentPath: w.documentPath, title: w.title, storage: storage)
        return LiveAppContext(workspacePath: ws.flatMap { AdapterSupport.isIgnoredRoot($0) ? nil : $0 })
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        AdapterSupport.plannedActions(for: resource, openVerb: "Open",
                                      paths: resource.workspacePaths + resource.documentPaths)
    }

    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        let paths = resource.workspacePaths + resource.documentPaths
        let targets = paths.compactMap(AdapterSupport.normalizePath).map {
            AdapterSupport.OpenTarget(label: KinetiPaths.abbreviate($0), urls: [URL(fileURLWithPath: $0)])
        }
        return await AdapterSupport.restore(resource: resource, adapterID: id, options: options, targets: targets)
    }
}
