// KinetiServices — SQLite-backed ContextStore (WAL, FTS5, 0600).
//
// Layout (schema v1, tracked with `PRAGMA user_version`):
//   profiles / snapshots / sessions / projects / reports   JSON blob + indexed columns
//   events                                                 real columns (+ index on start_at)
//   settings                                               key/value
//   search_index (FTS5) + search_map                       full-text index kept in sync on every write
//
// Every access goes through one internal lock (on top of SQLITE_OPEN_FULLMUTEX), and every
// statement uses bound parameters — user text never reaches SQL or FTS syntax unquoted.
import Foundation
import KinetiModels
import SQLite3

// MARK: - Errors

public enum ContextDatabaseError: Error, LocalizedError, Sendable, Equatable {
    case openFailed(String)
    case sqlite(code: Int32, message: String)
    case schemaTooNew(found: Int, supported: Int)
    case notInitialized
    case readOnly

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): "Could not open the KinetiDesk database: \(m)"
        case .sqlite(let code, let m): "Database error \(code): \(m)"
        case .schemaTooNew(let found, let supported):
            "The database was written by a newer KinetiDesk (schema \(found), this build supports \(supported))"
        case .notInitialized: "The KinetiDesk database has not been created yet"
        case .readOnly: "The database was opened read-only"
        }
    }
}

// MARK: - Thin SQLite wrapper (internal)

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private enum Bind {
    case text(String)
    case double(Double)
    case int(Int64)
    case blob(Data)
    case null

    static func text(_ s: String?) -> Bind { s.map(Bind.text) ?? .null }
    static func date(_ d: Date) -> Bind { .double(d.timeIntervalSince1970) }
}

private struct Row {
    let stmt: OpaquePointer

    func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }

    func text(_ i: Int32) -> String? {
        guard !isNull(i), let c = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: c)
    }

    func string(_ i: Int32) -> String { text(i) ?? "" }
    func double(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    func date(_ i: Int32) -> Date { Date(timeIntervalSince1970: double(i)) }

    func blob(_ i: Int32) -> Data {
        let n = Int(sqlite3_column_bytes(stmt, i))
        guard n > 0, let p = sqlite3_column_blob(stmt, i) else { return Data() }
        return Data(bytes: p, count: n)
    }
}

private final class SQLiteHandle {
    private(set) var db: OpaquePointer?
    private var depth = 0

    init(path: String, flags: Int32) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw ContextDatabaseError.openFailed(msg)
        }
        db = handle
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit { if let db { sqlite3_close_v2(db) } }

    func lastError() -> ContextDatabaseError {
        .sqlite(code: sqlite3_extended_errcode(db), message: db.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(db) }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(err)
            throw ContextDatabaseError.sqlite(code: rc, message: message)
        }
    }

    private func prepare(_ sql: String, _ binds: [Bind]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            let e = lastError()
            if let stmt { sqlite3_finalize(stmt) }
            throw e
        }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            let rc: Int32
            switch b {
            case .text(let s): rc = sqlite3_bind_text(stmt, idx, s, -1, sqliteTransient)
            case .double(let d): rc = sqlite3_bind_double(stmt, idx, d)
            case .int(let n): rc = sqlite3_bind_int64(stmt, idx, n)
            case .blob(let d):
                rc = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32($0.count), sqliteTransient) }
            case .null: rc = sqlite3_bind_null(stmt, idx)
            }
            if rc != SQLITE_OK {
                let e = lastError()
                sqlite3_finalize(stmt)
                throw e
            }
        }
        return stmt
    }

    /// Run a statement, returning the number of rows it changed.
    @discardableResult
    func run(_ sql: String, _ binds: [Bind] = []) throws -> Int {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
        guard rc == SQLITE_DONE else { throw lastError() }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ binds: [Bind] = [], _ map: (Row) throws -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(try map(Row(stmt: stmt))) }
            else if rc == SQLITE_DONE { break }
            else { throw lastError() }
        }
        return out
    }

    func scalarInt(_ sql: String, _ binds: [Bind] = []) throws -> Int64 {
        try query(sql, binds) { $0.int(0) }.first ?? 0
    }

    /// Nested calls join the outer transaction.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        if depth > 0 { return try body() }
        try exec("BEGIN IMMEDIATE")
        depth += 1
        defer { depth -= 1 }
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

// MARK: - Schema

private enum Schema {
    /// `migrations[n]` upgrades user_version n → n + 1.
    static let migrations: [[String]] = [
        [
            """
            CREATE TABLE profiles (
                id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, project TEXT,
                created_at REAL NOT NULL, updated_at REAL NOT NULL, json BLOB NOT NULL)
            """,
            "CREATE INDEX idx_profiles_name ON profiles(name COLLATE NOCASE)",
            """
            CREATE TABLE snapshots (
                id TEXT PRIMARY KEY NOT NULL, captured_at REAL NOT NULL, trigger_kind TEXT NOT NULL,
                label TEXT NOT NULL, project TEXT, note TEXT, json BLOB NOT NULL)
            """,
            "CREATE INDEX idx_snapshots_time ON snapshots(captured_at)",
            """
            CREATE TABLE events (
                id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, start_at REAL NOT NULL, end_at REAL NOT NULL,
                bundle_id TEXT NOT NULL, app_name TEXT NOT NULL, title TEXT, document_path TEXT,
                cwd TEXT, url TEXT, project TEXT)
            """,
            "CREATE INDEX idx_events_start ON events(start_at)",
            "CREATE INDEX idx_events_bundle ON events(bundle_id)",
            "CREATE INDEX idx_events_project ON events(project)",
            """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY NOT NULL, start_at REAL NOT NULL, end_at REAL NOT NULL, project TEXT,
                is_override INTEGER NOT NULL DEFAULT 0, json BLOB NOT NULL)
            """,
            "CREATE INDEX idx_sessions_start ON sessions(start_at)",
            """
            CREATE TABLE projects (
                name TEXT PRIMARY KEY NOT NULL, root_path TEXT, last_seen REAL NOT NULL, json BLOB NOT NULL)
            """,
            """
            CREATE TABLE reports (
                id TEXT PRIMARY KEY NOT NULL, started_at REAL NOT NULL, finished_at REAL NOT NULL,
                source_id TEXT NOT NULL, source_name TEXT NOT NULL, json BLOB NOT NULL)
            """,
            "CREATE INDEX idx_reports_started ON reports(started_at)",
            "CREATE TABLE settings (key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL)",
            """
            CREATE VIRTUAL TABLE search_index USING fts5(
                kind UNINDEXED, record_id UNINDEXED, date UNINDEXED, project UNINDEXED,
                title, body, tokenize = 'unicode61 remove_diacritics 2')
            """,
            """
            CREATE TABLE search_map (
                kind TEXT NOT NULL, record_id TEXT NOT NULL, fts_rowid INTEGER NOT NULL,
                PRIMARY KEY (kind, record_id)) WITHOUT ROWID
            """,
        ],
    ]

    static var currentVersion: Int { migrations.count }
}

// MARK: - FTS bookkeeping (internal)

private enum FTS {
    static func upsert(_ h: SQLiteHandle, kind: String, id: String, title: String, body: String,
                       date: Date, project: String?) throws {
        try remove(h, kind: kind, id: id)
        try h.run(
            "INSERT INTO search_index(kind, record_id, date, project, title, body) VALUES (?, ?, ?, ?, ?, ?)",
            [.text(kind), .text(id), .date(date), .text(project), .text(title), .text(body)])
        try h.run("INSERT OR REPLACE INTO search_map(kind, record_id, fts_rowid) VALUES (?, ?, ?)",
                  [.text(kind), .text(id), .int(h.lastInsertRowID)])
    }

    static func remove(_ h: SQLiteHandle, kind: String, id: String) throws {
        let rowids = try h.query("SELECT fts_rowid FROM search_map WHERE kind = ? AND record_id = ?",
                                 [.text(kind), .text(id)]) { $0.int(0) }
        for rowid in rowids { try h.run("DELETE FROM search_index WHERE rowid = ?", [.int(rowid)]) }
        if !rowids.isEmpty {
            try h.run("DELETE FROM search_map WHERE kind = ? AND record_id = ?", [.text(kind), .text(id)])
        }
    }

    /// Delete rows of `table` matching `condition` together with their index entries.
    /// `table` and `condition` are internal constants; user values travel in `binds`.
    @discardableResult
    static func deleteRows(_ h: SQLiteHandle, table: String, kind: String?, condition: String,
                           binds: [Bind]) throws -> Int {
        if let kind {
            let ids = "SELECT id FROM \(table) WHERE \(condition)"
            try h.run("DELETE FROM search_index WHERE rowid IN (SELECT fts_rowid FROM search_map WHERE kind = ? AND record_id IN (\(ids)))",
                      [.text(kind)] + binds)
            try h.run("DELETE FROM search_map WHERE kind = ? AND record_id IN (\(ids))", [.text(kind)] + binds)
        }
        return try h.run("DELETE FROM \(table) WHERE \(condition)", binds)
    }

    static func clear(_ h: SQLiteHandle, kinds: [String]) throws {
        for kind in kinds {
            try h.run("DELETE FROM search_index WHERE kind = ?", [.text(kind)])
            try h.run("DELETE FROM search_map WHERE kind = ?", [.text(kind)])
        }
    }

    /// Turn arbitrary user text into a safe FTS5 expression: every alphanumeric run becomes a
    /// quoted prefix term (`"foo"*`), terms are ANDed. Returns nil when nothing searchable remains.
    static func expression(for raw: String) -> String? {
        var terms: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { terms.append("\"\(current.prefix(64))\"*") }
            current = ""
        }
        for scalar in raw.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) { current.unicodeScalars.append(scalar) } else { flush() }
            if terms.count >= 12 { break }
        }
        flush()
        return terms.isEmpty ? nil : terms.prefix(12).joined(separator: " ")
    }
}

// MARK: - ContextDatabase

public final class ContextDatabase: ContextStore, @unchecked Sendable {
    public let databaseURL: URL
    private let readOnly: Bool
    private let lock = NSLock()
    private let handle: SQLiteHandle

    public init(url: URL = KinetiPaths.database, readOnly: Bool = false) throws {
        self.databaseURL = url
        self.readOnly = readOnly
        let path = url.path
        let fm = FileManager.default

        if readOnly {
            guard fm.fileExists(atPath: path) else { throw ContextDatabaseError.notInitialized }
            handle = try SQLiteHandle(path: path, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            let version = Int(try handle.scalarInt("PRAGMA user_version"))
            if version == 0 { throw ContextDatabaseError.notInitialized }
            if version > Schema.currentVersion {
                throw ContextDatabaseError.schemaTooNew(found: version, supported: Schema.currentVersion)
            }
            return
        }

        try KinetiPaths.ensureDirectory(url.deletingLastPathComponent())
        if !fm.fileExists(atPath: path) {
            // Create with 0600 from the start so there is no window where it is world-readable.
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try SQLiteHandle(path: path, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
        try Self.secure(url)
        try handle.exec("PRAGMA journal_mode = WAL")
        try handle.exec("PRAGMA synchronous = NORMAL")
        try handle.exec("PRAGMA foreign_keys = ON")
        try Self.migrate(handle)
        Self.secure(url, ignoringErrors: true)
    }

    // MARK: Setup helpers

    private static func secure(_ url: URL) throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func secure(_ url: URL, ignoringErrors: Bool) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: url.path + suffix) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path + suffix)
        }
    }

    private static func migrate(_ h: SQLiteHandle) throws {
        let current = Int(try h.scalarInt("PRAGMA user_version"))
        if current > Schema.currentVersion {
            throw ContextDatabaseError.schemaTooNew(found: current, supported: Schema.currentVersion)
        }
        for version in current..<Schema.currentVersion {
            try h.transaction {
                for sql in Schema.migrations[version] { try h.exec(sql) }
                try h.exec("PRAGMA user_version = \(version + 1)")
            }
        }
    }

    @discardableResult
    private func perform<T>(write: Bool = false, _ body: (SQLiteHandle) throws -> T) throws -> T {
        if write && readOnly { throw ContextDatabaseError.readOnly }
        lock.lock()
        defer { lock.unlock() }
        return try body(handle)
    }

    // MARK: JSON helpers

    private static func encode<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder.kineti.encode(value) }
    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        try JSONDecoder.kineti.decode(type, from: data)
    }

    private static func joined(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: Profiles

    public func saveProfile(_ profile: WorkspaceProfile) throws {
        let json = try Self.encode(profile)
        try perform(write: true) { h in
            try h.transaction {
                try h.run("""
                    INSERT INTO profiles(id, name, project, created_at, updated_at, json) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, project = excluded.project,
                        created_at = excluded.created_at, updated_at = excluded.updated_at, json = excluded.json
                    """,
                    [.text(profile.id.uuidString), .text(profile.name), .text(profile.projectName),
                     .date(profile.createdAt), .date(profile.updatedAt), .blob(json)])
                try FTS.upsert(h, kind: "profile", id: profile.id.uuidString, title: profile.name,
                               body: Self.joined([profile.name, profile.notes, profile.projectName]
                                                 + profile.apps.map(\.appName)),
                               date: profile.updatedAt, project: profile.projectName)
            }
        }
    }

    public func allProfiles() throws -> [WorkspaceProfile] {
        try perform { h in
            try h.query("SELECT json FROM profiles ORDER BY name COLLATE NOCASE, created_at") { r in
                try? Self.decode(WorkspaceProfile.self, r.blob(0))
            }.compactMap { $0 }
        }
    }

    public func profile(id: UUID) throws -> WorkspaceProfile? {
        try perform { h in
            try h.query("SELECT json FROM profiles WHERE id = ?", [.text(id.uuidString)]) { r in
                try Self.decode(WorkspaceProfile.self, r.blob(0))
            }.first
        }
    }

    public func profile(named name: String) throws -> WorkspaceProfile? {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let candidates = try perform { h in
            try h.query("SELECT id, name, updated_at FROM profiles") { ($0.string(0), $0.string(1), $0.double(2)) }
        }
        let exact = candidates.filter { $0.1.lowercased() == needle }.sorted { $0.2 > $1.2 }
        if let hit = exact.first, let id = UUID(uuidString: hit.0) { return try profile(id: id) }
        let prefixed = candidates.filter { $0.1.lowercased().hasPrefix(needle) }
        if prefixed.count == 1, let id = UUID(uuidString: prefixed[0].0) { return try profile(id: id) }
        return nil
    }

    public func deleteProfile(id: UUID) throws {
        try perform(write: true) { h in
            try h.transaction {
                try FTS.remove(h, kind: "profile", id: id.uuidString)
                try h.run("DELETE FROM profiles WHERE id = ?", [.text(id.uuidString)])
            }
        }
    }

    // MARK: Snapshots

    private func writeSnapshot(_ h: SQLiteHandle, _ s: ContextSnapshot) throws {
        let json = try Self.encode(s)
        try h.run("""
            INSERT OR REPLACE INTO snapshots(id, captured_at, trigger_kind, label, project, note, json)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(s.id.uuidString), .date(s.capturedAt), .text(s.trigger.rawValue), .text(s.label),
             .text(s.projectName), .text(s.stickyNote), .blob(json)])
        try FTS.upsert(h, kind: "snapshot", id: s.id.uuidString, title: s.label,
                       body: Self.joined([s.label, s.stickyNote, s.projectName] + s.allPaths),
                       date: s.capturedAt, project: s.projectName)
    }

    public func saveSnapshot(_ snapshot: ContextSnapshot) throws {
        try perform(write: true) { h in try h.transaction { try writeSnapshot(h, snapshot) } }
    }

    public func snapshot(id: UUID) throws -> ContextSnapshot? {
        try perform { h in
            try h.query("SELECT json FROM snapshots WHERE id = ?", [.text(id.uuidString)]) { r in
                try Self.decode(ContextSnapshot.self, r.blob(0))
            }.first
        }
    }

    public func recentSnapshots(limit: Int) throws -> [ContextSnapshot] {
        guard limit > 0 else { return [] }
        return try perform { h in
            try h.query("SELECT json FROM snapshots ORDER BY captured_at DESC, rowid DESC LIMIT ?",
                        [.int(Int64(limit))]) { r in
                try? Self.decode(ContextSnapshot.self, r.blob(0))
            }.compactMap { $0 }
        }
    }

    public func latestSnapshot() throws -> ContextSnapshot? { try recentSnapshots(limit: 1).first }

    public func deleteSnapshot(id: UUID) throws {
        try perform(write: true) { h in
            try h.transaction {
                try FTS.remove(h, kind: "snapshot", id: id.uuidString)
                try h.run("DELETE FROM snapshots WHERE id = ?", [.text(id.uuidString)])
            }
        }
    }

    public func updateSnapshotNote(id: UUID, note: String?) throws {
        try perform(write: true) { h in
            try h.transaction {
                guard var s = try h.query("SELECT json FROM snapshots WHERE id = ?", [.text(id.uuidString)], { r in
                    try Self.decode(ContextSnapshot.self, r.blob(0))
                }).first else { return }
                s.stickyNote = note
                try writeSnapshot(h, s)
            }
        }
    }

    // MARK: Events

    private func writeEvent(_ h: SQLiteHandle, _ e: ActivityEvent) throws {
        try h.run("""
            INSERT OR REPLACE INTO events(id, kind, start_at, end_at, bundle_id, app_name, title,
                                          document_path, cwd, url, project)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(e.id.uuidString), .text(e.kind.rawValue), .date(e.start), .date(e.end), .text(e.bundleID),
             .text(e.appName), .text(e.windowTitle), .text(e.documentPath), .text(e.workingDirectory),
             .text(e.url), .text(e.projectName)])
        try indexEvent(h, e)
    }

    private func indexEvent(_ h: SQLiteHandle, _ e: ActivityEvent) throws {
        let hasText = [e.windowTitle, e.documentPath, e.workingDirectory, e.url].contains { !($0 ?? "").isEmpty }
        guard e.kind == .focus, hasText else {
            try FTS.remove(h, kind: "event", id: e.id.uuidString)
            return
        }
        let shown = (e.windowTitle?.isEmpty == false ? e.windowTitle : nil) ?? e.appName
        try FTS.upsert(h, kind: "event", id: e.id.uuidString, title: shown,
                       body: Self.joined([e.windowTitle, e.appName, e.documentPath, e.workingDirectory, e.url,
                                          e.projectName]),
                       date: e.start, project: e.projectName)
    }

    private static func event(from r: Row) -> ActivityEvent? {
        guard let id = UUID(uuidString: r.string(0)), let kind = ActivityEvent.Kind(rawValue: r.string(1)) else { return nil }
        return ActivityEvent(id: id, kind: kind, start: r.date(2), end: r.date(3), bundleID: r.string(4),
                             appName: r.string(5), windowTitle: r.text(6), documentPath: r.text(7),
                             workingDirectory: r.text(8), url: r.text(9), projectName: r.text(10))
    }

    private static let eventColumns = "id, kind, start_at, end_at, bundle_id, app_name, title, document_path, cwd, url, project"

    public func upsertEvent(_ event: ActivityEvent) throws {
        try perform(write: true) { h in try h.transaction { try writeEvent(h, event) } }
    }

    public func events(from: Date, to: Date) throws -> [ActivityEvent] {
        try perform { h in
            try h.query("""
                SELECT \(Self.eventColumns) FROM events
                WHERE start_at < ? AND (end_at >= ? OR start_at >= ?) ORDER BY start_at, rowid
                """, [.date(to), .date(from), .date(from)]) { Self.event(from: $0) }.compactMap { $0 }
        }
    }

    // MARK: Sessions

    private func writeSession(_ h: SQLiteHandle, _ s: ActivitySession) throws {
        try h.run("""
            INSERT OR REPLACE INTO sessions(id, start_at, end_at, project, is_override, json) VALUES (?, ?, ?, ?, ?, ?)
            """,
            [.text(s.id.uuidString), .date(s.start), .date(s.end), .text(s.projectName),
             .int(s.isUserOverride ? 1 : 0), .blob(try Self.encode(s))])
        if let project = s.projectName, !project.isEmpty {
            try FTS.upsert(h, kind: "session", id: s.id.uuidString, title: project,
                           body: Self.joined([project] + s.dominantAppNames), date: s.start, project: project)
        } else {
            try FTS.remove(h, kind: "session", id: s.id.uuidString)
        }
    }

    private static let overlapCondition = "start_at < ? AND (end_at > ? OR start_at >= ?)"

    public func replaceSessions(from: Date, to: Date, with sessions: [ActivitySession]) throws {
        let range: [Bind] = [.date(to), .date(from), .date(from)]
        try perform(write: true) { h in
            try h.transaction {
                let overrides = try h.query(
                    "SELECT start_at, end_at FROM sessions WHERE is_override = 1 AND \(Self.overlapCondition)", range
                ) { ($0.double(0), $0.double(1)) }
                try FTS.deleteRows(h, table: "sessions", kind: "session",
                                   condition: "is_override = 0 AND \(Self.overlapCondition)", binds: range)
                for s in sessions {
                    if !s.isUserOverride {
                        let a = s.start.timeIntervalSince1970, b = s.end.timeIntervalSince1970
                        if overrides.contains(where: { a < $0.1 && b > $0.0 || a == b && a >= $0.0 && a < $0.1 }) { continue }
                    }
                    try writeSession(h, s)
                }
            }
        }
    }

    public func sessions(from: Date, to: Date) throws -> [ActivitySession] {
        try perform { h in
            try h.query("SELECT json FROM sessions WHERE \(Self.overlapCondition) ORDER BY start_at, rowid",
                        [.date(to), .date(from), .date(from)]) { r in
                try? Self.decode(ActivitySession.self, r.blob(0))
            }.compactMap { $0 }
        }
    }

    public func setSessionProject(id: UUID, projectName: String?) throws {
        try perform(write: true) { h in
            try h.transaction {
                guard var s = try h.query("SELECT json FROM sessions WHERE id = ?", [.text(id.uuidString)], { r in
                    try Self.decode(ActivitySession.self, r.blob(0))
                }).first else { return }
                let name = projectName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let newName = (name?.isEmpty == false) ? name : nil
                s.projectName = newName
                s.isUserOverride = newName != nil
                if newName != nil {
                    s.confidence = 1
                    s.evidence = [InferenceEvidence(signal: .userOverride, detail: "Set manually", contribution: 1)]
                }
                try writeSession(h, s)
                for eventID in s.eventIDs {
                    try h.run("UPDATE events SET project = ? WHERE id = ?", [.text(newName), .text(eventID.uuidString)])
                    if let e = try h.query("SELECT \(Self.eventColumns) FROM events WHERE id = ?",
                                           [.text(eventID.uuidString)], { Self.event(from: $0) }).first.flatMap({ $0 }) {
                        try indexEvent(h, e)
                    }
                }
            }
        }
    }

    // MARK: Projects

    public func upsertProject(_ project: DetectedProject) throws {
        let json = try Self.encode(project)
        try perform(write: true) { h in
            try h.run("INSERT OR REPLACE INTO projects(name, root_path, last_seen, json) VALUES (?, ?, ?, ?)",
                      [.text(project.name), .text(project.rootPath), .date(project.lastSeen), .blob(json)])
        }
    }

    public func allProjects() throws -> [DetectedProject] {
        try perform { h in
            var projects = try h.query("SELECT json FROM projects ORDER BY last_seen DESC, name") { r in
                try? Self.decode(DetectedProject.self, r.blob(0))
            }.compactMap { $0 }
            // totalSeconds is maintained by the database: derive it from the stored focus spans.
            let totals = Dictionary(uniqueKeysWithValues: try h.query("""
                SELECT project, SUM(MAX(0, end_at - start_at)) FROM events
                WHERE kind = 'focus' AND project IS NOT NULL GROUP BY project
                """) { ($0.string(0), $0.double(1)) })
            for i in projects.indices {
                if let t = totals[projects[i].name] { projects[i].totalSeconds = t }
            }
            return projects
        }
    }

    public func projectTotals(from: Date, to: Date) throws -> [String: TimeInterval] {
        try perform { h in
            Dictionary(uniqueKeysWithValues: try h.query("""
                SELECT project, SUM(MAX(0, MIN(end_at, ?) - MAX(start_at, ?))) FROM events
                WHERE kind = 'focus' AND project IS NOT NULL AND start_at < ? AND end_at > ?
                GROUP BY project
                """, [.date(to), .date(from), .date(to), .date(from)]) { ($0.string(0), $0.double(1)) }
                .filter { $0.1 > 0 })
        }
    }

    // MARK: Reports

    public func saveReport(_ report: RestorationReport) throws {
        let json = try Self.encode(report)
        try perform(write: true) { h in
            try h.run("""
                INSERT OR REPLACE INTO reports(id, started_at, finished_at, source_id, source_name, json)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                [.text(report.id.uuidString), .date(report.startedAt), .date(report.finishedAt),
                 .text(report.sourceID.uuidString), .text(report.sourceName), .blob(json)])
        }
    }

    public func recentReports(limit: Int) throws -> [RestorationReport] {
        guard limit > 0 else { return [] }
        return try perform { h in
            try h.query("SELECT json FROM reports ORDER BY started_at DESC, rowid DESC LIMIT ?",
                        [.int(Int64(limit))]) { r in
                try? Self.decode(RestorationReport.self, r.blob(0))
            }.compactMap { $0 }
        }
    }

    // MARK: Search

    public func search(_ query: String, limit: Int) throws -> [SearchHit] {
        guard limit > 0, let expression = FTS.expression(for: query) else { return [] }
        return try perform { h in
            do {
                return try h.query("""
                    SELECT kind, record_id, title, snippet(search_index, -1, '«', '»', '…', 12), date, project
                    FROM search_index WHERE search_index MATCH ? ORDER BY rank, date DESC LIMIT ?
                    """, [.text(expression), .int(Int64(limit))]) { r -> SearchHit? in
                    guard let kind = SearchHit.Kind(rawValue: r.string(0)) else { return nil }
                    return SearchHit(kind: kind, recordID: r.string(1), title: r.string(2), snippet: r.string(3),
                                     date: r.date(4), projectName: r.text(5))
                }.compactMap { $0 }
            } catch {
                // The expression is generated from alphanumeric runs only, so a failure here means
                // the index itself is unusable — never surface FTS syntax errors to callers.
                return []
            }
        }
    }

    // MARK: Privacy

    @discardableResult
    public func purgeActivity(olderThan date: Date) throws -> Int {
        try perform(write: true) { h in
            try h.transaction {
                let cutoff: [Bind] = [.date(date)]
                var n = 0
                n += try FTS.deleteRows(h, table: "events", kind: "event", condition: "end_at < ?", binds: cutoff)
                n += try FTS.deleteRows(h, table: "sessions", kind: "session", condition: "end_at < ?", binds: cutoff)
                n += try FTS.deleteRows(h, table: "snapshots", kind: "snapshot", condition: "captured_at < ?", binds: cutoff)
                n += try FTS.deleteRows(h, table: "reports", kind: nil, condition: "started_at < ?", binds: cutoff)
                return n
            }
        }
    }

    @discardableResult
    public func deleteActivity(bundleID: String) throws -> Int {
        try perform(write: true) { h in
            try h.transaction {
                try FTS.deleteRows(h, table: "events", kind: "event", condition: "bundle_id = ?", binds: [.text(bundleID)])
            }
        }
    }

    public func wipeAllHistory() throws {
        try perform(write: true) { h in
            try h.transaction {
                try FTS.clear(h, kinds: ["event", "snapshot", "session"])
                for table in ["events", "sessions", "snapshots", "reports", "projects"] {
                    try h.run("DELETE FROM \(table)")
                }
            }
            try h.exec("PRAGMA wal_checkpoint(TRUNCATE)")
            try h.exec("VACUUM")
            Self.secure(databaseURL, ignoringErrors: true)
        }
    }

    // MARK: Settings

    public func string(forKey key: String) throws -> String? {
        try perform { h in
            try h.query("SELECT value FROM settings WHERE key = ?", [.text(key)]) { $0.string(0) }.first
        }
    }

    public func setString(_ value: String?, forKey key: String) throws {
        try perform(write: true) { h in
            if let value {
                try h.run("INSERT OR REPLACE INTO settings(key, value) VALUES (?, ?)", [.text(key), .text(value)])
            } else {
                try h.run("DELETE FROM settings WHERE key = ?", [.text(key)])
            }
        }
    }
}
