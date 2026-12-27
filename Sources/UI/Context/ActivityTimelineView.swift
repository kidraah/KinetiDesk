// Timeline: a real day view (after Calendar's day view and Timing): an hour gutter, a Projects
// column of Calendar-style event blocks and a quieter Apps column, with a "now" line. The panel on
// the right holds the day's totals and the selected session: its evidence and project override.
import AppKit
import KinetiModels
import SwiftUI

struct ActivityTimelineView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if !state.searchQuery.isEmpty {
            SearchResultsList(hits: state.searchResults, query: state.searchQuery)
        } else {
            HStack(spacing: 0) {
                DayView(day: state.selectedDay, events: state.dayEvents, sessions: state.daySessions)
                    .frame(minWidth: 420, maxWidth: .infinity)
                Hairline(vertical: true)
                DayPanel()
                    .frame(width: 330)
            }
            .onAppear { ensureSelection() }
            .onChange(of: state.daySessions.map(\.id)) { _, _ in ensureSelection() }
        }
    }

    private func ensureSelection() {
        if !state.daySessions.contains(where: { $0.id == state.selectedSessionID }) {
            state.selectedSessionID = state.daySessions.last(where: { $0.projectName != nil })?.id ?? state.daySessions.last?.id
        }
    }
}

enum DayNavigator {
    static func title(for day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month().day())
    }
}

// MARK: - Day view

private struct DayView: View {
    @Environment(AppState.self) private var state
    let day: Date
    let events: [ActivityEvent]
    let sessions: [ActivitySession]

    /// Set from the visible height so the day fills the view (never below 56 pt per hour).
    @ViewState private var hourHeight: CGFloat = 64
    private let gutter: CGFloat = 64

    private var range: (start: Date, end: Date) {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let focus = events.filter { $0.kind == .focus }
        let firstHour = focus.map { cal.component(.hour, from: $0.start) }.min() ?? 8
        let isToday = cal.isDateInToday(day)
        let nowHour = cal.component(.hour, from: Date()) + 1
        let lastHour = max(focus.map { cal.component(.hour, from: $0.end) + 1 }.max() ?? 18, isToday ? nowHour : 0)
        let startH = min(max(0, firstHour - 1), 8)
        let endH = min(24, max(lastHour + 1, startH + 8))
        return (dayStart.addingTimeInterval(Double(startH) * 3600), dayStart.addingTimeInterval(Double(endH) * 3600))
    }

    var body: some View {
        let r = range
        let hours = Int(r.end.timeIntervalSince(r.start) / 3600)
        let height = CGFloat(hours) * hourHeight
        VStack(spacing: 0) {
            if events.isEmpty {
                ContentUnavailableView(state.privacy.isPaused ? "Recording is paused" : "Nothing recorded on this day",
                                       systemImage: "calendar.day.timeline.left",
                                       description: Text(state.privacy.isPaused
                                           ? "Turn recording back on from the sidebar to fill in your day."
                                           : "Activity appears here as you work. Use the arrows in the toolbar to see other days."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columnHeader
                Hairline()
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        ZStack(alignment: .topLeading) {
                            grid(hours: hours, start: r.start)
                            GeometryReader { g in
                                let cols = columns(width: g.size.width)
                                ZStack(alignment: .topLeading) {
                                    ForEach(events.filter { $0.kind != .focus }) { e in awayBlock(e, start: r.start, x: cols.project.minX, width: cols.apps.maxX - cols.project.minX) }
                                    ForEach(sessions) { s in sessionBlock(s, start: r.start, x: cols.project.minX, width: cols.project.width) }
                                    ForEach(appEvents) { e in appBlock(e, start: r.start, x: cols.apps.minX, width: cols.apps.width) }
                                }
                            }
                            if Calendar.current.isDateInToday(day) { nowLine(start: r.start) }
                            VStack(spacing: 0) {
                                Color.clear.frame(width: 1, height: max(0, anchorY(start: r.start)))
                                Color.clear.frame(width: 1, height: 1).id("anchor")
                            }
                        }
                        .frame(height: height + 16, alignment: .topLeading)
                        .padding(.top, Space.xs)
                    }
                    .onAppear { scroll(proxy) }
                    .onChange(of: day) { scroll(proxy) }
                }
                .background {
                    GeometryReader { g in
                        Color.clear
                            .onAppear { fit(g.size.height, hours: hours) }
                            .onChange(of: g.size.height) { _, h in fit(h, hours: hours) }
                            .onChange(of: hours) { _, n in fit(g.size.height, hours: n) }
                    }
                }
            }
        }
    }

    private func fit(_ height: CGFloat, hours: Int) {
        let h = max(56, ((height - 24) / CGFloat(max(1, hours))).rounded(.down))
        if abs(h - hourHeight) > 0.5 { hourHeight = h }
    }

    private struct Columns { let project: CGRect; let apps: CGRect }

    private func columns(width: CGFloat) -> Columns {
        let x0 = gutter + Space.xs
        let usable = max(100, width - x0 - Space.m)
        let pw = (usable * 0.58).rounded()
        return Columns(project: CGRect(x: x0, y: 0, width: pw - Space.xs, height: 0),
                       apps: CGRect(x: x0 + pw, y: 0, width: usable - pw, height: 0))
    }

    private var columnHeader: some View {
        GeometryReader { g in
            let c = columns(width: g.size.width)
            ZStack(alignment: .leading) {
                Text("Projects").offset(x: c.project.minX + 2)
                Text("Apps").offset(x: c.apps.minX + 2)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .frame(maxHeight: .infinity, alignment: .leading)
        }
        .frame(height: 30)
    }

    /// Events long enough to draw (a sub-minute flick between apps is noise at this scale).
    private var appEvents: [ActivityEvent] { events.filter { $0.kind == .focus && $0.duration >= 50 } }

    private func y(_ d: Date, start: Date) -> CGFloat {
        CGFloat(d.timeIntervalSince(start) / 3600) * hourHeight
    }

    private func anchorY(start: Date) -> CGFloat {
        if Calendar.current.isDateInToday(day) { return y(Date(), start: start) }
        let first = events.filter { $0.kind == .focus }.map(\.start).min()
        return first.map { y($0, start: start) + 160 } ?? 0
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async { proxy.scrollTo("anchor", anchor: .center) }
    }

    private func grid(hours: Int, start: Date) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(0...hours, id: \.self) { h in
                let date = start.addingTimeInterval(Double(h) * 3600)
                let nearNow = Calendar.current.isDateInToday(day) && abs(date.timeIntervalSinceNow) < 900
                HStack(alignment: .center, spacing: Space.xs) {
                    Text(date.formatted(.dateTime.hour()))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .opacity(nearNow ? 0 : 1)
                        .frame(width: gutter - Space.xs, alignment: .trailing)
                    Hairline()
                }
                .frame(height: 14)
                .offset(y: CGFloat(h) * hourHeight - 7)
            }
        }
    }

    private func sessionBlock(_ s: ActivitySession, start: Date, x: CGFloat, width: CGFloat) -> some View {
        let top = y(s.start, start: start) + 1
        let h = max(6, y(s.end, start: start) - top - 2)
        let color = Color.project(s.projectName, projects: state.projects)
        let selected = state.selectedSessionID == s.id
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return HStack(spacing: 0) {
            Rectangle().fill(color).frame(width: 3)
            VStack(alignment: .leading, spacing: 1) {
                if h >= 18 {
                    Text(s.projectName ?? "No project").font(.callout.weight(.semibold))
                        .foregroundStyle(s.projectName == nil ? .secondary : .primary)
                        .lineLimit(1)
                }
                if h >= 36 {
                    Text("\(Fmt.range(s.start, s.end)), \(Fmt.duration(s.duration))")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            Spacer(minLength: 0)
        }
        .frame(width: width, height: h, alignment: .topLeading)
        .background(shape.fill(color.opacity(selected ? 0.34 : (s.projectName == nil ? 0.1 : 0.2))))
        .clipShape(shape)
        .overlay(shape.strokeBorder(selected ? color : .clear, lineWidth: 1.5))
        .contentShape(shape)
        .onTapGesture { state.selectedSessionID = s.id }
        .contextMenu { SessionProjectMenu(session: s) }
        .help("\(s.projectName ?? "No project"), \(Fmt.range(s.start, s.end))")
        .offset(x: x, y: top)
    }

    private func appBlock(_ e: ActivityEvent, start: Date, x: CGFloat, width: CGFloat) -> some View {
        let top = y(e.start, start: start) + 0.5
        let h = max(2, y(e.end, start: start) - top - 1)
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        let tint = e.projectName.map { Color.project($0, projects: state.projects) }
        return HStack(spacing: 5) {
            if h >= 10 { AppIcon(bundleID: e.bundleID, size: min(16, h - 1)) }
            if h >= 16 {
                Text(e.appName).font(.subheadline).lineLimit(1)
                if width > 200, let t = e.windowTitle, !t.isEmpty {
                    Text(t).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .frame(width: width, height: h, alignment: .leading)
        .background(shape.fill(KTheme.wash(0.06)))
        .background(shape.fill((tint ?? .clear).opacity(0.1)))
        .clipShape(shape)
        .help(describe(e))
        .offset(x: x, y: top)
    }

    private func awayBlock(_ e: ActivityEvent, start: Date, x: CGFloat, width: CGFloat) -> some View {
        let top = y(e.start, start: start)
        let h = y(e.end, start: start) - top
        return Group {
            if h >= 22 {
                Text(e.kind == .paused ? "Recording paused" : "Away")
                    .font(.subheadline).foregroundStyle(.tertiary)
                    .frame(width: width, height: h)
            }
        }
        .offset(x: x, y: top)
    }

    private func describe(_ e: ActivityEvent) -> String {
        var parts = ["\(e.appName), \(Fmt.range(e.start, e.end))"]
        if let t = e.windowTitle, !t.isEmpty { parts.append(t) }
        if let d = e.workingDirectory ?? e.documentPath { parts.append(Fmt.path(d)) }
        return parts.joined(separator: "\n")
    }

    private func nowLine(start: Date) -> some View {
        HStack(spacing: 0) {
            Text(Fmt.time(Date())).font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(KTheme.danger)
                .frame(width: gutter - Space.xs - 2, alignment: .trailing).padding(.trailing, 2)
            Circle().fill(KTheme.danger).frame(width: 7, height: 7)
            Rectangle().fill(KTheme.danger).frame(height: 1)
        }
        .background(alignment: .leading) { KTheme.bg.frame(width: gutter).padding(.vertical, -2) }
        .offset(y: y(Date(), start: start) - 7)
        .allowsHitTesting(false)
    }
}

// MARK: - Right panel

private struct DayPanel: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                VStack(alignment: .leading, spacing: Space.xs) {
                    SectionLabel(text: "Time by project", trailing: total >= 60 ? Fmt.duration(total) : nil)
                    ProjectTotalsGroup(events: state.dayEvents)
                }
                if let s = state.daySessions.first(where: { $0.id == state.selectedSessionID }) {
                    SessionDetail(session: s)
                }
            }
            .padding(Space.l)
        }
        .background(KTheme.bg)
    }

    private var total: TimeInterval { state.dayEvents.filter { $0.kind == .focus }.reduce(0) { $0 + $1.duration } }
}

private struct SessionDetail: View {
    @Environment(AppState.self) private var state
    let session: ActivitySession

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionLabel(text: "Selected session")
            KGroup {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.xs) {
                        ProjectDot(color: Color.project(session.projectName, projects: state.projects), size: 10)
                        Text(session.projectName ?? "No project").font(.title3.weight(.semibold)).lineLimit(1)
                        if session.isUserOverride {
                            Text("Set by you").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Text("\(Fmt.range(session.start, session.end)), \(Fmt.duration(session.duration))")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Space.s)
                KRowDivider()
                HStack {
                    Text("Project")
                    Spacer()
                    Menu(session.projectName ?? "No project") { SessionProjectMenu(session: session) }
                        .fixedSize()
                }
                .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
                if !apps.isEmpty {
                    KRowDivider()
                    HStack(alignment: .top) {
                        Text("Apps")
                        Spacer()
                        VStack(alignment: .trailing, spacing: Space.xxs) {
                            ForEach(apps, id: \.0) { bid, name in
                                HStack(spacing: Space.xxs + 2) {
                                    Text(name).foregroundStyle(.secondary).lineLimit(1)
                                    AppIcon(bundleID: bid, size: 16)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
                }
            }
            if session.projectName != nil {
                VStack(alignment: .leading, spacing: Space.xs) {
                    SectionLabel(text: "Why this project", trailing: "\(Fmt.confidence(session.confidence)), \(Int((session.confidence * 100).rounded()))%")
                        .padding(.top, Space.m)
                    EvidenceList(session: session)
                }
            }
        }
    }

    private var apps: [(String, String)] {
        let names = Dictionary(state.dayEvents.map { ($0.bundleID, $0.appName) }, uniquingKeysWith: { a, _ in a })
        return session.dominantBundleIDs.sorted { (names[$0] ?? $0) < (names[$1] ?? $1) }.map { ($0, names[$0] ?? $0) }
    }
}

/// Signals behind a project guess, each with what it contributed.
struct EvidenceList: View {
    let session: ActivitySession
    var body: some View {
        KGroup {
            if session.evidence.isEmpty {
                Text(session.isUserOverride ? "You assigned this project yourself." : "No evidence was recorded.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Space.s)
            }
            ForEach(Array(session.evidence.enumerated()), id: \.offset) { i, e in
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Image(systemName: Self.symbol(e.signal)).foregroundStyle(.secondary).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(e.signal.label)
                        Text(e.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer(minLength: Space.xs)
                    Text("+\(Int((e.contribution * 100).rounded()))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
                if i < session.evidence.count - 1 { KRowDivider(inset: Space.s + 18 + Space.xs) }
            }
        }
        Text("An open editor folder counts most, then terminal folders and Git repositories, then window titles and tabs.")
            .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Space.xxs)
    }

    static func symbol(_ s: InferenceSignal) -> String {
        switch s {
        case .editorWorkspace: "chevron.left.forwardslash.chevron.right"
        case .terminalDirectory: "terminal"
        case .gitRoot: "arrow.triangle.branch"
        case .windowTitle: "macwindow"
        case .browserTab: "safari"
        case .documentPath: "doc"
        case .userOverride: "hand.point.up.left"
        }
    }
}

/// "Assign to project" menu items, shared by the block context menu and the panel.
struct SessionProjectMenu: View {
    @Environment(AppState.self) private var state
    let session: ActivitySession

    var body: some View {
        Section("Assign to Project") {
            ForEach(state.projects.filter { !$0.isHidden }) { p in
                Toggle(p.name, isOn: Binding(get: { p.name == session.projectName },
                                             set: { _ in state.overrideProject(session: session, project: p.name) }))
            }
        }
        Button("New Project…") { NewProjectPrompt.run(session: session, state: state) }
        Divider()
        Button("No Project") { state.overrideProject(session: session, project: nil) }
    }
}

@MainActor
enum NewProjectPrompt {
    static func run(session: ActivitySession, state: AppState) {
        let alert = NSAlert()
        alert.messageText = "New project"
        alert.informativeText = "This session will be assigned to the new project."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
        field.placeholderString = "Project name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Assign")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            let n = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { state.overrideProject(session: session, project: n) }
        }
    }
}

// MARK: - Search

struct SearchResultsList: View {
    let hits: [SearchHit]
    var query: String = ""

    var body: some View {
        if hits.isEmpty {
            ContentUnavailableView {
                Label("No results for “\(query)”", systemImage: "magnifyingglass")
            } description: {
                Text("Search looks through window titles, folders, web addresses and your notes.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xs) {
                    SectionLabel(text: "Results for “\(query)”", trailing: Fmt.count(hits.count, "result"))
                    KGroup {
                        ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
                            HStack(alignment: .top, spacing: Space.s) {
                                Image(systemName: symbol(hit.kind)).foregroundStyle(.secondary).frame(width: 20).padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(hit.title.replacingOccurrences(of: " · ", with: ", ")).lineLimit(1)
                                    if plain(hit.snippet) != hit.title {
                                        Text(highlighted(hit.snippet)).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer(minLength: Space.m)
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(Fmt.dayAndTime(hit.date)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                                    if let p = hit.projectName {
                                        Text(p).font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(.horizontal, Space.s).padding(.vertical, Space.xs + 2)
                            if i < hits.count - 1 { KRowDivider(inset: Space.s + 20 + Space.s) }
                        }
                    }
                }
                .padding(Space.xl)
                .frame(maxWidth: 1240, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "«", with: "").replacingOccurrences(of: "»", with: "")
    }

    private func symbol(_ k: SearchHit.Kind) -> String {
        switch k {
        case .event: "macwindow"
        case .snapshot: "clock.arrow.circlepath"
        case .profile: "macwindow.on.rectangle"
        case .session: "calendar.day.timeline.left"
        }
    }

    /// FTS snippets mark matches with «»; show them in the primary colour, semibold.
    private func highlighted(_ snippet: String) -> AttributedString {
        var out = AttributedString()
        var inMatch = false
        var buffer = ""
        func flush() {
            var part = AttributedString(buffer)
            if inMatch { part.foregroundColor = KTheme.text; part.font = .callout.weight(.semibold) }
            out += part
            buffer = ""
        }
        for ch in snippet.replacingOccurrences(of: " · ", with: ", ") {
            if ch == "«" { flush(); inMatch = true } else if ch == "»" { flush(); inMatch = false } else { buffer.append(ch) }
        }
        flush()
        return out
    }
}
