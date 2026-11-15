// kdesk — thin command-line front end for KinetiDesk.app.
//
// Mutating commands go over the app's UNIX socket. Read-only commands try the socket first and,
// when the app is not running, fall back to opening the SQLite database read-only.
// Exit codes: 0 ok · 1 error · 2 app not running · 64 usage.
import Darwin
import Foundation
import KinetiModels
import KinetiServices

@main
struct KDeskCLI {
    static func main() {
        let cli = CLI(arguments: Array(CommandLine.arguments.dropFirst()))
        exit(cli.run())
    }
}

// MARK: - Output styling

struct Style {
    let enabled: Bool

    static func detect(fd: Int32) -> Style {
        let noColor = ProcessInfo.processInfo.environment["NO_COLOR"].map { !$0.isEmpty } ?? false
        return Style(enabled: isatty(fd) != 0 && !noColor)
    }

    private func wrap(_ s: String, _ code: String) -> String { enabled ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
    func bold(_ s: String) -> String { wrap(s, "1") }
    func dim(_ s: String) -> String { wrap(s, "2") }
    func red(_ s: String) -> String { wrap(s, "31") }
    func green(_ s: String) -> String { wrap(s, "32") }
    func yellow(_ s: String) -> String { wrap(s, "33") }
}

enum Exit {
    static let ok: Int32 = 0
    static let error: Int32 = 1
    static let notRunning: Int32 = 2
    static let usage: Int32 = 64
}

// MARK: - Formatting helpers

enum Format {
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let delta = now.timeIntervalSince(date)
        let future = delta < 0
        let s = Int(abs(delta))
        let text: String
        switch s {
        case ..<45: return future ? "in a moment" : "just now"
        case ..<3_600: text = "\(max(1, (s + 30) / 60))m"
        case ..<86_400: text = "\((s + 1_800) / 3_600)h"
        case ..<(86_400 * 60): text = "\((s + 43_200) / 86_400)d"
        default: text = "\(s / (86_400 * 30))mo"
        }
        return future ? "in \(text)" : "\(text) ago"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        if s < 3_600 { return "\(s / 60)m" }
        return "\(s / 3_600)h \((s % 3_600) / 60)m"
    }

    static func clip(_ s: String, _ width: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
        return flat.count > width ? String(flat.prefix(width - 1)) + "…" : flat
    }

    static func pad(_ s: String, _ width: Int) -> String { s + String(repeating: " ", count: max(0, width - s.count)) }

    /// Aligned columns with a dim header; `maxWidth` clips any cell.
    static func table(_ headers: [String], _ rows: [[String]], style: Style, maxWidth: Int = 48) -> [String] {
        let cells = rows.map { $0.map { clip($0, maxWidth) } }
        let widths = headers.indices.map { i in
            max(headers[i].count, cells.map { $0[i].count }.max() ?? 0)
        }
        let header = headers.indices.map { pad(headers[$0], widths[$0]) }.joined(separator: "  ")
        var out = [style.dim(header.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))]
        for row in cells {
            let line = headers.indices.map { pad(row[$0], widths[$0]) }.joined(separator: "  ")
            out.append(line.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        return out
    }

    static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder.kineti
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

// MARK: - CLI

struct CLI {
    let args: [String]
    let json: Bool
    let out: Style
    let err: Style
    let client: any IPCClienting

    private static let usageText = """
    kdesk — control KinetiDesk from the terminal

    USAGE
      kdesk <command> [arguments] [--json]

    PROFILES
      profile list                    List saved workspace profiles
      profile capture <name>          Capture the current desktop as a profile
      profile restore <name>          Restore a profile (windows, apps, folders)
      profile delete <name>           Delete a profile (exact name)
      profile export <name> [file]    Write a portable JSON profile (stdout when no file)

    CONTEXT
      context last                    Show the most recent context snapshot
      snapshots [n]                   List the last n snapshots (default 10)
      resume                          Restore the latest snapshot
      note "<text>"                   Save a snapshot with a sticky note
      search <query>                  Full-text search across history

    CONTROL
      pause [minutes]                 Pause tracking (indefinitely without minutes)
      unpause                         Resume tracking
      status                          Show app status

    OPTIONS
      --json        Machine-readable output
      --no-color    Disable ANSI colour (also honours NO_COLOR)
      --version     Print the version
      -h, --help    Show this help

    EXIT CODES
      0 ok · 1 error · 2 KinetiDesk.app not running · 64 usage error
    """

    init(arguments: [String], client: (any IPCClienting)? = nil) {
        var rest = arguments
        var wantsJSON = false, noColor = false
        rest.removeAll { arg in
            if arg == "--json" { wantsJSON = true; return true }
            if arg == "--no-color" { noColor = true; return true }
            return false
        }
        args = rest
        json = wantsJSON
        let detectedOut = Style.detect(fd: STDOUT_FILENO), detectedErr = Style.detect(fd: STDERR_FILENO)
        out = noColor ? Style(enabled: false) : detectedOut
        err = noColor ? Style(enabled: false) : detectedErr
        self.client = client ?? IPCClient()
    }

    // MARK: Plumbing

    private func say(_ s: String = "") { print(s) }

    private func warn(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }

    private func fail(_ message: String, code: Int32 = Exit.error) -> Int32 {
        warn(err.red("kdesk: ") + message)
        return code
    }

    private func usageError(_ message: String) -> Int32 {
        warn(err.red("kdesk: ") + message)
        warn(err.dim("Run `kdesk help` for usage."))
        return Exit.usage
    }

    private enum Outcome {
        case response(IPCResponse)
        case notRunning
        case failed(String)
    }

    private func request(_ command: IPCCommand, argument: String? = nil, timeout: TimeInterval) -> Outcome {
        do {
            return .response(try client.send(IPCRequest(command: command, argument: argument), timeout: timeout))
        } catch IPCError.appNotRunning {
            return .notRunning
        } catch {
            return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Mutating command: IPC only.
    private func mutate(_ command: IPCCommand, argument: String? = nil, timeout: TimeInterval = 10,
                        render: (IPCResponse) -> Void) -> Int32 {
        switch request(command, argument: argument, timeout: timeout) {
        case .notRunning: return fail("KinetiDesk.app is not running — open it, then retry", code: Exit.notRunning)
        case .failed(let m): return fail(m)
        case .response(let r):
            guard r.ok else { return fail(r.message) }
            if json { say(Format.json(r)) } else { render(r) }
            return Exit.ok
        }
    }

    private func openDatabase() throws -> ContextDatabase {
        try ContextDatabase(url: KinetiPaths.database, readOnly: true)
    }

    /// Read-only command: IPC first, then the database opened read-only.
    private func read(_ command: IPCCommand, argument: String? = nil, timeout: TimeInterval = 10,
                      fallback: (ContextDatabase) throws -> IPCResponse, render: (IPCResponse) -> Void) -> Int32 {
        let response: IPCResponse
        switch request(command, argument: argument, timeout: timeout) {
        case .failed(let m): return fail(m)
        case .response(let r): response = r
        case .notRunning:
            do {
                let db = try openDatabase()
                warn(err.dim("KinetiDesk.app is not running — reading the database directly (read-only)."))
                response = try fallback(db)
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return fail("KinetiDesk.app is not running and its database is unavailable: \(reason)")
            }
        }
        guard response.ok else { return fail(response.message) }
        if json { say(Format.json(response)) } else { render(response) }
        return Exit.ok
    }

    private func synthetic(_ build: (inout IPCResponse) -> Void) -> IPCResponse {
        var r = IPCResponse(requestID: UUID(), ok: true, message: "")
        build(&r)
        return r
    }

    // MARK: Dispatch

    func run() -> Int32 {
        guard let first = args.first else { say(Self.usageText); return Exit.usage }
        let rest = Array(args.dropFirst())
        switch first {
        case "help", "--help", "-h": say(Self.usageText); return Exit.ok
        case "--version", "-V", "version": say("kdesk \(KinetiDeskInfo.version)"); return Exit.ok
        case "profile": return profile(rest)
        case "context":
            guard rest.first == "last" else { return usageError("usage: kdesk context last") }
            return contextLast()
        case "snapshots": return snapshots(rest)
        case "resume":
            return mutate(.resume, timeout: 90) { r in
                if let report = r.report { renderReport(report) } else { say(r.message.isEmpty ? "Resumed." : r.message) }
            }
        case "pause":
            var minutes: String?
            if let m = rest.first {
                guard let n = Int(m), n > 0 else { return usageError("pause expects a positive number of minutes") }
                minutes = String(n)
            }
            return mutate(.pause, argument: minutes) { r in say(r.message.isEmpty ? "Tracking paused." : r.message) }
        case "unpause":
            return mutate(.unpause) { r in say(r.message.isEmpty ? "Tracking resumed." : r.message) }
        case "note":
            let text = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return usageError("usage: kdesk note \"<text>\"") }
            return mutate(.note, argument: text) { r in say(r.message.isEmpty ? "Note saved." : r.message) }
        case "status": return status()
        case "search":
            let query = rest.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return usageError("usage: kdesk search <query>") }
            return search(query)
        default:
            return usageError("unknown command “\(first)”")
        }
    }

    // MARK: Profiles

    private func profile(_ rest: [String]) -> Int32 {
        guard let sub = rest.first else { return usageError("usage: kdesk profile <list|capture|restore|delete|export>") }
        let name = rest.dropFirst().first
        switch sub {
        case "list":
            return read(.profileList, fallback: { db in
                synthetic { $0.profiles = (try? db.allProfiles().map(\.summary)) ?? [] }
            }, render: { r in renderProfiles(r.profiles ?? []) })
        case "capture":
            guard let name else { return usageError("usage: kdesk profile capture <name>") }
            return mutate(.profileCapture, argument: name) { r in
                say(r.message.isEmpty ? "Captured profile “\(name)”." : r.message)
            }
        case "restore":
            guard let name else { return usageError("usage: kdesk profile restore <name>") }
            return mutate(.profileRestore, argument: name, timeout: 90) { r in
                if let report = r.report { renderReport(report) } else { say(r.message) }
            }
        case "delete", "rm":
            guard let name = rest.count > 1 ? rest.dropFirst().joined(separator: " ") : nil else {
                return usageError("usage: kdesk profile delete <exact name>")
            }
            return mutate(.profileDelete, argument: name) { r in say(r.message) }
        case "export":
            guard let name else { return usageError("usage: kdesk profile export <name> [file]") }
            return exportProfile(named: name, to: rest.count > 2 ? rest[2] : nil)
        default:
            return usageError("unknown profile command “\(sub)”")
        }
    }

    /// There is no IPC command that returns a whole profile, so export reads the database
    /// directly (read-only, which is safe while the app is running thanks to WAL).
    private func exportProfile(named name: String, to file: String?) -> Int32 {
        do {
            let db = try openDatabase()
            guard let profile = try db.profile(named: name) else {
                return fail("no profile named “\(name)” (matching is case-insensitive; a unique prefix works)")
            }
            let data = try ProfileExporter().export(profile)
            if let file {
                let url = URL(fileURLWithPath: KinetiPaths.expand(file))
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                warn(err.dim("Wrote \(profile.name) to \(url.path)"))
            } else {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
            return Exit.ok
        } catch {
            return fail((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private func renderProfiles(_ profiles: [ProfileSummary]) {
        guard !profiles.isEmpty else { say(out.dim("No profiles yet. Create one with `kdesk profile capture <name>`.")); return }
        let rows = profiles.sorted { $0.name.lowercased() < $1.name.lowercased() }.map { p in
            [p.name, String(p.appCount), String(p.windowCount), p.projectName ?? "—",
             Format.relative(p.updatedAt), p.lastRestoredAt.map { Format.relative($0) } ?? "never"]
        }
        Format.table(["NAME", "APPS", "WINDOWS", "PROJECT", "UPDATED", "LAST RESTORED"], rows, style: out).forEach { say($0) }
    }

    private func renderReport(_ r: RestorationReport) {
        say(out.bold(r.headline) + out.dim("  (\(Format.duration(r.duration)))"))
        for app in r.appResults {
            let mark = app.outcome.isSuccess ? out.green("✓") : out.red("✗")
            let detail = app.message ?? (app.failedItems.first.map { "failed: \($0)" } ?? "")
            say("  \(mark) \(app.appName)  \(out.dim(app.outcome.label))" + (detail.isEmpty ? "" : "  \(out.dim(detail))"))
        }
        let counts = r.windowOutcomeCounts.map { "\($0.1) \($0.0.label.lowercased())" }
        if !counts.isEmpty { say(out.dim("  Windows: " + counts.joined(separator: ", "))) }
        for note in r.notes { say(out.dim("  • \(note)")) }
        if let sticky = r.stickyNote, !sticky.isEmpty { say("  " + out.yellow("Note: ") + sticky) }
    }

    // MARK: Context & snapshots

    private func contextLast() -> Int32 {
        read(.contextLast, fallback: { db in
            synthetic { $0.snapshot = try? db.latestSnapshot(); $0.message = $0.snapshot == nil ? "No snapshots yet" : "" }
        }, render: { r in
            guard let s = r.snapshot else { say(out.dim(r.message.isEmpty ? "No snapshots yet." : r.message)); return }
            say(out.bold(s.label) + out.dim("  \(Format.relative(s.capturedAt)) · \(s.trigger.label)"))
            if let p = s.projectName {
                let pct = s.projectConfidence.map { " (\(Int(($0 * 100).rounded()))%)" } ?? ""
                say("Project   \(p)\(pct)")
            }
            if let note = s.stickyNote, !note.isEmpty { say("Note      " + out.yellow(note)) }
            say("Apps      " + (s.apps.isEmpty ? "—" : s.apps.map(\.appName).joined(separator: ", ")))
            say("Windows   \(s.windows.count)")
            let paths = s.allPaths.prefix(8).map { KinetiPaths.abbreviate($0) }
            if !paths.isEmpty { say("Paths     " + paths.joined(separator: "\n          ")) }
            let tabs = s.allTabs.count
            if tabs > 0 { say("Tabs      \(tabs)") }
            if !s.evidence.isEmpty {
                say(out.dim("Evidence"))
                for e in s.evidence { say(out.dim("  +\(Int((e.contribution * 100).rounded()))%  \(e.detail)")) }
            }
        })
    }

    private func snapshots(_ rest: [String]) -> Int32 {
        var limit = 10
        if let raw = rest.first {
            guard let n = Int(raw), n > 0 else { return usageError("snapshots expects a positive number") }
            limit = n
        }
        return read(.snapshotList, argument: String(limit), fallback: { db in
            synthetic { $0.snapshots = (try? db.recentSnapshots(limit: limit).map(\.summary)) ?? [] }
        }, render: { r in
            let list = Array((r.snapshots ?? []).prefix(limit))
            guard !list.isEmpty else { say(out.dim("No snapshots yet.")); return }
            let rows = list.map { s in
                [String(s.id.uuidString.prefix(8)).lowercased(), Format.relative(s.capturedAt), s.trigger.label,
                 s.projectName ?? "—", s.stickyNote.flatMap { $0.isEmpty ? nil : "“\($0)”" } ?? s.label]
            }
            Format.table(["ID", "WHEN", "TRIGGER", "PROJECT", "LABEL"], rows, style: out, maxWidth: 56).forEach { say($0) }
        })
    }

    // MARK: Status & search

    private func status() -> Int32 {
        read(.status, fallback: { db in
            synthetic {
                $0.message = "offline"
                $0.snapshot = try? db.latestSnapshot()
            }
        }, render: { r in
            guard let s = r.status else {
                say(out.yellow("KinetiDesk.app is not running."))
                if let last = r.snapshot {
                    say("Last snapshot  \(last.label) \(out.dim("(" + Format.relative(last.capturedAt) + ")"))")
                }
                say(out.dim("Database       \(KinetiPaths.abbreviate(KinetiPaths.database.path))"))
                return
            }
            say(out.bold("KinetiDesk \(s.version)") + "  " + out.green("running"))
            let tracking = !s.trackingEnabled ? out.red("off") : (s.paused ? out.yellow("paused") : out.green("on"))
            say("Tracking       \(tracking)" + (s.pausedUntil.map { out.dim("  until \($0.formatted(date: .omitted, time: .shortened))") } ?? ""))
            say("Accessibility  " + (s.accessibilityTrusted ? out.green("granted") : out.red("not granted")))
            if let p = s.currentProject {
                let pct = s.currentConfidence.map { " (\(Int(($0 * 100).rounded()))%)" } ?? ""
                say("Project        \(p)\(pct)")
            }
            if let app = s.frontmostApp { say("Frontmost      \(app)") }
        })
    }

    private func search(_ query: String) -> Int32 {
        // No IPC command exists for search; the read-only database works while the app runs too.
        do {
            let hits = try openDatabase().search(query, limit: 25)
            if json { say(Format.json(hits)); return Exit.ok }
            guard !hits.isEmpty else { say(out.dim("No matches for “\(query)”.")); return Exit.ok }
            for hit in hits {
                let project = hit.projectName.map { "  [\($0)]" } ?? ""
                say(out.bold(Format.clip(hit.title, 70)) + out.dim("  \(hit.kind.rawValue) · \(Format.relative(hit.date))\(project)"))
                say("  " + highlight(Format.clip(hit.snippet, 160)))
            }
            return Exit.ok
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return fail("cannot search: \(reason)")
        }
    }

    /// Turn FTS «match» markers into bold yellow when colour is on (kept as «…» otherwise).
    private func highlight(_ snippet: String) -> String {
        guard out.enabled else { return snippet }
        return snippet.replacingOccurrences(of: "«", with: "\u{1B}[1;33m").replacingOccurrences(of: "»", with: "\u{1B}[0m")
    }
}
