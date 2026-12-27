// Resume: "what was I doing, and how do I get back?" The desk you walked away from carries the
// page; to its left, the project, a plain sentence, your note and one button. Below: earlier
// sessions, today's time by project, and your workspaces as a launch list.
import AppKit
import KinetiModels
import SwiftUI

struct ResumePage: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl) {
                if let err = state.storageError {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.secondary).symbolRenderingMode(.multicolor)
                }
                if let s = state.latestSnapshot {
                    ResumeHero(snapshot: s)
                } else {
                    emptyHero
                }
                HStack(alignment: .top, spacing: Space.xl) {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        SectionLabel(text: "Earlier sessions")
                        earlier
                    }
                    .frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: Space.xl) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            SectionLabel(text: "Today", trailing: focusTotal >= 60 ? Fmt.duration(focusTotal) : nil)
                            ProjectTotalsGroup(events: state.dayEvents)
                        }
                        if !state.profiles.isEmpty {
                            VStack(alignment: .leading, spacing: Space.xs) {
                                SectionLabel(text: "Workspaces")
                                WorkspaceLaunchList()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(Space.xl)
            .frame(maxWidth: 1240, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var focusTotal: TimeInterval {
        state.dayEvents.filter { $0.kind == .focus }.reduce(0) { $0 + $1.duration }
    }

    @ViewBuilder
    private var earlier: some View {
        let list = Array(state.snapshots.dropFirst().prefix(8))
        if list.isEmpty {
            KGroup {
                Text("Sessions are saved when you ask, every \(state.autoSnapshotMinutes) minutes, and before your Mac sleeps.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.s)
            }
        } else {
            KGroup {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, s in
                    SnapshotRow(snapshot: s)
                    if i < list.count - 1 { KRowDivider(inset: Space.s + 8 + Space.s) }
                }
            }
        }
    }

    private var emptyHero: some View {
        HStack(alignment: .center, spacing: Space.xxl) {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Nothing saved yet").font(.title.bold())
                Text("Save what you're working on (apps, project folders, terminal folders, tabs and window layout) and come back to it in one click.")
                    .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button { Task { await state.captureSnapshot(trigger: .manual) } } label: {
                    Text("Save Snapshot")
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.top, Space.xs)
            }
            .frame(width: 340, alignment: .leading)
            DeskWell {
                MonitorLayoutPreview(displays: state.displays, windows: [], connected: state.displays)
            }
            .frame(height: 280)
        }
    }
}

/// The recessed surface every miniature desk sits on. Given `displays`, it sizes its own height to the
/// arrangement's proportions (up to `maxHeight`), so a wide two-display desk never floats in a tall box.
struct DeskWell<Content: View>: View {
    var padding: CGFloat = Space.l
    var displays: [DisplayFingerprint] = []
    var maxHeight: CGFloat = 340
    var minHeight: CGFloat = 180
    @ViewBuilder var content: Content
    @Environment(\.displayScale) private var scale
    @ViewState private var width: CGFloat = 0

    var body: some View {
        let well = content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: KTheme.radius, style: .continuous).fill(KTheme.well))
            .overlay(RoundedRectangle(cornerRadius: KTheme.radius, style: .continuous)
                .strokeBorder(KTheme.stroke.opacity(0.5), lineWidth: 1 / scale))
        if displays.isEmpty {
            well
        } else {
            well
                .frame(height: fittedHeight)
                .background(GeometryReader { g in
                    Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w }
                })
        }
    }

    private var fittedHeight: CGFloat {
        let union = displays.map(\.frame.cgRect).reduce(CGRect.null) { $0.union($1) }
        guard !union.isNull, union.width > 0, width > 0 else { return maxHeight }
        let inner = (width - padding * 2) * union.height / union.width
        return min(maxHeight, max(minHeight, (inner + 20 + padding * 2).rounded()))
    }
}

// MARK: - Hero

private struct ResumeHero: View {
    @Environment(AppState.self) private var state
    let snapshot: ContextSnapshot

    @ViewState private var note = ""
    @ViewState private var promoting = false
    @ViewState private var promoteName = ""
    @FocusState private var noteFocused: Bool

    var body: some View {
        let s = snapshot
        HStack(alignment: .top, spacing: Space.xxl) {
            VStack(alignment: .leading, spacing: Space.m) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("Where you left off, \(Fmt.dayAndTime(s.capturedAt).lowercasedFirst)")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                        if s.projectName != nil {
                            ProjectDot(color: Color.project(s.projectName, projects: state.projects), size: 10)
                                .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 9 }
                        }
                        Text(s.projectName ?? headline(s)).font(.largeTitle.bold()).lineLimit(1)
                    }
                    Text(summary(s)).font(.body).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let why = detectedBecause(s) {
                        Text(why).font(.callout).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(s.projectConfidence.map { "\(Fmt.confidence($0)), \(Int(($0 * 100).rounded()))%" } ?? "")
                    }
                }

                VStack(alignment: .leading, spacing: Space.xxs + 2) {
                    Text("Note to self").font(.subheadline).foregroundStyle(.secondary)
                    noteField(s)
                }

                HStack(spacing: Space.xs) {
                    Button { state.previewRestore(s) } label: { Text("Resume…") }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .help("Preview what will reopen, then restore it (⌘↩)")
                    Button {
                        promoteName = s.projectName.map { "\($0) setup" } ?? "My setup"
                        promoting = true
                    } label: { Text("Save as Workspace…") }
                    .buttonStyle(.bordered)
                    .help("Keep this session as a workspace you can restore any time")
                }
                .controlSize(.large)
            }
            .frame(minWidth: 280, idealWidth: 340, maxWidth: 360, alignment: .leading)

            DeskWell(displays: s.displays, maxHeight: 320) {
                MonitorLayoutPreview(displays: s.displays, windows: s.windows, connected: state.displays,
                                     tint: Color.project(s.projectName, projects: state.projects))
            }
        }
        .onAppear { note = s.stickyNote ?? "" }
        .onChange(of: s.id) { _, _ in note = snapshot.stickyNote ?? "" }
        .alert("Save as workspace", isPresented: $promoting) {
            TextField("Name", text: $promoteName)
            Button("Save Workspace") {
                if !promoteName.isEmpty { state.promote(snapshot, name: promoteName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeps this session's apps, folders, tabs and window layout as a workspace you can restore any time.")
        }
    }

    private func noteField(_ s: ContextSnapshot) -> some View {
        TextField("Add a note for next time", text: $note, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.body)
            .lineLimit(2...5)
            .focused($noteFocused)
            .onSubmit { state.updateNote(s, note: note) }
            .onChange(of: noteFocused) { _, focused in if !focused { state.updateNote(s, note: note) } }
            .padding(.horizontal, Space.s - 2).padding(.vertical, Space.xs)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: .textBackgroundColor).opacity(0.6)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(noteFocused ? KTheme.accent.opacity(0.8) : KTheme.stroke, lineWidth: noteFocused ? 2 : 1))
    }

    /// One plain sentence about what Resume brings back.
    private func summary(_ s: ContextSnapshot) -> String {
        var sentence = Fmt.list(s.apps.map(\.appName))
        if sentence.isEmpty { sentence = "No apps" }
        let folders = s.apps.flatMap { $0.workspacePaths + $0.terminalDirectories }.filter { Fmt.path($0) != "~" }
        // Name the project's own folder when one of the open folders belongs to it.
        let projectFolder = s.projectName.flatMap { name in
            folders.first { $0.split(separator: "/").contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        }
        if let folder = projectFolder ?? folders.first {
            sentence += " in \(Fmt.path(folder))"
        } else if let doc = s.apps.flatMap(\.documentPaths).first {
            sentence += " with \((doc as NSString).lastPathComponent) open"
        }
        let tabs = s.allTabs.count
        if tabs > 0 { sentence += ", and \(Fmt.count(tabs, "browser tab"))" }
        return sentence + "."
    }

    /// Why KinetiDesk thinks this was the project, in words.
    private func detectedBecause(_ s: ContextSnapshot) -> String? {
        guard s.projectName != nil, let top = s.evidence.max(by: { $0.contribution < $1.contribution }) else { return nil }
        let reason: String = switch top.signal {
        case .editorWorkspace: top.appName.map { "the folder open in \($0)" } ?? "a folder you had open"
        case .terminalDirectory: "the folder your terminal was in"
        case .gitRoot: "the Git repository you were in"
        case .windowTitle: "window titles"
        case .browserTab: "your browser tabs"
        case .documentPath: "the document you had open"
        case .userOverride: "your choice"
        }
        return "Recognised from \(reason)."
    }

    private func headline(_ s: ContextSnapshot) -> String {
        if let front = s.apps.first(where: { $0.bundleID == s.frontmostBundleID }) ?? s.apps.first {
            return front.appName
        }
        return "Your last session"
    }
}

// MARK: - Rows

private struct SnapshotRow: View {
    @Environment(AppState.self) private var state
    let snapshot: ContextSnapshot
    @ViewState private var promoting = false
    @ViewState private var name = ""
    @ViewState private var hovering = false

    var body: some View {
        HStack(spacing: Space.s) {
            ProjectDot(color: Color.project(snapshot.projectName, projects: state.projects))
            VStack(alignment: .leading, spacing: 1) {
                Text(snapshot.projectName ?? "No project")
                    .foregroundStyle(snapshot.projectName == nil ? .secondary : .primary)
                    .lineLimit(1)
                Text(snapshot.stickyNote ?? snapshot.trigger.label)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Space.xs)
            ZStack(alignment: .trailing) {
                AppIconStack(bundleIDs: snapshot.apps.map(\.bundleID), size: 18, limit: 4)
                    .opacity(hovering ? 0 : 1)
                Button("Resume…") { state.previewRestore(snapshot) }
                    .controlSize(.small)
                    .opacity(hovering ? 1 : 0)
                    .allowsHitTesting(hovering)
            }
            .frame(width: 96, alignment: .trailing)
            Text(Fmt.shortWhen(snapshot.capturedAt))
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { state.previewRestore(snapshot) }
        .contextMenu {
            Button("Resume…") { state.previewRestore(snapshot) }
            Button("Save as Workspace…") { name = snapshot.projectName ?? "My setup"; promoting = true }
            Divider()
            Button("Delete Snapshot", role: .destructive) { state.delete(snapshot) }
        }
        .alert("Save as workspace", isPresented: $promoting) {
            TextField("Name", text: $name)
            Button("Save Workspace") { if !name.isEmpty { state.promote(snapshot, name: name) } }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// Workspaces as a compact launch list (replaces the old floating dock).
private struct WorkspaceLaunchList: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let list = Array(state.profiles.prefix(5))
        KGroup {
            ForEach(Array(list.enumerated()), id: \.element.id) { i, p in
                HStack(spacing: Space.s) {
                    ProfileGlyph(symbol: p.symbol, colorHex: p.colorHex, size: 22)
                    Text(p.name).lineLimit(1)
                    Spacer(minLength: Space.xs)
                    Text(Fmt.count(p.apps.count, "app")).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Button("Restore…") { state.previewRestore(p) }.controlSize(.small)
                }
                .padding(.horizontal, Space.s).padding(.vertical, Space.xs - 1)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
                .contextMenu {
                    Button("Restore…") { state.previewRestore(p) }
                    Button("Edit…") { state.editingProfile = p }
                    Button("Show in Workspaces") { state.selectedProfileID = p.id; state.section = .workspaces }
                }
                if i < list.count - 1 { KRowDivider(inset: Space.s + 22 + Space.s) }
            }
        }
    }
}

/// Time by project for a day: dot, name, proportional bar, duration. Click a row for its apps.
struct ProjectTotalsGroup: View {
    @Environment(AppState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let events: [ActivityEvent]
    @ViewState private var expanded: Set<String> = []

    private struct Row: Identifiable {
        let id: String
        let name: String?
        let seconds: TimeInterval
        let apps: [(bundleID: String, name: String, seconds: TimeInterval)]
    }

    private var rows: [Row] {
        let focus = events.filter { $0.kind == .focus }
        let byProject = Dictionary(grouping: focus, by: { $0.projectName ?? "" })
        return byProject.map { key, evs in
            let byApp = Dictionary(grouping: evs, by: \.bundleID).map { bid, list in
                (bundleID: bid, name: list.first?.appName ?? bid, seconds: list.reduce(0) { $0 + $1.duration })
            }.sorted { $0.seconds > $1.seconds }
            return Row(id: key, name: key.isEmpty ? nil : key, seconds: evs.reduce(0) { $0 + $1.duration }, apps: byApp)
        }
        .filter { $0.seconds >= 30 }
        .sorted { a, b in
            if (a.name == nil) != (b.name == nil) { return a.name != nil }
            return a.seconds > b.seconds
        }
    }

    var body: some View {
        let rows = rows
        let top = rows.map(\.seconds).max() ?? 1
        KGroup {
            if rows.isEmpty {
                Text("Nothing recorded yet on this day.").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Space.s)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                let color = Color.project(row.name, projects: state.projects)
                let open = expanded.contains(row.id)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(Motion.quick(reduceMotion)) {
                            if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
                        }
                    } label: {
                        line(dot: color, label: row.name ?? "No project", secondary: row.name == nil,
                             seconds: row.seconds, fraction: row.seconds / top, color: color, open: open)
                    }
                    .buttonStyle(.plain)
                    .help(open ? "Hide apps" : "Show apps")
                    if open {
                        ForEach(row.apps.prefix(6), id: \.bundleID) { app in
                            HStack(spacing: Space.xs) {
                                AppIcon(bundleID: app.bundleID, size: 16)
                                Text(app.name).font(.callout).lineLimit(1)
                                Spacer()
                                Text(Fmt.duration(app.seconds)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(.leading, Space.s + 8 + Space.s - 4)
                            .padding(.trailing, Space.s)
                            .padding(.vertical, 3)
                        }
                        .padding(.bottom, Space.xxs)
                    }
                }
                if i < rows.count - 1 { KRowDivider(inset: Space.s + 8 + Space.s) }
            }
        }
    }

    private func line(dot: Color, label: String, secondary: Bool, seconds: TimeInterval, fraction: Double,
                      color: Color, open: Bool) -> some View {
        HStack(spacing: Space.s) {
            ProjectDot(color: dot)
            Text(label).foregroundStyle(secondary ? .secondary : .primary).lineLimit(1)
                .frame(minWidth: 90, maxWidth: 150, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(KTheme.wash(0.07))
                    Capsule().fill(color.opacity(secondary ? 0.5 : 0.9))
                        .frame(width: max(4, g.size.width * CGFloat(fraction)))
                }
            }
            .frame(height: 6)
            Text(Fmt.duration(seconds)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                .rotationEffect(.degrees(open ? 90 : 0))
        }
        .padding(.horizontal, Space.s)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}
