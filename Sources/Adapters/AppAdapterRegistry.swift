// KinetiAdapters — adapter registry, generic fallback adapter and shared helpers.
//
// Adapters launch apps and reopen *internal* resources (workspaces, tabs, cwd). They never
// move windows (the engine applies geometry via Accessibility afterwards) and need no
// Accessibility permission. Everything here is bounded: AppleEvents / subprocesses have a
// hard timeout and the child is killed when it expires.
import AppKit
import Foundation
import KinetiModels

// MARK: - Registry

/// Lookup of adapters by bundle id, falling back to the generic adapter.
public struct AppAdapterRegistry: AppAdapterProviding {
    public let adapters: [any AppAdapter]
    public let fallback: any AppAdapter

    public init(adapters: [any AppAdapter], fallback: any AppAdapter = GenericAXAdapter()) {
        self.adapters = adapters
        self.fallback = fallback
    }

    /// The production adapter set.
    public static func standard() -> AppAdapterRegistry {
        AppAdapterRegistry(
            adapters: [
                VSCodeCursorAdapter(),
                TerminalAdapter(),
                BrowserAdapter(),
                FinderAdapter(),
                XcodeAdapter(),
            ],
            fallback: GenericAXAdapter()
        )
    }

    public func adapter(forBundleID bundleID: String) -> any AppAdapter {
        adapters.first { $0.supportedBundleIDs.contains(bundleID) } ?? fallback
    }

    public func adapter(id: String) -> (any AppAdapter)? {
        if let found = adapters.first(where: { $0.id == id }) { return found }
        return fallback.id == id ? fallback : nil
    }
}

// MARK: - Generic adapter

/// Fallback for every app without a dedicated adapter: launches the app and reopens the
/// documents its windows had open (via `kAXDocumentAttribute`).
public struct GenericAXAdapter: AppAdapter {
    public let id = "generic-ax"
    public let displayName = "Generic (Accessibility)"
    public let supportedBundleIDs: Set<String> = []
    public let capabilities: RestoreCapabilitySet = [.launch, .geometry, .documents]

    public init() {}

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        var docs: [String] = []
        if !options.privacy.isExcluded(bundleID: app.bundleID) {
            docs = AdapterSupport.documentFiles(from: windows)
        }
        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !docs.isEmpty { caps.insert(.documents) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, documentPaths: docs,
                           capabilities: caps)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        .empty
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        AdapterSupport.plannedActions(for: resource, openVerb: "Open", paths: resource.documentPaths)
    }

    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        let urls = resource.documentPaths.compactMap(AdapterSupport.normalizePath).map { URL(fileURLWithPath: $0) }
        let targets = urls.map { AdapterSupport.OpenTarget(label: KinetiPaths.abbreviate($0.path), urls: [$0]) }
        return await AdapterSupport.restore(resource: resource, adapterID: id, options: options, targets: targets)
    }
}

// MARK: - Shared helpers

/// Internal helpers shared by every adapter.
enum AdapterSupport {
    // MARK: Paths

    static var homePath: String { FileManager.default.homeDirectoryForCurrentUser.path }

    /// Accepts absolute paths, `~` paths and `file://` URLs. Returns a standardized absolute path
    /// without a trailing slash, or nil.
    static func normalizePath(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if s.hasPrefix("file://") {
            var rest = String(s.dropFirst(7))
            if rest.hasPrefix("localhost/") { rest = String(rest.dropFirst("localhost".count)) }
            s = rest.removingPercentEncoding ?? rest
        }
        s = KinetiPaths.expand(s)
        guard s.hasPrefix("/") else { return nil }
        s = URL(fileURLWithPath: s).standardizedFileURL.path
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Existence check that never triggers a macOS folder prompt: inside protected locations the path is
    /// assumed to exist (reopening it goes through LaunchServices, which reports failure itself).
    static func exists(_ path: String) -> Bool {
        guard ProtectedLocations.canProbe(path) else { return true }
        return FileManager.default.fileExists(atPath: path)
    }

    /// Inside protected locations we don't stat; a path without an extension is taken to be a folder.
    static func isDirectory(_ path: String) -> Bool {
        guard ProtectedLocations.canProbe(path) else { return (path as NSString).pathExtension.isEmpty }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    static func isRegularFile(_ path: String) -> Bool {
        guard ProtectedLocations.canProbe(path) else { return !(path as NSString).pathExtension.isEmpty }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
    }

    static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    /// True when `path` is `container` or lies inside it.
    static func path(_ path: String, isInside container: String) -> Bool {
        path == container || path.hasPrefix(container == "/" ? "/" : container + "/")
    }

    /// Directories that are never a meaningful project root.
    static func isIgnoredRoot(_ path: String) -> Bool {
        let h = homePath
        let exact: Set<String> = ["/", h, h + "/Desktop", h + "/Downloads", h + "/Documents", "/tmp",
                                  "/private/tmp", "/var", "/Users", "/Volumes"]
        if exact.contains(path) { return true }
        let prefixes = [h + "/Library", "/Applications", "/System", "/Library", "/usr", "/bin", "/sbin", "/private/etc"]
        return prefixes.contains { AdapterSupport.path(path, isInside: $0) }
    }

    static let projectMarkerFiles = ["Package.swift", "package.json", "Cargo.toml", "go.mod", "pyproject.toml"]

    /// Walk up from a file or directory to the enclosing git repository root; failing that, the
    /// nearest directory containing a project marker (`Package.swift`, `package.json`, `Cargo.toml`,
    /// `go.mod`, `pyproject.toml`, `*.xcodeproj`). Nil for home, `/` and system directories.
    static func projectRoot(forPath raw: String) -> String? {
        guard let path = normalizePath(raw), ProtectedLocations.canProbe(path) else { return nil }
        let fm = FileManager.default
        var cur = isDirectory(path) ? path : parent(of: path)
        var marker: String?
        for _ in 0..<30 {
            if isIgnoredRoot(cur) { break }
            if fm.fileExists(atPath: cur + "/.git") { return cur }
            if marker == nil, hasProjectMarker(in: cur) { marker = cur }
            let up = parent(of: cur)
            if up == cur { break }
            cur = up
        }
        return marker
    }

    static func hasProjectMarker(in dir: String) -> Bool {
        guard ProtectedLocations.canProbe(dir) else { return false }
        let fm = FileManager.default
        if projectMarkerFiles.contains(where: { fm.fileExists(atPath: dir + "/" + $0) }) { return true }
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return false }
        return items.contains { $0.hasSuffix(".xcodeproj") }
    }

    /// Existing regular files referenced by window `documentPath`s, unique and in window order.
    static func documentFiles(from windows: [CapturedWindow], limit: Int = 25) -> [String] {
        let paths = windows.sorted { $0.windowIndex < $1.windowIndex }
            .compactMap { $0.documentPath.flatMap(normalizePath) }
            .filter(isRegularFile)
        return Array(unique(paths).prefix(limit))
    }

    // MARK: Planned actions

    static func plannedActions(for resource: AppResource, openVerb: String, paths: [String]) -> [String] {
        let app = resource.appName
        if paths.isEmpty { return ["Launch \(app)"] }
        return paths.map { "\(openVerb) \(KinetiPaths.abbreviate($0)) in \(app)" }
    }

    // MARK: Applications

    static func appURL(forBundleID bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    static func isRunning(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    static func hide(bundleID: String) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) { _ = app.hide() }
    }

    static func makeConfiguration(hides: Bool, newInstance: Bool = false,
                                  arguments: [String]? = nil) -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.hides = hides
        if newInstance { config.createsNewApplicationInstance = true }
        if let arguments { config.arguments = arguments }
        return config
    }

    /// Launch an app without opening anything. Returns an error description on failure.
    static func launch(appAt appURL: URL, hides: Bool) async -> String? {
        let result = await withDeadline(15) { () -> String? in
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                NSWorkspace.shared.openApplication(at: appURL, configuration: makeConfiguration(hides: hides)) { _, error in
                    cont.resume(returning: error?.localizedDescription)
                }
            }
        }
        guard let result else { return "launch timed out" }
        return result
    }

    /// Open `urls` with the app at `appURL`. Returns an error description on failure, nil on success.
    static func open(_ urls: [URL], withApplicationAt appURL: URL, hides: Bool, newInstance: Bool = false,
                     arguments: [String]? = nil, timeout: TimeInterval = 15) async -> String? {
        let result = await withDeadline(timeout) { () -> String? in
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                let config = makeConfiguration(hides: hides, newInstance: newInstance, arguments: arguments)
                if urls.isEmpty {
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                        cont.resume(returning: error?.localizedDescription)
                    }
                } else {
                    NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config) { _, error in
                        cont.resume(returning: error?.localizedDescription)
                    }
                }
            }
        }
        guard let result else { return "timed out" }
        return result
    }

    // MARK: Restore pipeline

    /// One thing to reopen: `urls` are handed to the app in a single call.
    struct OpenTarget: Sendable {
        var label: String
        var urls: [URL]
        var newInstance = false
        var arguments: [String]?
        /// Overrides `label` per URL in reports (browser tabs).
        var labels: [String]?
        /// For targets without URLs (launch-with-arguments): a path that must exist.
        var mustExist: String?

        init(label: String, urls: [URL], newInstance: Bool = false, arguments: [String]? = nil,
             labels: [String]? = nil, mustExist: String? = nil) {
            self.label = label; self.urls = urls; self.newInstance = newInstance
            self.arguments = arguments; self.labels = labels; self.mustExist = mustExist
        }

        var reportLabels: [String] { labels ?? [label] }
    }

    /// Launch the app if needed and open every target with it.
    static func restore(resource: AppResource, adapterID: String, options: RestoreOptions,
                        targets: [OpenTarget]) async -> AppRestoreResult {
        func result(_ outcome: AppRestoreOutcome, restored: [String] = [], failed: [String] = [],
                    message: String? = nil) -> AppRestoreResult {
            AppRestoreResult(id: resource.id, bundleID: resource.bundleID, appName: resource.appName,
                             adapterID: adapterID, outcome: outcome, restoredItems: restored,
                             failedItems: failed, message: message)
        }
        guard let appURL = appURL(forBundleID: resource.bundleID) else {
            return result(.notInstalled, message: "\(resource.appName) is not installed")
        }
        let wasRunning = isRunning(bundleID: resource.bundleID)
        if !wasRunning && (!options.launchMissingApps || !resource.launchIfNeeded) {
            return result(.skipped, message: "\(resource.appName) is not running and launching is disabled")
        }
        if !options.openResources || targets.isEmpty {
            if wasRunning { return result(.alreadyRunning) }
            if let error = await launch(appAt: appURL, hides: resource.hideAfterLaunch) {
                return result(.failed, message: "Could not launch \(resource.appName): \(error)")
            }
            return result(.launched)
        }

        var restored: [String] = []
        var failed: [String] = []
        for target in targets {
            if target.urls.isEmpty {
                // Launch-with-arguments target (e.g. a new terminal instance in a directory).
                if let path = target.mustExist, !exists(path) {
                    failed.append("\(target.label) — no longer exists")
                    continue
                }
                if let error = await open([], withApplicationAt: appURL, hides: resource.hideAfterLaunch,
                                          newInstance: target.newInstance, arguments: target.arguments) {
                    failed.append("\(target.label) — \(error)")
                } else {
                    restored.append(target.label)
                }
                continue
            }
            let existing = target.urls.filter { !$0.isFileURL || exists($0.path) }
            if existing.count != target.urls.count {
                let missing = target.urls.filter { $0.isFileURL && !exists($0.path) }
                failed += missing.map { "\(KinetiPaths.abbreviate($0.path)) — no longer exists" }
            }
            if existing.isEmpty { continue }
            let error = await open(existing, withApplicationAt: appURL, hides: resource.hideAfterLaunch,
                                   newInstance: target.newInstance, arguments: target.arguments)
            let labels = target.labels ?? (existing.count == target.urls.count ? [target.label] : [])
            if let error {
                failed += (labels.isEmpty ? [target.label] : labels).map { "\($0) — \(error)" }
            } else {
                restored += labels.isEmpty ? [target.label] : labels
            }
        }
        if failed.isEmpty { return result(.resourcesOpened, restored: restored) }
        return result(restored.isEmpty ? .failed : .partiallyRestored, restored: restored, failed: failed)
    }

    // MARK: Deadlines

    private final class OnceGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
        func resume(_ value: T?) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }

    /// Run `operation`, giving up (nil) after `seconds`. The operation keeps running detached
    /// if it ignores cancellation, but the caller is never blocked longer than `seconds`.
    static func withDeadline<T: Sendable>(_ seconds: TimeInterval,
                                          _ operation: @escaping @Sendable () async -> T) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let gate = OnceGate(cont)
            let work = Task { gate.resume(await operation()) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                gate.resume(nil)
                work.cancel()
            }
        }
    }

    // MARK: Subprocesses

    struct ProcessOutput: Sendable {
        var status: Int32
        var stdout: String
        var timedOut: Bool
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    /// Blocking, bounded subprocess run: the child is terminated (then killed) on timeout.
    /// stdin is /dev/null, stderr is discarded. Returns nil if the process could not start.
    static func runProcessSync(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> ProcessOutput? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }

        let box = DataBox()
        let readerDone = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(reader.readDataToEndOfFile())
            readerDone.signal()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + max(0.05, timeout)) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 0.2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
        }
        _ = readerDone.wait(timeout: .now() + 0.5)
        let text = String(decoding: box.get(), as: UTF8.self)
        return ProcessOutput(status: timedOut ? -1 : process.terminationStatus, stdout: text, timedOut: timedOut)
    }

    static func runProcess(_ executable: String, _ arguments: [String], timeout: TimeInterval) async -> ProcessOutput? {
        await withCheckedContinuation { (cont: CheckedContinuation<ProcessOutput?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runProcessSync(executable, arguments, timeout: timeout))
            }
        }
    }

    /// Run AppleScript through `/usr/bin/osascript`, bounded by `timeout`. Nil on timeout, error
    /// (including "not authorized to send Apple events") or launch failure. Never prompts forever.
    static func runOSAScript(_ script: String, timeout: TimeInterval) async -> String? {
        guard let out = await runProcess("/usr/bin/osascript", ["-e", script], timeout: timeout),
              !out.timedOut, out.status == 0 else { return nil }
        return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Run `git` bounded; nil on failure. Used by project-root helpers that need git itself.
    static func runGit(_ arguments: [String], in directory: String, timeout: TimeInterval = 0.5) async -> String? {
        guard let out = await runProcess("/usr/bin/git", ["-C", directory] + arguments, timeout: timeout),
              !out.timedOut, out.status == 0 else { return nil }
        return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
