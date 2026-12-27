// Workspaces: a source list on the left (like Mail or Notes), and the selected workspace drawn
// large on the right, its desk first, with one Restore button and a plain account of what reopens.
import AppKit
import KinetiModels
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceGridView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.profiles.isEmpty {
            emptyState
        } else {
            HStack(spacing: 0) {
                WorkspaceList()
                    .frame(width: 270)
                Hairline(vertical: true)
                if let p = selected {
                    WorkspaceDetail(profile: p)
                        .id(p.id)
                } else {
                    ContentUnavailableView("No workspace selected", systemImage: "macwindow.on.rectangle",
                                           description: Text("Choose a workspace on the left."))
                }
            }
            .onAppear { ensureSelection() }
            .onChange(of: state.profiles.map(\.id)) { _, _ in ensureSelection() }
        }
    }

    private var selected: WorkspaceProfile? {
        state.profiles.first { $0.id == state.selectedProfileID } ?? state.profiles.first
    }

    private func ensureSelection() {
        if state.selectedProfileID == nil || !state.profiles.contains(where: { $0.id == state.selectedProfileID }) {
            state.selectedProfileID = state.profiles.first?.id
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No workspaces yet", systemImage: "macwindow.on.rectangle")
        } description: {
            Text("Arrange your apps the way you like them, then save the desktop as a workspace. You can also save any past session from Resume.")
        } actions: {
            Button("Save Desktop as Workspace…") { state.beginCaptureProfile() }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - List

private struct WorkspaceList: View {
    @Environment(AppState.self) private var state

    var body: some View {
        List(selection: Binding(get: { state.selectedProfileID }, set: { state.selectedProfileID = $0 })) {
            ForEach(state.profiles) { p in
                HStack(spacing: Space.s - 2) {
                    ProfileGlyph(symbol: p.symbol, colorHex: p.colorHex, size: 28)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.name).lineLimit(1)
                        Text(detail(p)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(.vertical, 3)
                .tag(p.id)
                .contextMenu { WorkspaceActions(profile: p) }
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(KTheme.bg)
        .contextMenu(forSelectionType: UUID.self) { _ in } primaryAction: { ids in
            if let id = ids.first, let p = state.profiles.first(where: { $0.id == id }) { state.previewRestore(p) }
        }
    }

    private func detail(_ p: WorkspaceProfile) -> String {
        let apps = Fmt.count(p.apps.count, "app")
        if let last = p.lastRestoredAt { return "\(apps), restored \(Fmt.relative(last))" }
        return "\(apps), not restored yet"
    }
}

/// The same actions everywhere a workspace appears (context menus and the More menu).
struct WorkspaceActions: View {
    @Environment(AppState.self) private var state
    let profile: WorkspaceProfile
    @ViewState private var confirmDelete = false

    var body: some View {
        Button("Restore…") { state.previewRestore(profile) }
        Button("Edit…") { state.editingProfile = profile }
        Button("Update from Current Desktop") { Task { await state.captureProfile(named: profile.name) } }
        Divider()
        Button("Export…") { WorkspaceExport.run(profile, state: state) }
        Button("Copy Terminal Command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("kdesk profile restore \"\(profile.name)\"", forType: .string)
            state.flash("Copied the kdesk command")
        }
        Divider()
        Button("Delete…", role: .destructive) { WorkspaceExport.confirmDelete(profile, state: state) }
    }
}

@MainActor
enum WorkspaceExport {
    static func run(_ profile: WorkspaceProfile, state: AppState) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(profile.name).kinetidesk.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try state.exporter.export(profile).write(to: url, options: .atomic)
            state.flash("Exported to \(url.lastPathComponent)")
        } catch {
            state.flash("Couldn't export: \(error.localizedDescription)")
        }
    }

    /// A standard warning alert; menus can't host SwiftUI confirmation dialogs reliably.
    static func confirmDelete(_ profile: WorkspaceProfile, state: AppState) {
        let alert = NSAlert()
        alert.messageText = "Delete “\(profile.name)”?"
        alert.informativeText = "This removes the workspace. Your apps and files aren't touched."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn { state.delete(profile) }
    }
}

// MARK: - Detail

private struct WorkspaceDetail: View {
    @Environment(AppState.self) private var state
    let profile: WorkspaceProfile

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                header
                DeskWell(displays: profile.displays, maxHeight: 380) {
                    MonitorLayoutPreview(displays: profile.displays, windows: profile.windows, connected: state.displays,
                                         tint: Color(hex: profile.colorHex))
                }
                if !state.accessibilityTrusted { AccessibilityBanner() }
                VStack(alignment: .leading, spacing: Space.xs) {
                    SectionLabel(text: "What reopens", trailing: Fmt.count(profile.apps.count, "app"))
                    KGroup {
                        ForEach(Array(profile.apps.enumerated()), id: \.element.id) { i, app in
                            AppSummaryRow(app: app, windows: profile.windows(for: app.bundleID).count)
                            if i < profile.apps.count - 1 { KRowDivider(inset: Space.s + 24 + Space.s) }
                        }
                    }
                    if profile.hideOtherApps {
                        Label("Other apps are hidden when this workspace is restored.", systemImage: "eye.slash")
                            .font(.callout).foregroundStyle(.secondary).padding(.horizontal, Space.xxs)
                    }
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            titleRow
            if !profile.notes.isEmpty { NoteQuote(text: profile.notes) }
        }
    }

    private var titleRow: some View {
        HStack(alignment: .center, spacing: Space.s) {
            ProfileGlyph(symbol: profile.symbol, colorHex: profile.colorHex, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).font(.title.bold()).lineLimit(1).truncationMode(.tail)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: Space.m)
            Button("Edit…") { state.editingProfile = profile }
                .controlSize(.large)
                .fixedSize()
            Menu {
                WorkspaceActions(profile: profile)
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .controlSize(.large)
            .fixedSize()
            .help("More actions")
            Button("Restore…") { state.previewRestore(profile) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .fixedSize()
                .keyboardShortcut(.return, modifiers: [.command])
                .help("Preview what will reopen, then restore it (⌘↩)")
        }
    }

    private var subtitle: String {
        var parts = ["\(Fmt.count(profile.apps.count, "app")) on \(Fmt.count(profile.displays.count, "display"))"]
        if let project = profile.projectName { parts.append("for \(project)") }
        var s = parts.joined(separator: " ")
        if let last = profile.lastRestoredAt { s += ". Last restored \(Fmt.relative(last))." } else { s += ". Not restored yet." }
        return s
    }
}

/// One app and, in words, what restoring brings back for it.
struct AppSummaryRow: View {
    let app: AppResource
    let windows: Int

    var body: some View {
        HStack(alignment: .center, spacing: Space.s) {
            AppIcon(bundleID: app.bundleID, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.appName).lineLimit(1)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: Space.xs)
            Text(windows == 0 ? "No windows" : Fmt.count(windows, "window"))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
        .frame(minHeight: 44)
    }

    private var detail: String {
        if let f = app.workspacePaths.first {
            return app.workspacePaths.count > 1 ? "Opens \(Fmt.path(f)) and \(app.workspacePaths.count - 1) more" : "Opens \(Fmt.path(f))"
        }
        if !app.terminalDirectories.isEmpty {
            return "Terminal in " + Fmt.list(app.terminalDirectories.map(Fmt.path), max: 2)
        }
        if !app.browserTabs.isEmpty {
            let hosts = app.browserTabs.compactMap { URL(string: $0.url)?.host() }
            return "\(Fmt.count(app.browserTabs.count, "tab")): " + Fmt.list(Array(NSOrderedSet(array: hosts)) as? [String] ?? hosts, max: 3)
        }
        if let d = app.documentPaths.first {
            return "Opens \((d as NSString).lastPathComponent)"
        }
        return app.hideAfterLaunch ? "Opens hidden" : "Opens the app"
    }
}

struct AccessibilityBanner: View {
    @Environment(AppState.self) private var state
    var body: some View {
        KGroup {
            HStack(spacing: Space.s) {
                Image(systemName: "lock").font(.title3).foregroundStyle(.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Allow KinetiDesk to arrange windows").font(.headline)
                    Text("Apps, folders, tabs and terminals reopen without it. Moving windows back into place needs Accessibility access.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Space.s)
                Button("Open System Settings…") { state.requestAccessibility() }
            }
            .padding(Space.s)
        }
    }
}
