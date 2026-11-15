// Finder (folder windows) and Xcode (workspace / project / package discovery).
import AppKit
import Foundation
import KinetiModels

// MARK: - Finder

public struct FinderAdapter: AppAdapter {
    public let id = "finder"
    public let displayName = "Finder"
    public let supportedBundleIDs: Set<String> = ["com.apple.finder"]
    public let capabilities: RestoreCapabilitySet = [.geometry, .documents, .workspacePath]

    public init() {}

    /// Folders shown by Finder windows. Finder exposes each window's folder through Accessibility
    /// (`AXDocument`), so no Automation ("control Finder") permission is ever requested. A Finder
    /// window's document is always a folder, so nothing is probed on disk either.
    static func folders(from windows: [CapturedWindow]) -> [String] {
        let paths = windows.sorted { $0.windowIndex < $1.windowIndex }
            .compactMap { $0.documentPath.flatMap(AdapterSupport.normalizePath) }
        return AdapterSupport.unique(paths)
    }

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        var folders: [String] = []
        if !options.privacy.isExcluded(bundleID: app.bundleID) {
            folders = Self.folders(from: windows)
        }
        var caps: RestoreCapabilitySet = [.geometry]
        if !folders.isEmpty { caps.formUnion([.workspacePath, .documents]) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, workspacePaths: folders,
                           capabilities: caps, launchIfNeeded: false)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        guard !options.privacy.isExcluded(bundleID: app.bundleID),
              let folder = focusedWindow.flatMap({ Self.folders(from: [$0]).first }) else { return .empty }
        return LiveAppContext(workspacePath: folder)
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        if resource.workspacePaths.isEmpty { return ["Finder is always running — nothing to open"] }
        return resource.workspacePaths.map { "Open \(KinetiPaths.abbreviate($0)) in Finder" }
    }

    /// Finder is never launched or quit; each folder is opened with `NSWorkspace.open(_:)`.
    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        func result(_ outcome: AppRestoreOutcome, restored: [String] = [], failed: [String] = []) -> AppRestoreResult {
            AppRestoreResult(id: resource.id, bundleID: resource.bundleID, appName: resource.appName,
                             adapterID: id, outcome: outcome, restoredItems: restored, failedItems: failed)
        }
        let folders = (resource.workspacePaths + resource.documentPaths).compactMap(AdapterSupport.normalizePath)
        guard options.openResources, !folders.isEmpty else { return result(.alreadyRunning) }
        var restored: [String] = [], failed: [String] = []
        for folder in AdapterSupport.unique(folders) {
            let label = KinetiPaths.abbreviate(folder)
            guard AdapterSupport.exists(folder) else {
                failed.append("\(label) — no longer exists")
                continue
            }
            let url = URL(fileURLWithPath: folder)
            let opened = await AdapterSupport.withDeadline(10) { () -> Bool in
                NSWorkspace.shared.open(url)
            }
            if opened == true { restored.append(label) } else { failed.append("\(label) — could not be opened") }
        }
        if failed.isEmpty { return result(.resourcesOpened, restored: restored) }
        return result(restored.isEmpty ? .failed : .partiallyRestored, restored: restored, failed: failed)
    }
}

// MARK: - Xcode

public struct XcodeAdapter: AppAdapter {
    public let id = "xcode"
    public let displayName = "Xcode"
    public let supportedBundleIDs: Set<String> = ["com.apple.dt.Xcode"]
    public let capabilities: RestoreCapabilitySet = [.launch, .geometry, .workspacePath, .documents]

    public init() {}

    /// Nearest `.xcworkspace` / `.xcodeproj` / `Package.swift` folder at or above `path`.
    /// Returns the workspace or project path, or the package directory. A workspace embedded in an
    /// `.xcodeproj` resolves to the project. Nil for home / system directories.
    static func container(forPath raw: String) -> String? {
        guard var cur = AdapterSupport.normalizePath(raw) else { return nil }
        let fm = FileManager.default
        for _ in 0..<25 {
            let ext = (cur as NSString).pathExtension
            if ext == "xcodeproj" { return cur }
            if ext == "xcworkspace" {
                let up = AdapterSupport.parent(of: cur)
                return (up as NSString).pathExtension == "xcodeproj" ? up : cur
            }
            if AdapterSupport.isIgnoredRoot(cur) { return nil }
            if ProtectedLocations.canProbe(cur), AdapterSupport.isDirectory(cur) {
                let items = ((try? fm.contentsOfDirectory(atPath: cur)) ?? []).sorted()
                if let ws = items.first(where: { $0.hasSuffix(".xcworkspace") }) { return cur + "/" + ws }
                if let proj = items.first(where: { $0.hasSuffix(".xcodeproj") }) { return cur + "/" + proj }
                if items.contains("Package.swift") { return cur }
            }
            let up = AdapterSupport.parent(of: cur)
            if up == cur { return nil }
            cur = up
        }
        return nil
    }

    /// What to hand to Xcode for a stored container path (a package directory opens via its manifest).
    static func openURL(forContainer path: String) -> URL {
        let ext = (path as NSString).pathExtension
        if ext != "xcodeproj", ext != "xcworkspace", ProtectedLocations.canProbe(path), AdapterSupport.isDirectory(path),
           FileManager.default.fileExists(atPath: path + "/Package.swift") {
            return URL(fileURLWithPath: path + "/Package.swift")
        }
        return URL(fileURLWithPath: path)
    }

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        var containers: [String] = []
        if !options.privacy.isExcluded(bundleID: app.bundleID) {
            for w in windows.sorted(by: { $0.windowIndex < $1.windowIndex }) {
                if let doc = w.documentPath, let c = Self.container(forPath: doc) { containers.append(c) }
            }
        }
        containers = AdapterSupport.unique(containers)
        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !containers.isEmpty { caps.formUnion([.workspacePath, .documents]) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, workspacePaths: containers,
                           capabilities: caps)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        guard !options.privacy.isExcluded(bundleID: app.bundleID),
              let doc = focusedWindow?.documentPath, let c = Self.container(forPath: doc) else { return .empty }
        return LiveAppContext(workspacePath: c)
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        AdapterSupport.plannedActions(for: resource, openVerb: "Open", paths: resource.workspacePaths)
    }

    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        let targets = resource.workspacePaths.compactMap(AdapterSupport.normalizePath).map {
            AdapterSupport.OpenTarget(label: KinetiPaths.abbreviate($0), urls: [Self.openURL(forContainer: $0)])
        }
        return await AdapterSupport.restore(resource: resource, adapterID: id, options: options, targets: targets)
    }
}
