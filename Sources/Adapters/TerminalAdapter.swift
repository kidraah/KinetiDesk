// Terminal emulators: discover shell working directories via libproc (no Accessibility, no
// AppleScript), merge with the optional shell hook, reopen directories on restore.
import Darwin
import Foundation
import KinetiModels

// MARK: - libproc helpers

/// Thin, allocation-light wrappers over `proc_listchildpids` / `proc_pidinfo`.
enum ProcessTree {
    static let shellNames: Set<String> = ["zsh", "bash", "fish", "sh", "nu", "dash", "ksh", "tcsh", "csh"]

    struct Shell: Sendable, Hashable {
        var pid: Int32
        var name: String
    }

    static func childPIDs(of pid: Int32) -> [Int32] {
        let capacity = 1024
        var buffer = [Int32](repeating: 0, count: capacity)
        let count = buffer.withUnsafeMutableBytes { raw in
            proc_listchildpids(pid, raw.baseAddress, Int32(raw.count))
        }
        guard count > 0 else { return [] }
        return Array(buffer.prefix(min(Int(count), capacity))).filter { $0 > 0 }
    }

    static func name(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        var s = String(decoding: buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if s.hasPrefix("-") { s.removeFirst() }
        return s
    }

    static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    /// Current working directory of a process (`pvi_cdir`), or nil if unreadable.
    static func currentDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) { tuplePtr in
            tuplePtr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// Shell processes below `root` (breadth-first, bounded). Does not descend below a shell.
    static func shellDescendants(of root: Int32, maxDepth: Int = 6, maxNodes: Int = 400) -> [Shell] {
        var shells: [Shell] = []
        var frontier = [root]
        var visited = Set<Int32>([root])
        var depth = 0
        while !frontier.isEmpty, depth < maxDepth, visited.count < maxNodes {
            var next: [Int32] = []
            for pid in frontier {
                for child in childPIDs(of: pid) where visited.insert(child).inserted {
                    if let n = name(of: child), shellNames.contains(n) {
                        shells.append(Shell(pid: child, name: n))
                    } else {
                        next.append(child)
                    }
                }
            }
            frontier = next
            depth += 1
        }
        return shells
    }

    /// True when `ancestor` appears in the parent chain of `pid` (bounded).
    static func isDescendant(_ pid: Int32, of ancestor: Int32, maxHops: Int = 12) -> Bool {
        var cur = pid
        for _ in 0..<maxHops {
            guard let p = parentPID(of: cur), p > 1 else { return false }
            if p == ancestor { return true }
            cur = p
        }
        return false
    }
}

// MARK: - Adapter

public struct TerminalAdapter: AppAdapter {
    public let id = "terminal"
    public let displayName = "Terminals"
    public let supportedBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
    ]
    public let capabilities: RestoreCapabilitySet = [.launch, .geometry, .cwd]

    private let hooks: ShellHookGenerator

    public init() {
        self.hooks = ShellHookGenerator()
    }

    init(hooks: ShellHookGenerator) {
        self.hooks = hooks
    }

    /// A shell's directory with the time its hook last reported it (nil = discovered via libproc only).
    struct ShellDirectory: Sendable, Hashable {
        var pid: Int32
        var path: String
        var reportedAt: Date?
    }

    /// Working directories of all shells under the terminal process, merged with hook reports.
    /// Deduplicated by path, `/` dropped, non-existent directories dropped.
    func discoverDirectories(terminalPID: Int32) -> [ShellDirectory] {
        let reports = hooks.reportEntries()
        let reportByPID = Dictionary(reports.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })

        let shellPIDs = ProcessTree.shellDescendants(of: terminalPID).map(\.pid).sorted()
        var found: [ShellDirectory] = []
        // Shells libproc found: the live process cwd is authoritative, the hook is the fallback.
        for pid in shellPIDs {
            let report = reportByPID[pid]
            guard let raw = ProcessTree.currentDirectory(of: pid) ?? report?.path,
                  let path = AdapterSupport.normalizePath(raw) else { continue }
            found.append(ShellDirectory(pid: pid, path: path, reportedAt: report?.modified))
        }
        // Hook-reported shells that libproc did not surface (e.g. wrapped by tmux or a login helper)
        // but that still descend from this terminal.
        for r in reports where !shellPIDs.contains(r.pid) && ProcessTree.isDescendant(r.pid, of: terminalPID) {
            guard let path = AdapterSupport.normalizePath(r.path) else { continue }
            found.append(ShellDirectory(pid: r.pid, path: path, reportedAt: r.modified))
        }
        return Self.cleaned(found)
    }

    /// Drop `/` and missing directories, dedupe by path keeping the freshest report.
    static func cleaned(_ dirs: [ShellDirectory], requireExisting: Bool = true) -> [ShellDirectory] {
        var order: [String] = []
        var byPath: [String: ShellDirectory] = [:]
        for d in dirs where d.path != "/" && (!requireExisting || AdapterSupport.isDirectory(d.path)) {
            if let existing = byPath[d.path] {
                if (d.reportedAt ?? .distantPast) > (existing.reportedAt ?? .distantPast) { byPath[d.path] = d }
            } else {
                byPath[d.path] = d
                order.append(d.path)
            }
        }
        return order.compactMap { byPath[$0] }
    }

    /// Pick the directory that best matches the focused window: basename or path in the title, else
    /// the most recently reported hook directory, else the first.
    static func pickLive(from dirs: [ShellDirectory], windowTitle: String?) -> String? {
        guard !dirs.isEmpty else { return nil }
        if let title = windowTitle?.lowercased(), !title.isEmpty {
            let byLength = dirs.sorted { $0.path.count > $1.path.count } // longer = more specific
            for d in byLength {
                let base = (d.path as NSString).lastPathComponent.lowercased()
                if title.contains(KinetiPaths.abbreviate(d.path).lowercased()) || title.contains(d.path.lowercased())
                    || (base.count >= 2 && title.contains(base)) {
                    return d.path
                }
            }
        }
        if let recent = dirs.filter({ $0.reportedAt != nil }).max(by: { $0.reportedAt! < $1.reportedAt! }) {
            return recent.path
        }
        return dirs.first?.path
    }

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        guard !options.privacy.isExcluded(bundleID: app.bundleID) else {
            return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id,
                               capabilities: [.launch, .geometry])
        }
        let dirs = discoverDirectories(terminalPID: app.pid).map(\.path)
        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !dirs.isEmpty { caps.insert(.cwd) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, terminalDirectories: dirs,
                           capabilities: caps)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        guard !options.privacy.isExcluded(bundleID: app.bundleID) else { return .empty }
        let dirs = discoverDirectories(terminalPID: app.pid)
        let title = options.privacy.allowsTitle(for: app.bundleID) ? focusedWindow?.title : nil
        return LiveAppContext(workingDirectory: Self.pickLive(from: dirs, windowTitle: title))
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        if resource.terminalDirectories.isEmpty { return ["Launch \(resource.appName)"] }
        return resource.terminalDirectories.map { "Open \(resource.appName) in \(KinetiPaths.abbreviate($0))" }
    }

    /// How a terminal is told to open a directory.
    enum OpenStyle: Equatable {
        /// `open -a <App> <dir>` semantics: hand the folder to the app.
        case folder
        /// `open -na <App> --args <flag><dir>`: a new instance started in that directory.
        case newInstance(flag: String)
    }

    static func openStyle(forBundleID bundleID: String) -> OpenStyle {
        switch bundleID {
        case "com.mitchellh.ghostty": .newInstance(flag: "--working-directory=")
        case "net.kovidgoyal.kitty": .newInstance(flag: "--directory=")
        default: .folder // Terminal, iTerm2, Warp accept a folder via "open -a"
        }
    }

    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        let style = Self.openStyle(forBundleID: resource.bundleID)
        let targets: [AdapterSupport.OpenTarget] = resource.terminalDirectories
            .compactMap(AdapterSupport.normalizePath)
            .filter { $0 != "/" }
            .map { dir in
                let label = KinetiPaths.abbreviate(dir)
                switch style {
                case .folder:
                    return AdapterSupport.OpenTarget(label: label, urls: [URL(fileURLWithPath: dir, isDirectory: true)])
                case .newInstance(let flag):
                    return AdapterSupport.OpenTarget(label: label, urls: [], newInstance: true,
                                                     arguments: [flag + dir], mustExist: dir)
                }
            }
        return await AdapterSupport.restore(resource: resource, adapterID: id, options: options, targets: targets)
    }
}
