// OPUS — Central @Observable state. Owns every service and is the IPC request handler.
import AppKit
import Foundation
import KinetiAdapters
import KinetiEngine
import KinetiModels
import KinetiServices
import Observation
import SwiftUI
import ServiceManagement

enum SidebarSection: String, Hashable, CaseIterable, Identifiable {
    case resume, workspaces, timeline, projects, privacy
    var id: String { rawValue }

    var title: String {
        switch self {
        case .resume: "Resume"
        case .workspaces: "Workspaces"
        case .timeline: "Timeline"
        case .projects: "Projects"
        case .privacy: "Privacy"
        }
    }

    var symbol: String {
        switch self {
        case .resume: "arrow.uturn.backward.circle"
        case .workspaces: "macwindow.on.rectangle"
        case .timeline: "calendar.day.timeline.left"
        case .projects: "folder"
        case .privacy: "hand.raised"
        }
    }

    var subtitle: String {
        switch self {
        case .resume: "ContextSwitch"
        case .workspaces: "DeskState"
        case .timeline: "ContextSwitch"
        case .projects: "Inference"
        case .privacy: "Local-only"
        }
    }
}

/// Structured live progress for the restore sheet.
struct LiveRestore: Equatable {
    struct Windows: Equatable { var done: Int; var total: Int }
    var stage = "Starting…"
    var apps: [String: AppRestoreOutcome] = [:]
    var windows: [String: Windows] = [:]
}

enum RestoreFlow {
    case idle
    case preview(RestorePlan)
    case running(RestorePlan, LiveRestore)
    case finished(RestorationReport)

    var isActive: Bool { if case .idle = self { false } else { true } }
}

@MainActor
@Observable
final class AppState {
    // MARK: Services
    @ObservationIgnored let store: any ContextStore
    @ObservationIgnored let registry: any AppAdapterProviding
    @ObservationIgnored let inference: any ProjectInferring
    @ObservationIgnored let exporter: any ProfileExporting
    @ObservationIgnored let shellHooks: any ShellHookGenerating
    @ObservationIgnored let ax = AXWindowEngine()
    @ObservationIgnored let displayMonitor = DisplayTopologyMonitor()
    @ObservationIgnored private var ipcServer: (any IPCServing)?
    @ObservationIgnored private var timers: [Timer] = []
    @ObservationIgnored private var pendingSource: RestoreSource?
    let privacy: PrivacyController
    let capture: ActivityCaptureEngine
    @ObservationIgnored private(set) var restorer: WorkspaceRestorer

    // MARK: State
    var section: SidebarSection = .resume
    var profiles: [WorkspaceProfile] = []
    var snapshots: [ContextSnapshot] = []
    var projects: [DetectedProject] = []
    var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    var dayEvents: [ActivityEvent] = []
    var daySessions: [ActivitySession] = []
    var dayProjectTotals: [String: TimeInterval] = [:]
    var weekProjectTotals: [String: TimeInterval] = [:]
    var displays: [DisplayFingerprint] = []
    var accessibilityTrusted = AXWindowEngine.isTrusted()
    var restoreFlow: RestoreFlow = .idle
    var isCapturing = false
    var searchQuery = ""
    var searchResults: [SearchHit] = []
    var toast: String?
    var storageError: String?
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    var autoSnapshotMinutes = 30
    var lookInsideProtectedFolders = false
    var editingProfile: WorkspaceProfile?
    var ipcListening = false
    var showInspector = true
    var capturingProfile = false
    var captureName = ""
    // UI-only selection state (additive; not persisted).
    var selectedProfileID: UUID?
    var selectedSessionID: UUID?

    /// The source behind the restore sheet, so the preview can draw where windows will land.
    var restoreSource: RestoreSource? { pendingSource }

    func beginCaptureProfile() {
        captureName = ""
        capturingProfile = true
    }

    var latestSnapshot: ContextSnapshot? { snapshots.first }

    // MARK: Init

    init() {
        if DemoMode.isActive { DemoMode.prepareSandbox() }
        let store: any ContextStore
        do {
            store = try ContextDatabase(url: KinetiPaths.database)
        } catch {
            // Never crash on a bad database: fall back to a temporary store and say so.
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("kinetidesk-fallback.sqlite")
            store = (try? ContextDatabase(url: tmp)) ?? { fatalError("SQLite unavailable: \(error)") }()
            storageError = "Couldn't open \(KinetiPaths.database.path): \(error.localizedDescription). Using a temporary store."
        }
        self.store = store
        if DemoMode.isActive { DemoMode.seed(store) }
        registry = AppAdapterRegistry.standard()
        inference = ProjectInferenceEngine()
        exporter = ProfileExporter()
        shellHooks = ShellHookGenerator()

        let rules = store.value(PrivacyRules.self, forKey: SettingsKey.privacyRules) ?? .default
        var pausedUntil: Date?
        if let raw = try? store.string(forKey: SettingsKey.pausedUntil) {
            pausedUntil = raw == "indefinite" ? .distantFuture : ISO8601DateFormatter().date(from: raw)
        }
        privacy = PrivacyController(rules: rules, pausedUntil: pausedUntil)
        capture = ActivityCaptureEngine(store: store, registry: registry, inference: inference, ax: ax, privacy: privacy)
        restorer = WorkspaceRestorer(ax: ax, registry: registry)
        if let mins = Int((try? store.string(forKey: SettingsKey.autoSnapshotMinutes)) ?? "") { autoSnapshotMinutes = mins }
        lookInsideProtectedFolders = (try? store.string(forKey: SettingsKey.probeProtectedFolders)) == "1"
        ProtectedLocations.probingAllowed = lookInsideProtectedFolders
        displays = DemoMode.isActive ? DemoMode.currentDisplays : displayMonitor.displays
        if DemoMode.isActive { accessibilityTrusted = true }
    }

    /// Called once from the app delegate after launch.
    func start() {
        if DemoMode.isActive { startDemo(); return }
        privacy.onChange = { [weak self] rules, until in self?.persistPrivacy(rules, until) }
        capture.onActivityChanged = { [weak self] in self?.activityChanged() }
        displayMonitor.onChange = { [weak self] d in self?.displays = d }

        pruneEmptySnapshots()
        reloadAll()
        applyRetention()
        capture.start()
        if privacy.isPaused { capture.privacyDidChange() }
        startIPC()

        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollAccessibility() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoSnapshotTick() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyRetention() }
        })

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.captureSnapshot(trigger: .sleep) }
            }
        }

        if (try? store.string(forKey: SettingsKey.firstLaunchDone)) == nil {
            Task {
                await captureSnapshot(trigger: .firstLaunch, note: "Welcome to KinetiDesk — this is your first Live Session.")
                try? store.setString("1", forKey: SettingsKey.firstLaunchDone)
            }
        }
    }

    /// `--demo`: fictional data, no capture, no socket, no timers (see DemoMode).
    private func startDemo() {
        privacy.onChange = { [weak self] rules, _ in self?.store.setValue(rules, forKey: SettingsKey.privacyRules) }
        reloadAll()
        if let d = DemoMode.argument("day"), let off = Int(d) { selectDay(offset: off) }
        if let raw = DemoMode.argument("section"), let s = SidebarSection(rawValue: raw) { section = s }
        if let q = DemoMode.argument("search") { section = .timeline; searchQuery = q; runSearch() }
        if let name = DemoMode.argument("preview"), let p = profiles.first(where: { $0.name == name }) { previewRestore(p) }
        if let name = DemoMode.argument("edit"), let p = profiles.first(where: { $0.name == name }) {
            section = .workspaces; editingProfile = p
        }
        if DemoMode.flag("tour"), let p = profiles.first {
            // Scripted walk-through for the README GIF: briefing → workspaces → preview → restore → report.
            Task {
                func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
                await wait(1.8); section = .workspaces
                await wait(1.8); previewRestore(p)
                await wait(2.4); await executeRestore()
            }
        }
        if let name = DemoMode.argument("restore"), let p = profiles.first(where: { $0.name == name }) {
            previewRestore(p)
            Task {
                try? await Task.sleep(nanoseconds: UInt64((Double(DemoMode.argument("restore-delay") ?? "") ?? 0.8) * 1e9))
                await executeRestore()
            }
        }
    }

    /// Real desktop, or the fictional one in demo mode.
    private func desktopCapture() async -> DesktopCapture {
        DemoMode.isActive ? DemoMode.desktopCapture() : await restorer.captureDesktop(privacy: privacy.rules)
    }

    func shutdown() {
        capture.stop()
        ipcServer?.stop()
        timers.forEach { $0.invalidate() }
    }

    // MARK: Loading

    func reloadAll() {
        profiles = ((try? store.allProfiles()) ?? []).sorted { $0.updatedAt > $1.updatedAt }
        snapshots = (try? store.recentSnapshots(limit: 60)) ?? []
        projects = (try? store.allProjects()) ?? []
        refreshTimeline()
    }

    func refreshTimeline() {
        let cal = Calendar.current
        let start = cal.startOfDay(for: selectedDay)
        let end = cal.date(byAdding: .day, value: 1, to: start) ?? start
        dayEvents = ((try? store.events(from: start, to: end)) ?? []).sorted { $0.start < $1.start }
        if let cur = capture.currentEvent, cal.isDate(cur.start, inSameDayAs: start) {
            var live = cur
            live.end = Date()
            dayEvents.removeAll { $0.id == cur.id }
            dayEvents.append(live)
        }
        daySessions = ((try? store.sessions(from: start, to: end)) ?? []).sorted { $0.start < $1.start }
        dayProjectTotals = (try? store.projectTotals(from: start, to: end)) ?? [:]
        let weekStart = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: Date())) ?? start
        weekProjectTotals = (try? store.projectTotals(from: weekStart, to: Date())) ?? [:]
    }

    private var lastActivityRefresh = Date.distantPast
    private func activityChanged() {
        // Coalesce: the timeline doesn't need sub-second refreshes.
        guard Date().timeIntervalSince(lastActivityRefresh) > 1.5 else { return }
        lastActivityRefresh = Date()
        if Calendar.current.isDateInToday(selectedDay) { refreshTimeline() }
        projects = (try? store.allProjects()) ?? projects
    }

    func selectDay(offset: Int) {
        let cal = Calendar.current
        guard let d = cal.date(byAdding: .day, value: offset, to: selectedDay), d <= Date() else { return }
        selectedDay = cal.startOfDay(for: d)
        refreshTimeline()
    }

    // MARK: Capture

    @discardableResult
    func captureSnapshot(trigger: SnapshotTrigger, note: String? = nil) async -> ContextSnapshot? {
        if trigger == .automatic && privacy.isPaused { return nil }
        // A locked screen hides every window: never let a capture replace "where you left off" with nothing.
        if !DemoMode.isActive && ScreenLock.isLocked { return nil }
        isCapturing = true
        defer { isCapturing = false }
        let desk = await desktopCapture()
        // Background captures that see nothing (all apps hidden, or the screen locked mid-capture) are dropped.
        if desk.apps.isEmpty && trigger != .manual && trigger != .hud && trigger != .cli { return nil }
        let snapProbe = ContextSnapshot(trigger: trigger, label: "", apps: desk.apps, windows: desk.windows)
        let inferred = inference.infer(InferenceSignals(snapshot: snapProbe), knownProjects: projects)
        let label = [inferred.projectName, Fmt.dayAndTime(desk.capturedAt)].compactMap { $0 }.joined(separator: " · ")
        let snap = ContextSnapshot(
            capturedAt: desk.capturedAt, trigger: trigger, label: label,
            projectName: inferred.projectName, projectConfidence: inferred.projectName == nil ? nil : inferred.confidence,
            evidence: inferred.evidence, stickyNote: note?.isEmpty == true ? nil : note,
            frontmostBundleID: desk.frontmostBundleID, apps: desk.apps, windows: desk.windows, displays: desk.displays
        )
        do {
            try store.saveSnapshot(snap)
            if let name = inferred.projectName, !projects.contains(where: { $0.name == name }) {
                try store.upsertProject(DetectedProject(name: name, rootPath: inferred.projectRoot,
                                                        colorHex: ProjectPalette.color(for: name)))
                capture.reloadProjects()
            }
        } catch {
            flash("Couldn't save snapshot: \(error.localizedDescription)")
        }
        snapshots = (try? store.recentSnapshots(limit: 60)) ?? snapshots
        projects = (try? store.allProjects()) ?? projects
        if trigger == .manual || trigger == .hud { flash("Snapshot saved with \(Fmt.count(desk.apps.count, "app")) and \(Fmt.count(desk.windows.count, "window"))") }
        return snap
    }

    /// Capture the current desktop as a profile (updates an existing profile with the same name).
    @discardableResult
    func captureProfile(named name: String) async -> WorkspaceProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !DemoMode.isActive && ScreenLock.isLocked { return nil }
        isCapturing = true
        defer { isCapturing = false }
        let desk = await desktopCapture()
        var profile = (try? store.profile(named: trimmed)).flatMap { $0?.name.caseInsensitiveCompare(trimmed) == .orderedSame ? $0 : nil }
            ?? WorkspaceProfile(name: trimmed, colorHex: ProjectPalette.color(for: trimmed))
        profile.apps = desk.apps
        profile.windows = desk.windows
        profile.displays = desk.displays
        profile.updatedAt = Date()
        if profile.projectName == nil {
            let snapProbe = ContextSnapshot(trigger: .manual, label: "", apps: desk.apps, windows: desk.windows)
            profile.projectName = inference.infer(InferenceSignals(snapshot: snapProbe), knownProjects: projects).projectName
        }
        save(profile)
        flash("Saved “\(profile.name)” with \(Fmt.count(desk.apps.count, "app")) and \(Fmt.count(desk.windows.count, "window"))")
        return profile
    }

    func promote(_ snapshot: ContextSnapshot, name: String) {
        let p = snapshot.promoteToProfile(name: name, colorHex: ProjectPalette.color(for: snapshot.projectName ?? name))
        save(p)
        section = .workspaces
        flash("Saved as workspace “\(name)”")
    }

    func save(_ profile: WorkspaceProfile) {
        do {
            try store.saveProfile(profile)
        } catch {
            flash("Couldn't save the workspace: \(error.localizedDescription)")
        }
        profiles = ((try? store.allProfiles()) ?? profiles).sorted { $0.updatedAt > $1.updatedAt }
    }

    func delete(_ profile: WorkspaceProfile) {
        try? store.deleteProfile(id: profile.id)
        profiles.removeAll { $0.id == profile.id }
    }

    func delete(_ snapshot: ContextSnapshot) {
        try? store.deleteSnapshot(id: snapshot.id)
        snapshots.removeAll { $0.id == snapshot.id }
    }

    func updateNote(_ snapshot: ContextSnapshot, note: String) {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try? store.updateSnapshotNote(id: snapshot.id, note: n.isEmpty ? nil : n)
        if let i = snapshots.firstIndex(where: { $0.id == snapshot.id }) { snapshots[i].stickyNote = n.isEmpty ? nil : n }
    }

    // MARK: Restore

    func previewRestore(_ profile: WorkspaceProfile) { beginPreview(RestoreSource(profile: profile)) }
    func previewRestore(_ snapshot: ContextSnapshot) { beginPreview(RestoreSource(snapshot: snapshot)) }

    func previewResumeLast() {
        guard let s = latestSnapshot else { flash("Nothing saved yet. Save a snapshot first."); return }
        previewRestore(s)
    }

    private func beginPreview(_ source: RestoreSource) {
        pendingSource = source
        restoreFlow = .preview(DemoMode.isActive ? DemoMode.plan(for: source, registry: registry) : restorer.plan(for: source))
    }

    func toggleItem(_ id: UUID) {
        guard case .preview(var plan) = restoreFlow, let i = plan.items.firstIndex(where: { $0.id == id }) else { return }
        plan.items[i].isEnabled.toggle()
        restoreFlow = .preview(plan)
    }

    func executeRestore() async {
        guard case .preview(let plan) = restoreFlow, let source = pendingSource else { return }
        restoreFlow = .running(plan, LiveRestore())
        let report = await performRestore(source, plan: plan) { [weak self] p in
            guard let self, case .running(let pl, var live) = self.restoreFlow else { return }
            switch p {
            case .stage(let s): live.stage = s
            case .app(let name, let outcome): live.apps[name] = outcome
            case .windows(let name, let done, let total):
                live.stage = "Arranging windows"
                live.windows[name] = .init(done: done, total: total)
            }
            withAnimation(.easeOut(duration: 0.2)) { self.restoreFlow = .running(pl, live) }
        }
        restoreFlow = .finished(report)
    }

    /// Shared by the UI (after preview) and IPC (no preview).
    func performRestore(_ source: RestoreSource, plan: RestorePlan,
                        progress: (@MainActor (RestoreProgress) -> Void)? = nil) async -> RestorationReport {
        let report = DemoMode.isActive
            ? await DemoMode.simulateRestore(source, plan: plan, progress: progress ?? { _ in })
            : await restorer.restore(source, plan: plan, privacy: privacy.rules, progress: progress)
        try? store.saveReport(report)
        if source.kind == .profile, var p = profiles.first(where: { $0.id == source.id }) {
            p.lastRestoredAt = Date()
            save(p)
        }
        return report
    }

    func dismissRestore() {
        restoreFlow = .idle
        pendingSource = nil
    }

    // MARK: Timeline / projects

    func overrideProject(session: ActivitySession, project: String?) {
        try? store.setSessionProject(id: session.id, projectName: project)
        if let name = project, !projects.contains(where: { $0.name == name }) {
            try? store.upsertProject(DetectedProject(name: name, colorHex: ProjectPalette.color(for: name)))
            capture.reloadProjects()
        }
        projects = (try? store.allProjects()) ?? projects
        refreshTimeline()
    }

    func updateProject(_ project: DetectedProject) {
        try? store.upsertProject(project)
        projects = (try? store.allProjects()) ?? projects
        capture.reloadProjects()
    }

    func recluster() {
        capture.recluster()
        refreshTimeline()
    }

    func runSearch() {
        let q = searchQuery.trimmingCharacters(in: .whitespaces)
        searchResults = q.isEmpty ? [] : ((try? store.search(q, limit: 40)) ?? []).sorted { $0.date > $1.date }
    }

    // MARK: Privacy

    private func persistPrivacy(_ rules: PrivacyRules, _ until: Date?) {
        store.setValue(rules, forKey: SettingsKey.privacyRules)
        let raw: String? = until.map { $0 == .distantFuture ? "indefinite" : ISO8601DateFormatter().string(from: $0) }
        try? store.setString(raw, forKey: SettingsKey.pausedUntil)
        capture.privacyDidChange()
    }

    /// Background snapshots that recorded nothing (taken while the screen was locked by older builds)
    /// carry no information and push real sessions out of view. Snapshots with a note are always kept.
    private func pruneEmptySnapshots() {
        for s in (try? store.recentSnapshots(limit: 500)) ?? []
        where s.apps.isEmpty && s.windows.isEmpty && (s.stickyNote ?? "").isEmpty
            && (s.trigger == .automatic || s.trigger == .sleep || s.trigger == .quit) {
            try? store.deleteSnapshot(id: s.id)
        }
    }

    func applyRetention() {
        if let cutoff = privacy.retentionCutoff { _ = try? store.purgeActivity(olderThan: cutoff) }
    }

    func wipeAllHistory() {
        do {
            try store.wipeAllHistory()
            flash("History erased")
        } catch {
            flash("Couldn't erase history: \(error.localizedDescription)")
        }
        reloadAll()
    }

    func excludeAndForget(bundleID: String) {
        privacy.exclude(bundleID: bundleID)
        _ = try? store.deleteActivity(bundleID: bundleID)
        refreshTimeline()
    }

    /// Off by default so KinetiDesk never triggers macOS's Desktop / Documents / Downloads prompts.
    func setLookInsideProtectedFolders(_ on: Bool) {
        lookInsideProtectedFolders = on
        ProtectedLocations.probingAllowed = on
        try? store.setString(on ? "1" : nil, forKey: SettingsKey.probeProtectedFolders)
    }

    func setAutoSnapshot(minutes: Int) {
        autoSnapshotMinutes = minutes
        try? store.setString(String(minutes), forKey: SettingsKey.autoSnapshotMinutes)
    }

    @ObservationIgnored private var lastAutoSnapshot = Date()
    private func autoSnapshotTick() {
        guard autoSnapshotMinutes > 0, !privacy.isPaused,
              Date().timeIntervalSince(lastAutoSnapshot) >= Double(autoSnapshotMinutes * 60) else { return }
        lastAutoSnapshot = Date()
        Task { await captureSnapshot(trigger: .automatic) }
    }

    // MARK: System integration

    func requestAccessibility() {
        _ = AXWindowEngine.isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func pollAccessibility() {
        guard !DemoMode.isActive else { return }
        let now = AXWindowEngine.isTrusted()
        if now != accessibilityTrusted {
            accessibilityTrusted = now
            if now { flash("Window control is on. Windows will move back into place.") }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            flash("Couldn't change Open at Login: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func flash(_ message: String) {
        toast = message
        let current = message
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self?.toast == current { self?.toast = nil }
        }
    }

    func status() -> AppStatus {
        AppStatus(trackingEnabled: privacy.rules.trackingEnabled, paused: privacy.isPaused,
                  pausedUntil: privacy.pausedUntil == .distantFuture ? nil : privacy.pausedUntil,
                  accessibilityTrusted: accessibilityTrusted, currentProject: capture.currentInference.projectName,
                  currentConfidence: capture.currentInference.projectName == nil ? nil : capture.currentInference.confidence,
                  frontmostApp: capture.currentEvent?.appName)
    }

    // MARK: IPC

    private func startIPC() {
        let server = IPCServer(socketURL: KinetiPaths.socket)
        do {
            try server.start(handler: AppIPCHandler(state: self))
            ipcServer = server
            ipcListening = true
        } catch IPCError.addressInUse {
            ipcListening = false
            storageError = (storageError.map { $0 + "\n" } ?? "")
                + "Another KinetiDesk instance already owns the kdesk socket — quit it to use the CLI with this one."
        } catch {
            ipcListening = false
            storageError = (storageError.map { $0 + "\n" } ?? "") + "kdesk socket unavailable: \(error.localizedDescription)"
        }
    }

    func handleIPC(_ r: IPCRequest) async -> IPCResponse {
        switch r.command {
        case .ping:
            return IPCResponse(requestID: r.id, ok: true, message: "pong")
        case .status:
            return IPCResponse(requestID: r.id, ok: true, message: privacy.pauseDescription, status: status())
        case .profileList:
            return IPCResponse(requestID: r.id, ok: true, message: "\(profiles.count) profiles",
                               profiles: profiles.map(\.summary))
        case .profileCapture:
            guard let name = r.argument, !name.isEmpty else { return .failure(r, "Usage: kdesk profile capture <name>") }
            guard let p = await captureProfile(named: name) else {
                return .failure(r, ScreenLock.isLocked ? "The screen is locked, so there are no windows to capture. Unlock and try again." : "Capture failed")
            }
            return IPCResponse(requestID: r.id, ok: true,
                               message: "Captured “\(p.name)” — \(p.apps.count) apps, \(p.windows.count) windows",
                               profiles: [p.summary])
        case .profileRestore:
            guard let name = r.argument, let p = try? store.profile(named: name) else {
                return .failure(r, "No profile named “\(r.argument ?? "")”")
            }
            let source = RestoreSource(profile: p)
            let report = await performRestore(source, plan: restorer.plan(for: source))
            return IPCResponse(requestID: r.id, ok: true, message: report.headline, report: report)
        case .profileDelete:
            // Exact (case-insensitive) names only — deleting must never resolve a prefix.
            guard let name = r.argument,
                  let p = profiles.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                return .failure(r, "No profile named exactly “\(r.argument ?? "")”")
            }
            delete(p)
            return IPCResponse(requestID: r.id, ok: true, message: "Deleted profile “\(p.name)”")
        case .contextLast:
            guard let s = latestSnapshot else { return .failure(r, "No snapshots yet") }
            return IPCResponse(requestID: r.id, ok: true, message: s.label, snapshot: s)
        case .snapshotList:
            let n = Int(r.argument ?? "") ?? 10
            return IPCResponse(requestID: r.id, ok: true, message: "\(min(n, snapshots.count)) snapshots",
                               snapshots: snapshots.prefix(n).map(\.summary))
        case .resume:
            guard let s = latestSnapshot else { return .failure(r, "No snapshot to resume") }
            let source = RestoreSource(snapshot: s)
            let report = await performRestore(source, plan: restorer.plan(for: source))
            return IPCResponse(requestID: r.id, ok: true, message: report.headline, snapshot: s, report: report)
        case .pause:
            privacy.pause(minutes: r.argument.flatMap { Int($0) })
            return IPCResponse(requestID: r.id, ok: true, message: privacy.pauseDescription, status: status())
        case .unpause:
            privacy.resume()
            return IPCResponse(requestID: r.id, ok: true, message: "Tracking resumed", status: status())
        case .note:
            guard let text = r.argument, !text.isEmpty else { return .failure(r, "Usage: kdesk note \"<text>\"") }
            guard let s = await captureSnapshot(trigger: .cli, note: text) else {
                return .failure(r, ScreenLock.isLocked ? "The screen is locked, so there is nothing to capture. Unlock and try again." : "Capture failed")
            }
            return IPCResponse(requestID: r.id, ok: true, message: "Saved note with snapshot “\(s.label)”", snapshot: s)
        }
    }
}

/// Bridges the Sendable IPC protocol to the main-actor state.
final class AppIPCHandler: IPCRequestHandler {
    let state: AppState
    init(state: AppState) { self.state = state }
    func handle(_ request: IPCRequest) async -> IPCResponse { await state.handleIPC(request) }
}
