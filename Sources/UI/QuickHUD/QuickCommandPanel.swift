// The ⇧⌘K quick command panel (non-activating NSPanel, in the manner of Spotlight and Raycast)
// plus the Carbon global hotkey.
//
// Type a note and hit ⏎ to save it with a snapshot before closing the lid, type a
// workspace name to restore it, or pick "Private Mode" / "Resume last session".
import AppKit
import Carbon.HIToolbox
import KinetiModels
import SwiftUI

// MARK: - Global hotkey (no Accessibility permission needed)

@MainActor
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: @MainActor () -> Void

    /// Default: ⌘⇧K.
    init(keyCode: UInt32 = UInt32(kVK_ANSI_K), modifiers: UInt32 = UInt32(cmdKey | shiftKey),
         action: @escaping @MainActor () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hk = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { hk.action() }
            return noErr
        }, 1, &spec, refcon, &handler)
        let id = EventHotKeyID(signature: OSType(0x4B444B53), id: 1) // 'KDKS'
        RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }

    func invalidate() {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        ref = nil
        handler = nil
    }
}

// MARK: - Panel

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}

@MainActor
final class QuickCommandPanelController {
    private let panel: HUDPanel
    private let model: QuickCommandModel

    init(state: AppState) {
        model = QuickCommandModel(state: state)
        panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: QuickCommandView.size.width, height: QuickCommandView.size.height),
                         styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                         backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        model.close = { [weak panel] in panel?.orderOut(nil) }
        let host = NSHostingView(rootView: QuickCommandView(model: model).environment(state))
        host.wantsLayer = true
        panel.contentView = host
    }

    func toggle() {
        if panel.isVisible { panel.orderOut(nil); return }
        model.reset()
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: vf.midX - panel.frame.width / 2, y: vf.minY + vf.height * 0.62))
        }
        panel.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Model

@MainActor
@Observable
final class QuickCommandModel {
    struct Command: Identifiable {
        let id: String
        let group: String
        let symbol: String
        /// Workspace colour: drawn as the workspace's glyph instead of a plain symbol.
        var colorHex: String? = nil
        let title: String
        let detail: String
        /// What Return does, shown in the footer: "Restore", "Save note", "Open".
        let action: String
        let run: @MainActor () -> Void
    }

    let state: AppState
    var query = ""
    var selection = 0
    @ObservationIgnored var close: () -> Void = {}

    init(state: AppState) { self.state = state }

    func reset() { query = ""; selection = 0 }

    var commands: [Command] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let lower = q.lowercased()
        let restoreQuery = lower.hasPrefix("restore ") ? String(lower.dropFirst(8)) : lower
        var out: [Command] = []

        if !q.isEmpty && !lower.hasPrefix("restore ") {
            out.append(Command(id: "note", group: "Note", symbol: "square.and.pencil", title: "Save “\(q)” as a note",
                               detail: "Saves this session with your note", action: "Save Note") { [state] in
                Task { await state.captureSnapshot(trigger: .hud, note: q) }
            })
        }
        for p in state.profiles where q.isEmpty || p.name.lowercased().contains(restoreQuery) {
            let detail = p.lastRestoredAt.map { "Restored \(Fmt.relative($0))" } ?? Fmt.count(p.apps.count, "app")
            out.append(Command(id: "p-\(p.id)", group: "Workspaces", symbol: p.symbol, colorHex: p.colorHex, title: p.name,
                               detail: detail, action: "Restore") { [state] in
                state.previewRestore(p)
                NSApp.activate(ignoringOtherApps: true)
            })
        }
        let fixed: [Command] = [
            Command(id: "resume", group: "Commands", symbol: "clock.arrow.circlepath", title: "Resume where you left off",
                    detail: state.latestSnapshot.map { s in
                        (s.projectName.map { "\($0), " } ?? "") + Fmt.dayAndTime(s.capturedAt).lowercasedFirst
                    } ?? "Nothing saved yet", action: "Resume") { [state] in
                state.previewResumeLast()
                NSApp.activate(ignoringOtherApps: true)
            },
            Command(id: "capture", group: "Commands", symbol: "camera.viewfinder", title: "Save snapshot",
                    detail: "Remember what you're doing now", action: "Save") { [state] in
                Task { await state.captureSnapshot(trigger: .hud) }
            },
            Command(id: "private", group: "Commands", symbol: state.privacy.isPrivateMode ? "record.circle" : "pause.circle",
                    title: state.privacy.isPrivateMode ? "Resume recording" : "Pause recording",
                    detail: state.privacy.isPrivateMode ? "Private Mode is on" : "Private Mode, until you turn it off",
                    action: state.privacy.isPrivateMode ? "Resume" : "Pause") { [state] in
                state.privacy.togglePrivateMode()
            },
            Command(id: "open", group: "Commands", symbol: "macwindow", title: "Open KinetiDesk", detail: "Show the main window",
                    action: "Open") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }?.makeKeyAndOrderFront(nil)
            },
        ]
        out += fixed.filter { q.isEmpty || $0.title.lowercased().contains(lower) }
        return out
    }

    func run(_ index: Int? = nil) {
        let list = commands
        let i = index ?? selection
        guard list.indices.contains(i) else { return }
        list[i].run()
        close()
    }

    func move(_ delta: Int) {
        let n = commands.count
        guard n > 0 else { return }
        selection = min(max(0, selection + delta), n - 1)
    }
}

// MARK: - View

struct QuickCommandView: View {
    static let size = CGSize(width: 680, height: 452)
    @Bindable var model: QuickCommandModel
    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var pixel

    var body: some View {
        let commands = model.commands
        VStack(spacing: 0) {
            HStack(spacing: Space.s) {
                Image(systemName: "magnifyingglass").font(.title2).foregroundStyle(.secondary)
                TextField("Restore a workspace, run a command or type a note", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(.title, weight: .regular))
                    .focused($focused)
                    .onSubmit { model.run() }
                    .onKeyPress(.downArrow) { model.move(1); return .handled }
                    .onKeyPress(.upArrow) { model.move(-1); return .handled }
                    .onKeyPress(.escape) { model.close(); return .handled }
                    .onChange(of: model.query) { _, _ in model.selection = 0 }
            }
            .padding(.horizontal, Space.l)
            .frame(height: 60)
            Hairline()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(commands.enumerated()), id: \.element.id) { i, c in
                            if i == 0 || commands[i - 1].group != c.group {
                                Text(c.group).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                    .padding(.horizontal, Space.s).padding(.top, i == 0 ? Space.xxs : Space.s).padding(.bottom, Space.xxs)
                            }
                            row(c, selected: i == model.selection).id(i)
                                .onTapGesture { model.run(i) }
                                .onHover { if $0 { model.selection = i } }
                        }
                        if commands.isEmpty {
                            Text("No matches").font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.top, Space.xl)
                        }
                    }
                    .padding(Space.xs)
                }
                .scrollIndicators(.never)
                .onChange(of: model.selection) { _, s in proxy.scrollTo(s) }
            }
            Hairline()
            footer(commands.indices.contains(model.selection) ? commands[model.selection].action : nil)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: KTheme.radiusPanel + 2, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: KTheme.radiusPanel + 2, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1 / pixel))
        .onAppear { focused = true }
    }

    private func footer(_ action: String?) -> some View {
        let paused = model.state.privacy.isPaused
        return HStack(spacing: Space.xs) {
            Circle().fill(paused ? KTheme.warning : KTheme.success).frame(width: 7, height: 7)
            Text(paused ? "Recording paused" : (model.state.capture.currentInference.projectName.map { "Recording, now in \($0)" } ?? "Recording"))
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            if let action {
                Text(action).font(.callout.weight(.medium))
                keycap("return")
            }
        }
        .padding(.horizontal, Space.m)
        .frame(height: 40)
    }

    private func keycap(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 18)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(KTheme.wash(0.1)))
    }

    private func row(_ c: QuickCommandModel.Command, selected: Bool) -> some View {
        HStack(spacing: Space.s) {
            Group {
                if let hex = c.colorHex {
                    ProfileGlyph(symbol: c.symbol, colorHex: hex, size: 24)
                } else {
                    Image(systemName: c.symbol).font(.body).foregroundStyle(.secondary).frame(width: 24, height: 24)
                }
            }
            Text(c.title).lineLimit(1).layoutPriority(1)
            Text(c.detail).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: Space.xs)
        }
        .padding(.horizontal, Space.xs)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? KTheme.wash(0.1) : .clear))
        .contentShape(Rectangle())
    }
}
