// OPUS — Main GUI entry: dashboard window, menu-bar agent, ⌘⇧K HUD, lifecycle hooks.
import AppKit
import KinetiEngine
import KinetiModels
import SwiftUI

@main
struct KinetiDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("KinetiDesk", id: "main") {
            MainDashboardView()
                .environment(delegate.state)
                .frame(minWidth: 980, minHeight: 640)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultSize(width: 1380, height: 880)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Session") {
                Button("Save Snapshot") { Task { await delegate.state.captureSnapshot(trigger: .manual) } }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button("Resume Where You Left Off…") { delegate.state.previewResumeLast() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Quick Command…") { delegate.hud?.toggle() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Divider()
                Button(delegate.state.privacy.isPrivateMode ? "Resume Recording" : "Pause Recording") {
                    delegate.state.privacy.togglePrivateMode()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            CommandGroup(after: .sidebar) {
                ForEach(Array(SidebarSection.allCases.enumerated()), id: \.element) { i, s in
                    Button(s.title) { delegate.state.section = s }
                        .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: .command)
                }
            }
        }

        MenuBarExtra {
            MenuBarContent().environment(delegate.state)
        } label: {
            Image(systemName: delegate.state.privacy.isPaused ? "square.split.2x2" : "square.split.2x2.fill")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    private(set) var hud: QuickCommandPanelController?
    private var hotKey: GlobalHotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Follows the system appearance; demo captures can pin one with --appearance light|dark.
        if let a = DemoMode.argument("appearance") {
            NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua)
        }
        state.start()
        let hud = QuickCommandPanelController(state: state)
        self.hud = hud
        if DemoMode.isActive {
            // No global hotkey in demo mode (the user's real copy may own it); size the window for captures.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.applyDemoWindowSize()
                if DemoMode.flag("hud") { hud.toggle() }
            }
            if DemoMode.flag("menubar") {
                // Open the menu-bar extra's menu, as a click would, so captures can show it.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { DemoMode.openStatusMenu() }
            }
            if let dir = DemoMode.argument("render") {
                let delay = Double(DemoMode.argument("render-delay") ?? "") ?? 2.5
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { DemoMode.renderWindows(to: dir) }
            }
        } else {
            hotKey = GlobalHotKey { [weak hud] in hud?.toggle() }
        }
    }

    /// Demo only: SwiftUI doesn't open the Window scene while the screen is locked (the app can't
    /// activate), so captures host the same root view in an AppKit window with toolbar bridging.
    private var demoWindow: NSWindow?
    private func ensureDemoWindow() -> NSWindow? {
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "KinetiDesk" }) { return w }
        let host = NSHostingView(rootView: MainDashboardView().environment(state).frame(minWidth: 980, minHeight: 640))
        host.sceneBridgingOptions = [.toolbars, .title]
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.identifier = NSUserInterfaceItemIdentifier("main")
        w.title = "KinetiDesk"
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.orderFrontRegardless()
        demoWindow = w
        return w
    }

    private func applyDemoWindowSize() {
        let parts = (DemoMode.argument("window") ?? "1440x900").split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, let screen = NSScreen.main, let w = ensureDemoWindow() else { return }
        let vf = screen.visibleFrame
        let size = CGSize(width: min(parts[0], vf.width), height: min(parts[1], vf.height))
        w.setFrame(CGRect(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2, width: size.width, height: size.height),
                   display: true)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if DemoMode.isActive { DemoMode.cleanUp(); return .terminateNow }
        // Save a final "On quit" snapshot (bounded) before exiting.
        guard !state.privacy.isPaused else { return .terminateNow }
        let state = self.state
        Task { @MainActor in
            _ = await withTimeout(3, fallback: false) {
                await state.captureSnapshot(trigger: .quit) != nil
            }
            state.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKey?.invalidate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openMainWindow() }
        return true
    }

    func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "KinetiDesk" }) {
            w.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - Menu bar

/// A real menu (NSMenu), not a popover: status, the two things you come here for, your workspaces,
/// recording controls. Keyboard-navigable and type-to-select like every other menu-bar extra.
struct MenuBarContent: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let p = state.privacy
        Text(statusLine)
        Divider()
        Button("Resume Where You Left Off…") { show(); state.previewResumeLast() }
            .disabled(state.latestSnapshot == nil)
        Button("Save Snapshot") { Task { await state.captureSnapshot(trigger: .manual) } }
        if !state.profiles.isEmpty {
            Divider()
            Section("Workspaces") {
                ForEach(state.profiles.prefix(8)) { profile in
                    Button { show(); state.previewRestore(profile) } label: {
                        Label(profile.name, systemImage: profile.symbol)
                    }
                }
            }
        }
        Divider()
        if p.isPaused {
            Button("Resume Recording") { p.resume() }
        } else {
            Menu("Pause Recording") {
                Button("For 15 Minutes") { p.pause(minutes: 15) }
                Button("For 1 Hour") { p.pause(minutes: 60) }
                Button("Until Tomorrow") { p.pauseUntilTomorrow() }
                Button("Until I Turn It Back On") { p.pause() }
            }
        }
        Divider()
        Button("Open KinetiDesk") { show() }
        Button("Quit KinetiDesk") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private var statusLine: String {
        let p = state.privacy
        if p.isPaused { return "Recording paused, \(Fmt.pause(p).lowercasedFirst)" }
        if let name = state.capture.currentInference.projectName { return "Recording, now in \(name)" }
        return "Recording"
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
