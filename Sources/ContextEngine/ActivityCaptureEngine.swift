// OPUS — ContextSwitch activity capture.
//
// Sources of truth (foreground only — never keystrokes, clipboard or pixels):
//   • NSWorkspace app activation, sleep/wake and session lock notifications
//   • one targeted AXObserver on the *frontmost* app for focused-window / title changes
//   • CGEventSource idle time (seconds since last input; no event contents are read)
//
// Produces closed `ActivityEvent` spans in the store, a live `ProjectInference`,
// and periodically re-clusters today's spans into `ActivitySession`s.
import AppKit
import ApplicationServices
import Foundation
import KinetiModels
import Observation

@MainActor
@Observable
public final class ActivityCaptureEngine {
    // Published state
    public private(set) var currentEvent: ActivityEvent?
    public private(set) var currentInference: ProjectInference = .none
    public private(set) var isRunning = false
    public private(set) var isIdle = false

    /// Called after spans or sessions change (AppState refreshes its timeline).
    @ObservationIgnored public var onActivityChanged: (() -> Void)?

    // Tunables
    public var idleThreshold: TimeInterval = 300
    public var sessionGap: TimeInterval = 600

    @ObservationIgnored private let store: any ContextStore
    @ObservationIgnored private let registry: any AppAdapterProviding
    @ObservationIgnored private let inference: any ProjectInferring
    @ObservationIgnored private let ax: AXWindowEngine
    @ObservationIgnored private let privacy: PrivacyController

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var heartbeat: Timer?
    @ObservationIgnored private var clusterTimer: Timer?
    @ObservationIgnored private var axObserver: AXObserver?
    @ObservationIgnored private var observedPID: pid_t = 0
    @ObservationIgnored private var pendingFocus: Task<Void, Never>?
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var knownProjects: [DetectedProject] = []

    public init(store: any ContextStore, registry: any AppAdapterProviding, inference: any ProjectInferring,
                ax: AXWindowEngine, privacy: PrivacyController) {
        self.store = store
        self.registry = registry
        self.inference = inference
        self.ax = ax
        self.privacy = privacy
    }

    // MARK: Lifecycle

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        knownProjects = (try? store.allProjects()) ?? []
        let ws = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, _ center: NotificationCenter = ws, _ body: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            })
        }
        on(NSWorkspace.didActivateApplicationNotification) { [weak self] in self?.scheduleFocusCheck() }
        on(NSWorkspace.willSleepNotification) { [weak self] in self?.enterAsleep() }
        on(NSWorkspace.screensDidSleepNotification) { [weak self] in self?.enterAsleep() }
        on(NSWorkspace.sessionDidResignActiveNotification) { [weak self] in self?.enterAsleep() }
        on(NSWorkspace.didWakeNotification) { [weak self] in self?.leaveAsleep() }
        on(NSWorkspace.screensDidWakeNotification) { [weak self] in self?.leaveAsleep() }
        on(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in self?.leaveAsleep() }

        heartbeat = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        clusterTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.recluster() }
        }
        scheduleFocusCheck()
    }

    public func stop() {
        closeCurrent()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll()
        heartbeat?.invalidate(); clusterTimer?.invalidate()
        heartbeat = nil; clusterTimer = nil
        detachAXObserver()
        isRunning = false
    }

    /// Re-evaluate after privacy changes (pause / resume / exclusions).
    public func privacyDidChange() {
        if privacy.isPaused {
            openSpan(ActivityEvent(kind: .paused, start: Date(), bundleID: "", appName: "Private Mode"))
            currentInference = .none
        } else if currentEvent?.kind == .paused {
            closeCurrent()
            scheduleFocusCheck()
        } else if let cur = currentEvent, cur.kind == .focus, !privacy.shouldRecord(bundleID: cur.bundleID) {
            closeCurrent()
        }
    }

    public func reloadProjects() { knownProjects = (try? store.allProjects()) ?? [] }

    // MARK: Focus tracking

    /// Debounce bursts of activation / title notifications.
    private func scheduleFocusCheck() {
        pendingFocus?.cancel()
        pendingFocus = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.recordFocus()
        }
    }

    private func recordFocus() async {
        guard isRunning, !asleep else { return }
        if privacy.isPaused {
            if currentEvent?.kind != .paused { privacyDidChange() }
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication, let bid = app.bundleIdentifier else { return }
        let pid = app.processIdentifier
        attachAXObserver(pid: pid)

        if WorkspaceRestorer.ignoredBundleIDs.contains(bid) || bid == "com.apple.ScreenSaver.Engine"
            || !privacy.shouldRecord(bundleID: bid) {
            // Excluded apps leave a gap rather than a record.
            closeCurrent()
            return
        }
        let info = RunningAppInfo(pid: pid, bundleID: bid, name: app.localizedName ?? bid,
                                  bundleURL: app.bundleURL, isActive: true, isHidden: app.isHidden)
        let window = await ax.focusedWindow(pid: pid)
        let rules = privacy.rules
        let adapter = registry.adapter(forBundleID: bid)
        let captured = window.map {
            CapturedWindow(bundleID: bid, appName: info.name, title: $0.title, absoluteFrame: $0.frame,
                           normalizedFrame: NormalizedRect(x: 0, y: 0, width: 1, height: 1), displayUUID: "",
                           documentPath: $0.documentPath, isFocused: true)
        }
        let live = await withTimeout(0.6, fallback: LiveAppContext.empty) {
            await adapter.liveContext(app: info, focusedWindow: captured, options: CaptureOptions(privacy: rules))
        }
        guard isRunning, !privacy.isPaused else { return }

        let draft = ActivityEvent(kind: .focus, start: Date(), bundleID: bid, appName: info.name,
                                  windowTitle: window?.title, documentPath: live.workspacePath ?? window?.documentPath,
                                  workingDirectory: live.workingDirectory, url: live.url)
        guard let event = privacy.sanitize(draft) else { closeCurrent(); return }

        if let cur = currentEvent, cur.kind == .focus, cur.bundleID == event.bundleID,
           cur.windowTitle == event.windowTitle, cur.documentPath == event.documentPath,
           cur.workingDirectory == event.workingDirectory, cur.url == event.url {
            return // same context; heartbeat extends it
        }
        var e = event
        e.projectName = updateInference(with: e)
        openSpan(e)
    }

    /// Infer from the new span plus the last few minutes of context; returns the project to stamp.
    private func updateInference(with event: ActivityEvent) -> String? {
        let now = Date()
        let recent = ((try? store.events(from: now.addingTimeInterval(-600), to: now)) ?? []) + [event]
        var signals = InferenceSignals(events: recent)
        if let doc = event.documentPath, registry.adapter(forBundleID: event.bundleID).capabilities.contains(.workspacePath) {
            signals.editorPaths.append(doc)
        }
        let result = inference.infer(signals, knownProjects: knownProjects)
        currentInference = result
        if let name = result.projectName, !knownProjects.contains(where: { $0.name == name }) {
            let project = DetectedProject(name: name, rootPath: result.projectRoot,
                                          colorHex: ProjectPalette.color(for: name), firstSeen: now, lastSeen: now)
            try? store.upsertProject(project)
            knownProjects.append(project)
        }
        return result.confidence >= 0.35 ? result.projectName : nil
    }

    // MARK: Spans

    private func openSpan(_ event: ActivityEvent) {
        closeCurrent()
        currentEvent = event
        try? store.upsertEvent(event)
        onActivityChanged?()
    }

    /// Close the open span at `now` (dropping sub-second blips).
    private func closeCurrent(at date: Date = Date()) {
        guard var cur = currentEvent else { return }
        cur.end = date
        currentEvent = nil
        if cur.duration < 1 && cur.kind == .focus { return }
        try? store.upsertEvent(cur)
        onActivityChanged?()
    }

    private func tick() {
        if privacy.expireIfNeeded() { privacyDidChange() }
        guard isRunning, !asleep else { return }
        let idleSeconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if idleSeconds >= idleThreshold {
            if !isIdle {
                isIdle = true
                let idleStart = Date().addingTimeInterval(-idleSeconds)
                closeCurrent(at: max(idleStart, currentEvent?.start ?? idleStart))
                openSpan(ActivityEvent(kind: .idle, start: idleStart, bundleID: "", appName: "Idle"))
            }
            return
        }
        if isIdle {
            isIdle = false
            closeCurrent()
            scheduleFocusCheck()
            return
        }
        // Heartbeat: persist the growing span so a crash loses at most ~20 s.
        if var cur = currentEvent {
            cur.end = Date()
            currentEvent = cur
            try? store.upsertEvent(cur)
        }
    }

    private func enterAsleep() {
        guard !asleep else { return }
        asleep = true
        closeCurrent()
        openSpan(ActivityEvent(kind: .asleep, start: Date(), bundleID: "", appName: "Asleep"))
    }

    private func leaveAsleep() {
        guard asleep else { return }
        asleep = false
        closeCurrent()
        scheduleFocusCheck()
    }

    // MARK: Sessions

    /// Re-cluster today's spans into sessions and persist them.
    public func recluster() {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let end = Date()
        guard let events = try? store.events(from: start, to: end), !events.isEmpty else { return }
        let sessions = inference.clusterSessions(events, knownProjects: knownProjects, gap: sessionGap)
        try? store.replaceSessions(from: start, to: end, with: sessions)
        onActivityChanged?()
    }

    // MARK: AXObserver (frontmost app only)

    private func attachAXObserver(pid: pid_t) {
        guard pid != observedPID else { return }
        detachAXObserver()
        guard AXWindowEngine.isTrusted() else { return }
        var observer: AXObserver?
        guard AXObserverCreate(pid, activityAXCallback, &observer) == .success, let observer else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, AXWindowEngine.messagingTimeout)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXFocusedWindowChangedNotification, kAXTitleChangedNotification, kAXMainWindowChangedNotification] {
            _ = AXObserverAddNotification(observer, app, n as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = observer
        observedPID = pid
    }

    private func detachAXObserver() {
        if let o = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
        }
        axObserver = nil
        observedPID = 0
    }

    fileprivate func axNotificationReceived() { scheduleFocusCheck() }
}

/// C callback — delivered on the main run loop (source added to CFRunLoopGetMain).
private func activityAXCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString,
                                _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let engine = Unmanaged<ActivityCaptureEngine>.fromOpaque(refcon).takeUnretainedValue()
    MainActor.assumeIsolated { engine.axNotificationReceived() }
}

/// Deterministic, pleasant project colours.
public enum ProjectPalette {
    public static let colors = [
        "#5E8BFF", "#36C2B4", "#F2A93B", "#E2557B", "#9B7BFF", "#4FC3F7",
        "#8BD45E", "#FF7A45", "#C77DDB", "#F25F5C", "#2EC4B6", "#FFD166",
    ]

    public static func color(for name: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in name.lowercased().utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return colors[Int(h % UInt64(colors.count))]
    }
}
