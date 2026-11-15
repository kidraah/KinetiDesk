// Main window: a translucent sidebar, a unified toolbar with search and page actions, and a page.
// Pages own their own layout (scrolling pages, split views, tables and forms), so nothing is
// forced into a single card-grid template.
import AppKit
import KinetiModels
import SwiftUI
import UniformTypeIdentifiers

struct MainDashboardView: View {
    @Environment(AppState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var state = state
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            detail
        }
        .overlay(alignment: .bottom) { toast }
        .sheet(isPresented: Binding(get: { state.restoreFlow.isActive }, set: { if !$0 { state.dismissRestore() } })) {
            RestorePreviewSheet().environment(state)
        }
        .sheet(item: $state.editingProfile) { p in
            ProfileEditorView(profile: p).environment(state)
        }
        .alert("Save your desktop as a workspace", isPresented: $state.capturingProfile) {
            TextField("Name", text: $state.captureName)
            Button("Save Workspace") { Task { await state.captureProfile(named: state.captureName) } }
                .disabled(state.captureName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the apps you have open, their folders, tabs and terminal folders, and where every window sits on your displays.")
        }
    }

    // MARK: Detail

    private var detail: some View {
        @Bindable var state = state
        return page
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(KTheme.bg)
            .navigationTitle(state.section.title)
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .searchable(text: $state.searchQuery, placement: .toolbar, prompt: "Search history")
            .onSubmit(of: .search) { state.section = .timeline; state.runSearch() }
            .onChange(of: state.searchQuery) { _, q in
                if !q.isEmpty && state.section != .timeline { state.section = .timeline }
                state.runSearch()
            }
    }

    @ViewBuilder
    private var page: some View {
        switch state.section {
        case .resume: ResumePage()
        case .workspaces: WorkspaceGridView()
        case .timeline: ActivityTimelineView()
        case .projects: ProjectsView()
        case .privacy: PrivacyAndTriggersView()
        }
    }

    private var subtitle: String {
        switch state.section {
        case .resume: Date().formatted(.dateTime.weekday(.wide).month(.wide).day())
        case .workspaces: Fmt.count(state.profiles.count, "workspace")
        case .timeline: state.searchQuery.isEmpty ? DayNavigator.title(for: state.selectedDay) : "Search results"
        case .projects: Fmt.count(state.projects.filter { !$0.isHidden }.count, "project")
        case .privacy: "Everything stays on this Mac"
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if state.section == .timeline && state.searchQuery.isEmpty {
            ToolbarItemGroup(placement: .primaryAction) {
                ControlGroup {
                    Button { state.selectDay(offset: -1) } label: { Label("Previous Day", systemImage: "chevron.left") }
                        .help("Previous day")
                    Button { state.selectDay(offset: 1) } label: { Label("Next Day", systemImage: "chevron.right") }
                        .disabled(Calendar.current.isDateInToday(state.selectedDay))
                        .help("Next day")
                }
                Button("Today") {
                    let back = Calendar.current.dateComponents([.day], from: state.selectedDay,
                                                                to: Calendar.current.startOfDay(for: Date())).day ?? 0
                    state.selectDay(offset: back)
                }
                .disabled(Calendar.current.isDateInToday(state.selectedDay))
                .help("Go to today")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            switch state.section {
            case .workspaces:
                Button { importProfile() } label: { Label("Import Workspace", systemImage: "square.and.arrow.down") }
                    .help("Import a workspace from a file")
                Button { state.beginCaptureProfile() } label: { Label("New Workspace", systemImage: "plus") }
                    .help("Save your desktop as a new workspace")
            case .timeline where state.searchQuery.isEmpty:
                Button { state.recluster() } label: { Label("Regroup Sessions", systemImage: "arrow.triangle.2.circlepath") }
                    .help("Regroup this day's activity into project sessions")
            case .resume:
                Button { Task { await state.captureSnapshot(trigger: .manual) } } label: {
                    Label("Save Snapshot", systemImage: "camera.viewfinder")
                }
                .help("Save what you're doing now (⇧⌘S)")
                .disabled(state.isCapturing)
            case .projects, .privacy, .timeline:
                EmptyView()
            }
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let profile = try state.exporter.importProfile(from: Data(contentsOf: url))
            state.save(profile)
            state.selectedProfileID = profile.id
            state.flash("Imported “\(profile.name)”")
        } catch {
            state.flash("Couldn't import that file: \(error.localizedDescription)")
        }
    }

    @ViewBuilder
    private var toast: some View {
        if let t = state.toast {
            Text(t)
                .font(.callout)
                .padding(.horizontal, Space.m).padding(.vertical, Space.xs)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(KTheme.stroke, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                .padding(.bottom, Space.l)
                .transition(.opacity)
                .animation(Motion.quick(reduceMotion), value: state.toast)
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        List(selection: Binding(get: { state.section }, set: { if let s = $0 { state.section = s } })) {
            Section {
                ForEach([SidebarSection.resume, .workspaces, .timeline, .projects]) { s in
                    Label(s.title, systemImage: s.symbol).tag(s)
                }
            }
            Section("Settings") {
                Label(SidebarSection.privacy.title, systemImage: SidebarSection.privacy.symbol).tag(SidebarSection.privacy)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    private var footer: some View {
        let p = state.privacy
        let paused = p.isPaused
        return VStack(alignment: .leading, spacing: Space.xs) {
            if !state.accessibilityTrusted {
                Button { state.requestAccessibility() } label: {
                    Label("Allow window control…", systemImage: "lock")
                }
                .buttonStyle(.link)
                .font(.callout)
                .help("KinetiDesk needs Accessibility access to move windows back into place")
            }
            HStack(spacing: Space.xs) {
                Circle().fill(paused ? KTheme.warning : KTheme.success).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text(paused ? "Recording paused" : "Recording").font(.callout)
                    Text(paused ? Fmt.pause(p) : liveLine)
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: Space.xxs)
                if paused {
                    Button("Resume") { p.resume() }.controlSize(.small)
                        .help("Start recording again")
                } else {
                    Menu {
                        Button("For 15 Minutes") { p.pause(minutes: 15) }
                        Button("For 1 Hour") { p.pause(minutes: 60) }
                        Button("Until Tomorrow") { p.pauseUntilTomorrow() }
                        Button("Until I Turn It Back On") { p.pause() }
                    } label: {
                        Image(systemName: "pause.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Pause recording (Private Mode)")
                }
            }
        }
        .padding(.horizontal, Space.m).padding(.vertical, Space.s)
    }

    private var liveLine: String {
        if let p = state.capture.currentInference.projectName { return "Now in \(p)" }
        if let app = state.capture.currentEvent?.appName { return "Now in \(app)" }
        return "Foreground apps only"
    }
}
