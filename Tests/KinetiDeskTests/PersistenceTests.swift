// Tests for KinetiServices: ContextDatabase, ProjectInferenceEngine, ProfileExporter, IPC.
// Everything runs in temp directories — nothing touches ~/Library/Application Support/KinetiDesk
// and no Accessibility / Automation permission is needed.
import Darwin
import Foundation
import KinetiModels
import KinetiServices
import SQLite3
import Testing

// MARK: - Fixtures

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)   // whole seconds: ISO-8601 round-trips exactly

private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

private func makeTempDir(_ prefix: String = "kd") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }

private func makeDatabase(readOnly: Bool = false, at url: URL? = nil) throws -> (ContextDatabase, URL) {
    let dir = try url?.deletingLastPathComponent() ?? makeTempDir()
    let file = url ?? dir.appendingPathComponent("context.sqlite")
    return (try ContextDatabase(url: file, readOnly: readOnly), dir)
}

private func makeRepo(_ name: String, in dir: URL) throws -> URL {
    let repo = dir.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
    return repo
}

private func makeWindow(bundle: String = "com.apple.Terminal", title: String = "zsh", doc: String? = nil) -> CapturedWindow {
    CapturedWindow(bundleID: bundle, appName: "App", title: title,
                   absoluteFrame: FrameRect(x: 10, y: 20, width: 800, height: 600),
                   normalizedFrame: NormalizedRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5),
                   displayUUID: "DISPLAY-1", documentPath: doc)
}

private func makeProfile(name: String, project: String? = nil, updated: Date = t0) -> WorkspaceProfile {
    WorkspaceProfile(
        name: name, notes: "Review the refresh-token flow", projectName: project, createdAt: t0, updatedAt: updated,
        apps: [AppResource(bundleID: "com.apple.Terminal", appName: "Terminal", adapterID: "terminal",
                           terminalDirectories: ["/Users/nobody/code"], capabilities: [.launch, .cwd])],
        windows: [makeWindow()])
}

private func makeSnapshot(label: String, at date: Date = t0, note: String? = nil, project: String? = nil,
                          paths: [String] = []) -> ContextSnapshot {
    ContextSnapshot(
        capturedAt: date, trigger: .manual, label: label, projectName: project, projectConfidence: project == nil ? nil : 0.8,
        evidence: [InferenceEvidence(signal: .terminalDirectory, detail: "Terminal in ~/x", contribution: 0.35)],
        stickyNote: note,
        apps: [AppResource(bundleID: "com.microsoft.VSCode", appName: "Code", adapterID: "vscode-cursor",
                           workspacePaths: paths, capabilities: [.launch, .workspacePath])],
        windows: [makeWindow(bundle: "com.microsoft.VSCode")])
}

private func focusEvent(from: Double, to: Double, bundle: String = "com.apple.Terminal", app: String = "Terminal",
                        title: String? = nil, doc: String? = nil, cwd: String? = nil, url: String? = nil,
                        project: String? = nil, kind: ActivityEvent.Kind = .focus) -> ActivityEvent {
    ActivityEvent(kind: kind, start: at(from), end: at(to), bundleID: bundle, appName: app, windowTitle: title,
                  documentPath: doc, workingDirectory: cwd, url: url, projectName: project)
}

private func mode(of url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions].flatMap { ($0 as? NSNumber)?.intValue }
}

// MARK: - ContextDatabase

@Suite("ContextDatabase")
struct ContextDatabaseTests {
    @Test func profileRoundTripAndDelete() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let p = makeProfile(name: "GODSEYE Dev", project: "GODSEYE")
        try db.saveProfile(p)
        #expect(try db.profile(id: p.id) == p)
        #expect(try db.allProfiles() == [p])

        var edited = p
        edited.notes = "changed"
        try db.saveProfile(edited)
        #expect(try db.allProfiles().count == 1)
        #expect(try db.profile(id: p.id)?.notes == "changed")

        try db.deleteProfile(id: p.id)
        #expect(try db.profile(id: p.id) == nil)
        #expect(try db.search("GODSEYE", limit: 10).isEmpty)
    }

    @Test func profileNamedFollowsPrefixRules() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let dev = makeProfile(name: "GODSEYE Dev"), review = makeProfile(name: "GODSEYE Review")
        let writing = makeProfile(name: "Writing"), extra = makeProfile(name: "Writing Extra")
        for p in [dev, review, writing, extra] { try db.saveProfile(p) }

        #expect(try db.profile(named: "godseye dev")?.id == dev.id)        // case-insensitive exact
        #expect(try db.profile(named: "  GODSEYE REVIEW ")?.id == review.id)
        #expect(try db.profile(named: "writing")?.id == writing.id)        // exact beats the longer prefix match
        #expect(try db.profile(named: "godseye review")?.id == review.id)
        #expect(try db.profile(named: "godseye dev")?.id == dev.id)
        #expect(try db.profile(named: "godseye") == nil)                   // ambiguous prefix
        #expect(try db.profile(named: "Writing E")?.id == extra.id)        // unique prefix
        #expect(try db.profile(named: "zzz") == nil)
        #expect(try db.profile(named: "") == nil)
    }

    @Test func snapshotRoundTripLatestNoteAndDelete() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let a = makeSnapshot(label: "Older", at: at(0), project: "GODSEYE", paths: ["/p/godseye"])
        let b = makeSnapshot(label: "Newer", at: at(30), note: "finish the merge")
        try db.saveSnapshot(a)
        try db.saveSnapshot(b)

        #expect(try db.snapshot(id: a.id) == a)
        #expect(try db.latestSnapshot() == b)
        #expect(try db.recentSnapshots(limit: 5).map(\.label) == ["Newer", "Older"])
        #expect(try db.recentSnapshots(limit: 1).count == 1)
        #expect(try db.recentSnapshots(limit: 0).isEmpty)

        try db.updateSnapshotNote(id: a.id, note: "needs tests")
        #expect(try db.snapshot(id: a.id)?.stickyNote == "needs tests")
        #expect(try db.search("tests", limit: 5).contains { $0.kind == .snapshot && $0.recordID == a.id.uuidString })
        try db.updateSnapshotNote(id: a.id, note: nil)
        #expect(try db.snapshot(id: a.id)?.stickyNote == nil)
        #expect(try db.search("tests", limit: 5).isEmpty)

        try db.deleteSnapshot(id: b.id)
        #expect(try db.latestSnapshot()?.id == a.id)
        #expect(try db.search("merge", limit: 5).isEmpty)
    }

    @Test func eventsUpsertReplacesAndRangeQueryOverlaps() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        var open = focusEvent(from: 0, to: 0, title: "Editing parser", cwd: "/p/a", url: "https://example.com/x")
        try db.upsertEvent(open)                              // opened span: end == start
        open.end = at(10)
        try db.upsertEvent(open)                              // closed later — same id replaces
        let later = focusEvent(from: 60, to: 70, bundle: "com.apple.Safari", app: "Safari", title: "Docs")
        try db.upsertEvent(later)

        let first = try db.events(from: at(-5), to: at(30))
        #expect(first == [open])
        #expect(try db.events(from: at(5), to: at(6)) == [open])           // overlap, not containment
        #expect(try db.events(from: at(11), to: at(50)).isEmpty)
        #expect(try db.events(from: at(0), to: at(100)).map(\.id) == [open.id, later.id])
        #expect(try db.events(from: at(100), to: at(200)).isEmpty)
    }

    @Test func projectTotalsClipToRangeAndIgnoreNonFocus() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        try db.upsertEvent(focusEvent(from: 0, to: 60, project: "A"))
        try db.upsertEvent(focusEvent(from: 60, to: 90, project: "B"))
        try db.upsertEvent(focusEvent(from: 90, to: 120, project: "A", kind: .idle))
        try db.upsertEvent(focusEvent(from: 120, to: 150, project: nil))

        let all = try db.projectTotals(from: at(0), to: at(200))
        #expect(all == ["A": 3600, "B": 1800])
        let clipped = try db.projectTotals(from: at(30), to: at(75))
        #expect(clipped == ["A": 1800, "B": 900])
        #expect(try db.projectTotals(from: at(500), to: at(600)).isEmpty)
    }

    @Test func projectsRoundTripWithDerivedTotals() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let p = DetectedProject(name: "GODSEYE", rootPath: "/p/godseye", keywords: ["godseye"], firstSeen: t0, lastSeen: t0)
        try db.upsertProject(p)
        #expect(try db.allProjects() == [p])
        try db.upsertEvent(focusEvent(from: 0, to: 20, project: "GODSEYE"))
        #expect(try db.allProjects().first?.totalSeconds == 1200)
    }

    @Test func sessionsReplacePreserveOverridesAndSetProject() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let e1 = focusEvent(from: 0, to: 30, project: "Old")
        let e2 = focusEvent(from: 30, to: 60, project: "Old")
        try db.upsertEvent(e1); try db.upsertEvent(e2)

        let auto = ActivitySession(start: at(0), end: at(60), projectName: "Old", confidence: 0.5,
                                   dominantBundleIDs: ["com.apple.Terminal"], dominantAppNames: ["Terminal"],
                                   eventIDs: [e1.id, e2.id])
        try db.replaceSessions(from: at(-10), to: at(300), with: [auto])
        #expect(try db.sessions(from: at(0), to: at(100)) == [auto])

        try db.setSessionProject(id: auto.id, projectName: "GODSEYE")
        let overridden = try #require(try db.sessions(from: at(0), to: at(100)).first)
        #expect(overridden.projectName == "GODSEYE" && overridden.isUserOverride && overridden.confidence == 1)
        #expect(try db.events(from: at(0), to: at(100)).allSatisfy { $0.projectName == "GODSEYE" })
        #expect(try db.projectTotals(from: at(0), to: at(100)) == ["GODSEYE": 3600])

        // A recluster of the same range must not clobber the user's choice.
        let reclustered = ActivitySession(start: at(0), end: at(60), projectName: "Other", confidence: 0.3)
        let elsewhere = ActivitySession(start: at(120), end: at(180), projectName: "Later", confidence: 0.6)
        try db.replaceSessions(from: at(-10), to: at(300), with: [reclustered, elsewhere])
        let after = try db.sessions(from: at(-10), to: at(300))
        #expect(after.map(\.projectName) == ["GODSEYE", "Later"])
        #expect(after.first?.isUserOverride == true)

        // Clearing the override.
        try db.setSessionProject(id: auto.id, projectName: nil)
        #expect(try db.sessions(from: at(0), to: at(100)).first?.isUserOverride == false)
    }

    @Test func reportsRoundTripNewestFirst() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let older = RestorationReport(sourceID: UUID(), sourceName: "Dev", sourceKind: .profile, startedAt: at(0),
                                      finishedAt: at(1), accessibilityTrusted: true,
                                      appResults: [AppRestoreResult(id: UUID(), bundleID: "x", appName: "X", adapterID: "generic-ax",
                                                                    outcome: .launched, restoredItems: ["~/p"])],
                                      notes: ["note"], stickyNote: "hi")
        let newer = RestorationReport(sourceID: UUID(), sourceName: "Review", sourceKind: .snapshot, startedAt: at(10),
                                      finishedAt: at(11), accessibilityTrusted: false)
        try db.saveReport(older); try db.saveReport(newer)
        #expect(try db.recentReports(limit: 10) == [newer, older])
        #expect(try db.recentReports(limit: 1) == [newer])
    }

    @Test func settingsRoundTrip() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        #expect(try db.string(forKey: "k") == nil)
        try db.setString("v1", forKey: "k")
        try db.setString("v2", forKey: "k")
        #expect(try db.string(forKey: "k") == "v2")
        db.setValue(PrivacyRules(retentionDays: 7), forKey: SettingsKey.privacyRules)
        #expect(db.value(PrivacyRules.self, forKey: SettingsKey.privacyRules)?.retentionDays == 7)
        try db.setString(nil, forKey: "k")
        #expect(try db.string(forKey: "k") == nil)
    }

    @Test func dataSurvivesReopen() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let p = makeProfile(name: "Persistent")
        try db.saveProfile(p)
        let reopened = try ContextDatabase(url: db.databaseURL)
        #expect(try reopened.allProfiles() == [p])
        #expect(try reopened.search("persistent", limit: 3).count == 1)
    }

    // MARK: Search

    @Test func searchFindsEventsSnapshotsProfilesAndSessions() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        try db.upsertEvent(focusEvent(from: 0, to: 5, title: "Refactor tokenizer — GODSEYE", doc: "/p/godseye/src/Lexer.swift"))
        try db.saveSnapshot(makeSnapshot(label: "GODSEYE · Thu 6:42 PM", note: "Refresh-token handling needs testing",
                                         project: "GODSEYE", paths: ["/p/godseye"]))
        try db.saveProfile(makeProfile(name: "Quarterly planning", project: "Ops"))
        try db.replaceSessions(from: at(-1), to: at(100), with: [
            ActivitySession(start: at(0), end: at(20), projectName: "Zebra", confidence: 0.5, dominantAppNames: ["Terminal"]),
        ])

        let tokenizer = try db.search("tokeniz", limit: 10)            // prefix match
        #expect(tokenizer.map(\.kind) == [.event])
        #expect(tokenizer.first?.snippet.contains("«") == true)
        #expect(tokenizer.first?.title == "Refactor tokenizer — GODSEYE")

        let note = try db.search("refresh token", limit: 10)           // multi-term AND
        #expect(note.contains { $0.kind == .snapshot })
        #expect(note.contains { $0.kind == .snapshot && $0.projectName == "GODSEYE" })

        #expect(try db.search("Lexer.swift", limit: 10).contains { $0.kind == .event })   // paths are indexed
        #expect(try db.search("quarterly", limit: 10).map(\.kind) == [.profile])
        #expect(try db.search("zebra", limit: 10).map(\.kind) == [.session])
        #expect(try db.search("godseye", limit: 1).count == 1)         // limit honoured
        #expect(try db.search("nonexistentterm", limit: 10).isEmpty)
    }

    @Test func searchNeverThrowsOnHostileQueries() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        try db.saveProfile(makeProfile(name: "foo and bar"))
        let hostile = ["\"foo AND (", "*", "NEAR(", "\"", "-", "foo OR", "'; DROP TABLE events;--", "title:foo", "(((", "^foo",
                       "", "   ", "AND", "NOT", String(repeating: "a", count: 5_000)]
        for q in hostile { _ = try db.search(q, limit: 5) }
        #expect(try db.search("\"foo AND (", limit: 5).count == 1)     // still finds the sensible part
        #expect(try db.allProfiles().count == 1)                       // and the database is intact
    }

    @Test func purgeDeleteAndWipeAlsoCleanTheIndex() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let oldEvent = focusEvent(from: 0, to: 10, bundle: "com.old.app", app: "Old", title: "ancientmarker")
        let newEvent = focusEvent(from: 10_000, to: 10_010, bundle: "com.new.app", app: "New", title: "freshmarker")
        try db.upsertEvent(oldEvent); try db.upsertEvent(newEvent)
        try db.saveSnapshot(makeSnapshot(label: "oldsnapmarker", at: at(0)))
        try db.saveSnapshot(makeSnapshot(label: "newsnapmarker", at: at(10_000)))
        try db.replaceSessions(from: at(-1), to: at(20_000), with: [
            ActivitySession(start: at(0), end: at(10), projectName: "oldsessionmarker", confidence: 0.5),
        ])
        try db.saveReport(RestorationReport(sourceID: UUID(), sourceName: "r", sourceKind: .profile, startedAt: at(0),
                                            finishedAt: at(1), accessibilityTrusted: true))
        try db.saveProfile(makeProfile(name: "keepermarker"))

        let deleted = try db.purgeActivity(olderThan: at(5_000))
        #expect(deleted == 4)                                           // event + snapshot + session + report
        for term in ["ancientmarker", "oldsnapmarker", "oldsessionmarker"] { #expect(try db.search(term, limit: 5).isEmpty) }
        #expect(try db.search("freshmarker", limit: 5).count == 1)
        #expect(try db.search("newsnapmarker", limit: 5).count == 1)
        #expect(try db.recentReports(limit: 5).isEmpty)

        #expect(try db.deleteActivity(bundleID: "com.new.app") == 1)
        #expect(try db.search("freshmarker", limit: 5).isEmpty)
        #expect(try db.events(from: at(-1), to: at(100_000)).isEmpty)

        try db.upsertEvent(newEvent)
        try db.upsertProject(DetectedProject(name: "P"))
        try db.wipeAllHistory()
        #expect(try db.search("freshmarker", limit: 5).isEmpty)
        #expect(try db.search("newsnapmarker", limit: 5).isEmpty)
        #expect(try db.allProjects().isEmpty)
        #expect(try db.recentSnapshots(limit: 5).isEmpty)
        #expect(try db.search("keepermarker", limit: 5).count == 1)     // profiles survive a wipe
        #expect(try db.allProfiles().count == 1)
    }

    // MARK: Files & access modes

    @Test func databaseFilesAreOwnerOnly() throws {
        let nested = try makeTempDir().appendingPathComponent("a/b/context.sqlite")
        defer { remove(nested.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }
        let db = try ContextDatabase(url: nested)
        try db.saveProfile(makeProfile(name: "x"))
        #expect(mode(of: nested) == 0o600)
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: nested.path + suffix) {
            #expect(mode(of: URL(fileURLWithPath: nested.path + suffix)) == 0o600)
        }
        #expect(mode(of: nested.deletingLastPathComponent()) == 0o700)  // directory created by the database
        try db.wipeAllHistory()
        #expect(mode(of: nested) == 0o600)
    }

    @Test func readOnlyOpenReadsButNeverWrites() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let p = makeProfile(name: "Readable")
        try db.saveProfile(p)

        let ro = try ContextDatabase(url: db.databaseURL, readOnly: true)       // while the writer is still open
        #expect(try ro.allProfiles() == [p])
        #expect(try ro.search("readable", limit: 3).count == 1)
        #expect(throws: ContextDatabaseError.readOnly) { try ro.saveProfile(makeProfile(name: "nope")) }
        #expect(throws: ContextDatabaseError.readOnly) { try ro.setString("a", forKey: "b") }
        #expect(throws: ContextDatabaseError.readOnly) { try ro.wipeAllHistory() }

        let missing = dir.appendingPathComponent("nothing-here.sqlite")
        #expect(throws: ContextDatabaseError.notInitialized) { try ContextDatabase(url: missing, readOnly: true) }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func newerSchemaIsRefusedNotMangled() throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        let url = db.databaseURL
        try setUserVersion(of: url, to: 99)
        #expect(throws: ContextDatabaseError.schemaTooNew(found: 99, supported: 1)) { _ = try ContextDatabase(url: url) }
        #expect(throws: ContextDatabaseError.schemaTooNew(found: 99, supported: 1)) { _ = try ContextDatabase(url: url, readOnly: true) }
    }

    @Test func concurrentWritersStaySerialised() async throws {
        let (db, dir) = try makeDatabase()
        defer { remove(dir) }
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for i in 0..<25 {
                        try? db.upsertEvent(focusEvent(from: Double(worker * 100 + i), to: Double(worker * 100 + i) + 0.5,
                                                       title: "concurrent \(worker)-\(i)"))
                    }
                }
            }
        }
        #expect(try db.events(from: at(-1), to: at(10_000)).count == 200)
        #expect(try db.search("concurrent", limit: 500).count == 200)
    }
}

// Raw SQLite access for the schema test.
private func setUserVersion(of url: URL, to version: Int) throws {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw ContextDatabaseError.notInitialized }
    defer { sqlite3_close(handle) }
    sqlite3_exec(handle, "PRAGMA user_version = \(version)", nil, nil, nil)
}

// MARK: - ProjectInferenceEngine

@Suite("ProjectInferenceEngine")
struct ProjectInferenceTests {
    let engine = ProjectInferenceEngine(ignoresTemporaryDirectories: false)

    @Test func editorTerminalAndTitleInSameRepoScoreOne() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let repo = try makeRepo("GODSEYE", in: dir)
        let result = engine.infer(InferenceSignals(
            editorPaths: [repo.path], terminalDirectories: [repo.appendingPathComponent("src").path],
            windowTitles: ["Lexer.swift — GODSEYE"]), knownProjects: [])
        #expect(result.projectName == "GODSEYE")
        #expect(result.projectRoot == repo.path)
        #expect(abs(result.confidence - 1.0) < 1e-9)
        #expect(result.confidenceLabel == "100%")
        #expect(result.evidence.map(\.signal) == [.editorWorkspace, .gitRoot, .windowTitle])
        #expect(result.evidence.map(\.contribution) == [0.45, 0.35, 0.20])
        #expect(result.alternatives.isEmpty)
    }

    @Test func familyWeightsAddUp() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let repo = try makeRepo("alpha", in: dir)
        func score(_ s: InferenceSignals) -> Double { engine.infer(s, knownProjects: []).confidence }

        #expect(abs(score(InferenceSignals(editorPaths: [repo.path])) - 0.45) < 1e-9)
        #expect(abs(score(InferenceSignals(documentPaths: [repo.path + "/src/a.swift"])) - 0.45) < 1e-9)
        #expect(abs(score(InferenceSignals(terminalDirectories: [repo.path])) - 0.35) < 1e-9)
        #expect(abs(score(InferenceSignals(editorPaths: [repo.path], terminalDirectories: [repo.path])) - 0.80) < 1e-9)
        // Several editor signals still only count once — best evidence per family.
        let many = InferenceSignals(editorPaths: [repo.path, repo.path + "/src"],
                                    terminalDirectories: [repo.path, repo.path + "/src"],
                                    documentPaths: [repo.path + "/src/a.swift"])
        #expect(abs(score(many) - 0.80) < 1e-9)
        let withBrowser = InferenceSignals(editorPaths: [repo.path], windowTitles: ["alpha board"],
                                           browserURLs: ["https://github.com/acme/alpha"], browserTitles: ["alpha"])
        #expect(abs(score(withBrowser) - 0.65) < 1e-9)   // window title + browser tab share the 0.20 budget
    }

    @Test func titleMatchesNeedTokensNotSubstrings() {
        let known = [DetectedProject(name: "GODSEYE", keywords: ["eye of god"]), DetectedProject(name: "ab")]
        func infer(_ title: String) -> ProjectInference { engine.infer(InferenceSignals(windowTitles: [title]), knownProjects: known) }

        #expect(infer("GODSEYE roadmap").projectName == "GODSEYE")
        #expect(abs(infer("godseye-roadmap.md").confidence - 0.20) < 1e-9)
        #expect(infer("Notes on the eye of God").projectName == "GODSEYE")   // keyword phrase
        #expect(infer("godseyes plural").projectName == nil)                  // substring is not a token
        #expect(infer("ab notes").projectName == nil)                         // names under 3 chars never match
        #expect(infer("").projectName == nil)
    }

    @Test func competingProjectsProduceAlternatives() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir), b = try makeRepo("beta", in: dir)
        let result = engine.infer(InferenceSignals(editorPaths: [a.path], terminalDirectories: [b.path],
                                                   windowTitles: ["beta — notes"]), knownProjects: [])
        #expect(result.projectName == "beta")                                 // 0.35 + 0.20 beats the editor's 0.45
        #expect(abs(result.confidence - 0.55) < 1e-9)
        #expect(result.alternatives == [ProjectCandidate(name: "alpha", root: a.path, confidence: 0.45)])
    }

    @Test func rootDiscoveryPrefersGitThenManifests() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let repo = try makeRepo("mono", in: dir)
        let sub = repo.appendingPathComponent("packages/web", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sub.appendingPathComponent("package.json").path, contents: Data("{}".utf8))
        #expect(engine.discoverProject(forPath: sub.path)?.rootPath == repo.path)            // git root wins

        for (name, marker) in [("swiftpkg", "Package.swift"), ("rust", "Cargo.toml"), ("gomod", "go.mod"),
                               ("py", "pyproject.toml"), ("node", "package.json")] {
            let p = dir.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: p.appendingPathComponent("deep/er"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: p.appendingPathComponent(marker).path, contents: Data())
            let found = engine.discoverProject(forPath: p.appendingPathComponent("deep/er/file.txt").path)
            #expect(found?.name == name, "marker \(marker)")
            #expect(found?.rootPath == p.path)
        }
        let xcode = dir.appendingPathComponent("iosapp", isDirectory: true)
        try FileManager.default.createDirectory(at: xcode.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        #expect(engine.discoverProject(forPath: xcode.path)?.name == "iosapp")

        let plain = dir.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(engine.discoverProject(forPath: plain.path) == nil)
        #expect(engine.discoverProject(forPath: "relative/path") == nil)
        #expect(engine.discoverProject(forPath: "file://" + repo.path + "/src")?.name == "mono")   // file:// URIs
    }

    @Test func ignoredFoldersNeverBecomeProjects() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for path in ["/", "/tmp", "/private/tmp", "/Applications", "/System", "/Library", home, "~",
                     home + "/Desktop", home + "/Downloads", home + "/Library", "~/Desktop", ""] {
            #expect(engine.discoverProject(forPath: path) == nil, "\(path)")
        }
        let result = engine.infer(InferenceSignals(editorPaths: [home], terminalDirectories: ["/", "/tmp", home + "/Downloads"]),
                                  knownProjects: [])
        #expect(result == .none)
        #expect(engine.infer(InferenceSignals(), knownProjects: []) == .none)
    }

    @Test func knownProjectsClaimTheirPaths() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let folder = dir.appendingPathComponent("not-a-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let known = DetectedProject(name: "Custom Name", rootPath: folder.path, keywords: ["customer portal"])
        let result = engine.infer(InferenceSignals(documentPaths: [folder.path + "/notes/a.md"],
                                                   windowTitles: ["Customer Portal redesign"]), knownProjects: [known])
        #expect(result.projectName == "Custom Name")
        #expect(abs(result.confidence - 0.65) < 1e-9)
        #expect(result.projectRoot == folder.path)
    }

    @Test func evidenceDetailsAreReadable() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let repo = try makeRepo("GODSEYE", in: dir)
        let result = engine.infer(InferenceSignals(editorPaths: [repo.path]), knownProjects: [])
        #expect(result.evidence.first?.detail == "Editor workspace \(KinetiPaths.abbreviate(repo.path))")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let homeRepo = home + "/Projects/GODSEYE"
        // abbreviate() is what the engine uses for home-relative paths.
        #expect(KinetiPaths.abbreviate(homeRepo) == "~/Projects/GODSEYE")
    }

    // MARK: Clustering

    private func cluster(_ events: [ActivityEvent], known: [DetectedProject] = [], gap: TimeInterval = 1_800) -> [ActivitySession] {
        engine.clusterSessions(events, knownProjects: known, gap: gap)
    }

    @Test func projectChangeStartsANewSession() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir), b = try makeRepo("beta", in: dir)
        let t1 = focusEvent(from: 0, to: 10, cwd: a.path)
        let x1 = focusEvent(from: 10, to: 15, bundle: "com.apple.dt.Xcode", app: "Xcode", doc: a.path + "/src/a.swift")
        let t2 = focusEvent(from: 15, to: 25, cwd: b.path)
        let sessions = cluster([t2, x1, t1])                                      // input order must not matter

        #expect(sessions.map(\.projectName) == ["alpha", "beta"])
        #expect(sessions[0].start == at(0) && sessions[0].end == at(15))
        #expect(sessions[0].eventIDs == [t1.id, x1.id])
        #expect(sessions[0].dominantBundleIDs == ["com.apple.Terminal", "com.apple.dt.Xcode"])
        #expect(sessions[0].dominantAppNames == ["Terminal", "Xcode"])
        #expect(abs(sessions[0].confidence - (0.35 * 600 + 0.45 * 300) / 900) < 1e-3)
        #expect(!sessions[0].evidence.isEmpty)
        #expect(sessions[1].eventIDs == [t2.id])
        #expect(sessions.allSatisfy { !$0.isUserOverride })
    }

    @Test func shortNeutralSpansAreAbsorbedLongOnesBreak() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let before = focusEvent(from: 0, to: 10, cwd: a.path)
        let chat = focusEvent(from: 10, to: 11, bundle: "com.tinyspeck.slackmacgap", app: "Slack", title: "general")
        let after = focusEvent(from: 11, to: 20, cwd: a.path)
        let merged = cluster([before, chat, after])
        #expect(merged.count == 1)
        #expect(merged[0].eventIDs == [before.id, chat.id, after.id])

        let longChat = focusEvent(from: 10, to: 16, bundle: "com.tinyspeck.slackmacgap", app: "Slack", title: "general")
        let resumed = focusEvent(from: 16, to: 25, cwd: a.path)
        let split = cluster([before, longChat, resumed])
        #expect(split.map(\.projectName) == ["alpha", nil, "alpha"])
    }

    @Test func weakTitleOnlyMatchDoesNotFlipARunningSession() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let known = [DetectedProject(name: "beta")]
        let work = focusEvent(from: 0, to: 10, cwd: a.path)
        let mention = focusEvent(from: 10, to: 11, bundle: "com.apple.Safari", app: "Safari", title: "beta launch plan")
        let more = focusEvent(from: 11, to: 20, cwd: a.path)
        #expect(cluster([work, mention, more], known: known).map(\.projectName) == ["alpha"])
    }

    @Test func gapIdleAndPausedSpansBreakSessions() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let first = focusEvent(from: 0, to: 10, cwd: a.path)
        let second = focusEvent(from: 130, to: 140, cwd: a.path)
        #expect(cluster([first, second], gap: 1_800).count == 2)                    // 2 h gap > 30 min
        #expect(cluster([first, focusEvent(from: 12, to: 20, cwd: a.path)], gap: 1_800).count == 1)

        for kind in [ActivityEvent.Kind.idle, .asleep, .paused] {
            let sep = focusEvent(from: 10, to: 12, kind: kind)
            let resumed = focusEvent(from: 12, to: 22, cwd: a.path)
            let sessions = cluster([first, sep, resumed])
            #expect(sessions.count == 2, "\(kind)")
            #expect(!sessions.flatMap(\.eventIDs).contains(sep.id))
        }
    }

    @Test func tinyUnattributedSessionsAreDropped() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let noise = focusEvent(from: 0, to: 0.5, bundle: "com.apple.finder", app: "Finder", title: "Downloads")   // 30 s
        #expect(cluster([noise]).isEmpty)
        let tinyProject = focusEvent(from: 0, to: 0.5, cwd: a.path)
        #expect(cluster([tinyProject]).map(\.projectName) == ["alpha"])               // kept: it has a project
        let longNoise = focusEvent(from: 0, to: 5, bundle: "com.apple.finder", app: "Finder", title: "Downloads")
        #expect(cluster([longNoise]).map(\.projectName) == [nil])                     // long enough to keep
        #expect(cluster([]).isEmpty)
    }

    @Test func shortLeadInAdoptsTheFirstProjectAndOutputIsDeterministic() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let lead = focusEvent(from: 0, to: 0.5, bundle: "com.apple.finder", app: "Finder", title: "Desktop")
        let work = focusEvent(from: 0.5, to: 10, cwd: a.path)
        let events = [lead, work]
        let first = cluster(events)
        #expect(first.count == 1)
        #expect(first[0].projectName == "alpha")
        #expect(first[0].start == at(0))
        #expect(cluster(events) == first)
        #expect(cluster(events.reversed()) == first)
    }

    @Test func clusteredSessionsRoundTripThroughTheDatabase() throws {
        let dir = try makeTempDir(); defer { remove(dir) }
        let a = try makeRepo("alpha", in: dir)
        let events = [focusEvent(from: 0, to: 10, cwd: a.path), focusEvent(from: 10, to: 20, cwd: a.path, project: nil)]
        let sessions = cluster(events)
        let (db, dbDir) = try makeDatabase(); defer { remove(dbDir) }
        try db.replaceSessions(from: at(-1), to: at(60), with: sessions)
        try db.replaceSessions(from: at(-1), to: at(60), with: sessions)             // idempotent: same ids
        #expect(try db.sessions(from: at(-1), to: at(60)).count == 1)
    }
}

// MARK: - ProfileExporter

@Suite("ProfileExporter")
struct ProfileExporterTests {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    private func homeProfile() -> WorkspaceProfile {
        var app = AppResource(bundleID: "com.microsoft.VSCode", appName: "Code", adapterID: "vscode-cursor",
                              workspacePaths: [home + "/Projects/GODSEYE", "/opt/shared/tooling"],
                              terminalDirectories: [home + "/Projects/GODSEYE/server"],
                              browserTabs: [BrowserTab(url: "https://example.com", title: "Docs", windowIndex: 0, isActive: true)],
                              documentPaths: [home + "/Projects/GODSEYE/README.md"],
                              capabilities: [.launch, .workspacePath, .documents])
        app.hideAfterLaunch = true
        var profile = WorkspaceProfile(name: "GODSEYE Dev", symbol: "hammer", colorHex: "#112233", notes: "Ship it",
                                       projectName: "GODSEYE", createdAt: t0, updatedAt: t0, lastRestoredAt: at(5),
                                       apps: [app], windows: [makeWindow(bundle: "com.microsoft.VSCode", title: "a.ts — GODSEYE",
                                                                         doc: home + "/Projects/GODSEYE/a.ts")],
                                       hideOtherApps: true, sourceSnapshotID: UUID())
        profile.displays = [DisplayFingerprint(uuid: "DISPLAY-1", name: "Built-in", pixelWidth: 3024, pixelHeight: 1964,
                                               backingScaleFactor: 2, frame: FrameRect(x: 0, y: 0, width: 1512, height: 982),
                                               visibleFrame: FrameRect(x: 0, y: 38, width: 1512, height: 944), isBuiltin: true, isMain: true)]
        return profile
    }

    @Test func exportIsPortableSortedJSONWithTildePaths() throws {
        let data = try ProfileExporter().export(homeProfile())
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains(home))
        #expect(text.contains("~/Projects/GODSEYE"))
        #expect(text.contains("/opt/shared/tooling"))                 // foreign paths untouched
        #expect(text.contains("\"format\" : \"kinetidesk.profile\""))
        #expect(text.contains("\"version\" : 1"))
        #expect(text.contains("\n"))                                  // pretty-printed
        #expect(try ProfileExporter().export(homeProfile()).count > 0)

        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["format", "version", "profile"])
    }

    @Test func importReversesRemappingAndRegeneratesIds() throws {
        let original = homeProfile()
        let exporter = ProfileExporter()
        let imported = try exporter.importProfile(from: try exporter.export(original))

        #expect(imported.id != original.id)
        #expect(imported.apps[0].id != original.apps[0].id)
        #expect(imported.windows[0].id != original.windows[0].id)
        #expect(imported.sourceSnapshotID == nil && imported.lastRestoredAt == nil)

        #expect(imported.apps[0].workspacePaths == original.apps[0].workspacePaths)
        #expect(imported.apps[0].terminalDirectories == original.apps[0].terminalDirectories)
        #expect(imported.apps[0].documentPaths == original.apps[0].documentPaths)
        #expect(imported.windows[0].documentPath == original.windows[0].documentPath)

        // Window ↔ app consistency survives (they are linked through the bundle id).
        #expect(imported.windows(for: imported.apps[0].bundleID).count == 1)

        // Everything else is carried over unchanged.
        var normalised = imported
        normalised.id = original.id
        normalised.apps[0].id = original.apps[0].id
        normalised.windows[0].id = original.windows[0].id
        normalised.sourceSnapshotID = original.sourceSnapshotID
        normalised.lastRestoredAt = original.lastRestoredAt
        #expect(normalised == original)
    }

    @Test func importIsRepeatableAndIdsAreAlwaysFresh() throws {
        let exporter = ProfileExporter()
        let data = try exporter.export(homeProfile())
        let one = try exporter.importProfile(from: data), two = try exporter.importProfile(from: data)
        #expect(one.id != two.id)
        #expect(Set(one.windows.map(\.id)).isDisjoint(with: two.windows.map(\.id)))
    }

    @Test func importValidatesFormatAndVersion() throws {
        let exporter = ProfileExporter()
        #expect(throws: ProfileExportError.notAProfile) { try exporter.importProfile(from: Data("not json".utf8)) }
        #expect(throws: ProfileExportError.notAProfile) { try exporter.importProfile(from: Data("{}".utf8)) }
        #expect(throws: ProfileExportError.notAProfile) {
            try exporter.importProfile(from: Data(#"{"format":"something.else","version":1,"profile":{}}"#.utf8))
        }
        #expect(throws: ProfileExportError.unsupportedVersion(2)) {
            try exporter.importProfile(from: Data(#"{"format":"kinetidesk.profile","version":2,"profile":{}}"#.utf8))
        }
        #expect(throws: ProfileExportError.self) {
            try exporter.importProfile(from: Data(#"{"format":"kinetidesk.profile","version":1,"profile":{"name":1}}"#.utf8))
        }
    }

    @Test func exportedProfilesLandInTheDatabaseIntact() throws {
        let (db, dir) = try makeDatabase(); defer { remove(dir) }
        let exporter = ProfileExporter()
        let imported = try exporter.importProfile(from: try exporter.export(homeProfile()))
        try db.saveProfile(imported)
        #expect(try db.profile(named: "godseye dev")?.id == imported.id)
    }
}

// MARK: - IPC

private struct EchoHandler: IPCRequestHandler {
    var delay: Duration = .zero
    func handle(_ request: IPCRequest) async -> IPCResponse {
        if delay > .zero { try? await Task.sleep(for: delay) }
        return IPCResponse(requestID: request.id, ok: true, message: "echo:\(request.command.rawValue):\(request.argument ?? "-")",
                           status: AppStatus(trackingEnabled: true, paused: false, pausedUntil: nil, accessibilityTrusted: true,
                                             currentProject: "GODSEYE", currentConfidence: 0.9, frontmostApp: "Xcode"))
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return storage }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; body(&storage) }
}

private func shortSocketPath() throws -> (dir: URL, socket: URL) {
    let dir = try makeTempDir("ipc")
    return (dir, dir.appendingPathComponent("k.sock"))
}

@Suite("IPC", .serialized)
struct IPCTests {
    @Test func roundTripThroughARealSocket() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler())
        defer { server.stop() }
        #expect(mode(of: socket) == 0o600)

        let client = IPCClient(socketURL: socket)
        let request = IPCRequest(command: .note, argument: "remember the migration — “quotes” and\nnewlines")
        let response = try client.send(request, timeout: 5)
        #expect(response.ok && response.requestID == request.id)
        #expect(response.message == "echo:note:remember the migration — “quotes” and\nnewlines")
        #expect(response.status?.currentProject == "GODSEYE")

        for command in IPCCommand.allCases {                                 // one connection per request, many in a row
            let r = try client.send(IPCRequest(command: command), timeout: 5)
            #expect(r.message == "echo:\(command.rawValue):-")
        }
    }

    @Test func concurrentClientsAllGetTheirOwnAnswer() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler(delay: .milliseconds(20)))
        defer { server.stop() }

        // Clients block in read(2), so they run on GCD threads — never on the cooperative pool the server's tasks need.
        let results = LockedBox([Bool]())
        DispatchQueue.concurrentPerform(iterations: 12) { i in
            let req = IPCRequest(command: .status, argument: "n\(i)")
            let resp = try? IPCClient(socketURL: socket).send(req, timeout: 5)
            results.mutate { $0.append(resp?.requestID == req.id && resp?.message == "echo:status:n\(i)") }
        }
        let all = results.value
        #expect(all.count == 12 && all.allSatisfy { $0 })
    }

    @Test func missingSocketMeansAppNotRunning() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        #expect(throws: IPCError.appNotRunning) { try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 1) }
    }

    @Test func staleSocketFileMeansAppNotRunningAndIsReplacedOnStart() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        FileManager.default.createFile(atPath: socket.path, contents: Data("stale".utf8))
        #expect(throws: IPCError.appNotRunning) { try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 1) }

        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler())
        defer { server.stop() }
        #expect(try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 5).ok)
    }

    @Test func stoppingTheServerRemovesTheSocket() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler())
        try server.start(handler: EchoHandler())                              // idempotent
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        #expect(throws: IPCError.appNotRunning) { try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 1) }
        server.stop()                                                          // double stop is harmless
        try server.start(handler: EchoHandler())                              // and it can restart
        #expect(try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 5).ok)
        server.stop()
    }

    @Test func aSecondServerDoesNotStealALiveSocket() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let first = IPCServer(socketURL: socket)
        try first.start(handler: EchoHandler())
        defer { first.stop() }
        #expect(throws: IPCError.addressInUse) { try IPCServer(socketURL: socket).start(handler: EchoHandler()) }
        #expect(try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 5).ok)
    }

    @Test func slowHandlerTimesOutTheClient() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler(delay: .seconds(2)))
        defer { server.stop() }
        let started = Date()
        #expect(throws: IPCError.timeout) { try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 0.3) }
        #expect(Date().timeIntervalSince(started) < 1.5)
    }

    @Test func overlongSocketPathIsRejectedClearly() throws {
        let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 120) + ".sock")
        #expect(throws: IPCError.pathTooLong(long.path)) { try IPCClient(socketURL: long).send(IPCRequest(command: .ping), timeout: 1) }
        #expect(throws: IPCError.pathTooLong(long.path)) { try IPCServer(socketURL: long).start(handler: EchoHandler()) }
    }

    @Test func malformedRequestsGetAFailureResponseNotACrash() throws {
        let (dir, socket) = try shortSocketPath(); defer { remove(dir) }
        let server = IPCServer(socketURL: socket)
        try server.start(handler: EchoHandler())
        defer { server.stop() }

        let reply = try rawExchange(socket: socket, bytes: Data("this is not json\n".utf8))
        let response = try JSONDecoder.kineti.decode(IPCResponse.self, from: reply)
        #expect(!response.ok && response.message.contains("Malformed"))

        // Oversized request (> 1 MB without a newline) is refused, and the server keeps serving.
        let huge = Data(repeating: 0x41, count: 1_200_000)
        if let big = try? rawExchange(socket: socket, bytes: huge), !big.isEmpty,
           let r = try? JSONDecoder.kineti.decode(IPCResponse.self, from: big) {
            #expect(!r.ok)
        }
        #expect(try IPCClient(socketURL: socket).send(IPCRequest(command: .ping), timeout: 5).ok)
    }
}

/// Minimal POSIX client used to send bytes the typed client never would.
private func rawExchange(socket: URL, bytes: Data) throws -> Data {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(fd >= 0)
    defer { close(fd) }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socket.path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in path.enumerated() { raw[i] = b }
        raw[path.count] = 0
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) } }
    #expect(rc == 0)
    bytes.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
            let n = write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
            if n <= 0 { break }
            sent += n
        }
    }
    var out = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        out.append(contentsOf: buffer[0..<n])
        if out.last == 0x0A { break }
    }
    return out
}

// MARK: - Integration regressions (Opus)

@Suite("Inference temp-dir exclusion")
struct InferenceTempDirTests {
    @Test func temporaryDirectoryReposAreNotProjects() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kd-tmp-\(UUID().uuidString)/KlaD")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        #expect(ProjectInferenceEngine().discoverProject(forPath: root.path) == nil)
        #expect(ProjectInferenceEngine().infer(InferenceSignals(terminalDirectories: [root.path]), knownProjects: []).projectName == nil)
        #expect(ProjectInferenceEngine(ignoresTemporaryDirectories: false).discoverProject(forPath: root.path)?.name == "KlaD")
    }
}
