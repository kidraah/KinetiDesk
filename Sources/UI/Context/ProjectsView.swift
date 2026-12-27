// Projects: the week first (a stacked bar per day, one colour per project, legend and hover
// read-out), then the projects as a table with aligned, sortable columns, inline editing of title
// words, a colour menu per project and a checkbox to show or hide it.
import AppKit
import Charts
import KinetiModels
import SwiftUI

struct ProjectsView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if state.projects.isEmpty {
            ContentUnavailableView("No projects yet", systemImage: "folder",
                                   description: Text("Open a repository in your editor, or go to its folder in a terminal, and it will appear here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.xl) {
                    WeekChart()
                    ProjectTable()
                }
                .padding(Space.xl)
                .frame(maxWidth: 1240, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Week chart

private struct WeekChart: View {
    @Environment(AppState.self) private var state
    @ViewState private var data: [Slice] = []
    @ViewState private var hovered: Date?

    struct Slice: Identifiable {
        let day: Date
        let project: String
        let hours: Double
        var id: String { "\(day.timeIntervalSince1970)-\(project)" }
    }

    var body: some View {
        let shown = state.projects.filter { !$0.isHidden }
        let names = shown.map(\.name)
        let visible = data.filter { names.contains($0.project) }
        let total = visible.reduce(0) { $0 + $1.hours }
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionLabel(text: "Last 7 days", trailing: Fmt.duration(total * 3600))
            KGroup {
                Chart {
                    ForEach(visible) { s in
                        BarMark(x: .value("Day", s.day, unit: .day), y: .value("Hours", s.hours), width: .ratio(0.5))
                            .foregroundStyle(by: .value("Project", s.project))
                            .cornerRadius(2)
                    }
                    if let hovered {
                        RuleMark(x: .value("Day", hovered, unit: .day))
                            .foregroundStyle(KTheme.textFaint.opacity(0.5))
                            .zIndex(-1)
                            .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                                readout(hovered)
                            }
                    }
                }
                .chartForegroundStyleScale(domain: names, range: shown.map { Color(hex: $0.colorHex) })
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day)) { _ in
                        AxisValueLabel(format: .dateTime.weekday(.abbreviated), centered: true)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(KTheme.stroke)
                        AxisValueLabel { if let h = v.as(Double.self) { Text("\(Int(h))h").monospacedDigit() } }
                    }
                }
                .chartLegend(position: .bottom, alignment: .leading, spacing: Space.s)
                .chartXSelection(value: $hovered)
                .frame(height: 280)
                .padding(Space.m)
            }
        }
        .onAppear(perform: load)
        .onChange(of: state.weekProjectTotals) { _, _ in load() }
    }

    private func readout(_ day: Date) -> some View {
        let cal = Calendar.current
        let slices = data.filter { cal.isDate($0.day, inSameDayAs: day) && $0.hours > 0 }.sorted { $0.hours > $1.hours }
        return VStack(alignment: .leading, spacing: 2) {
            Text(day.formatted(.dateTime.weekday(.wide).month().day())).font(.headline)
            ForEach(slices) { s in
                HStack(spacing: Space.xxs + 2) {
                    ProjectDot(color: Color.project(s.project, projects: state.projects))
                    Text(s.project)
                    Spacer(minLength: Space.s)
                    Text(Fmt.duration(s.hours * 3600)).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
            }
            if slices.isEmpty { Text("Nothing recorded").font(.callout).foregroundStyle(.secondary) }
        }
        .padding(Space.xs + 2)
        .frame(minWidth: 180)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(KTheme.stroke, lineWidth: 0.5))
    }

    private func load() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var out: [Slice] = []
        for offset in (0..<7).reversed() {
            guard let start = cal.date(byAdding: .day, value: -offset, to: today),
                  let end = cal.date(byAdding: .day, value: 1, to: start) else { continue }
            let totals = (try? state.store.projectTotals(from: start, to: min(end, Date()))) ?? [:]
            for p in state.projects {
                out.append(Slice(day: start, project: p.name, hours: (totals[p.name] ?? 0) / 3600))
            }
        }
        data = out
    }
}

// MARK: - Table

private enum SortKey { case name, today, week, lastSeen }

private struct ProjectTable: View {
    @Environment(AppState.self) private var state
    @ViewState private var key: SortKey = .week
    @ViewState private var ascending = false

    private let todayW: CGFloat = 72, weekW: CGFloat = 190, seenW: CGFloat = 110, showW: CGFloat = 44

    var body: some View {
        let rows = sorted
        let maxWeek = max(1, rows.map { state.weekProjectTotals[$0.name] ?? 0 }.max() ?? 1)
        VStack(alignment: .leading, spacing: Space.xs) {
            SectionLabel(text: "Projects", trailing: Fmt.count(rows.filter { !$0.isHidden }.count, "shown", "shown"))
            KGroup {
                header
                Hairline()
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, p in
                    row(p, maxWeek: maxWeek)
                    if i < rows.count - 1 { KRowDivider(inset: Space.s) }
                }
            }
            Text("KinetiDesk recognises a project from the folder open in your editor, the folder your terminal is in, Git repositories and words in window titles. Add title words, separated by commas, to help it match.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.xxs)
        }
    }

    private var sorted: [DetectedProject] {
        let t = state.dayProjectTotals, w = state.weekProjectTotals
        let list = state.projects.sorted { a, b in
            switch key {
            case .name: a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .today: (t[a.name] ?? 0) < (t[b.name] ?? 0)
            case .week: (w[a.name] ?? 0) < (w[b.name] ?? 0)
            case .lastSeen: a.lastSeen < b.lastSeen
            }
        }
        return ascending ? list : list.reversed()
    }

    private var header: some View {
        HStack(spacing: Space.s) {
            sortButton("Project", .name).frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            Text("Title words").frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            sortButton("Today", .today).frame(width: todayW, alignment: .trailing)
            sortButton("Last 7 days", .week).frame(width: weekW, alignment: .trailing)
            sortButton("Last seen", .lastSeen).frame(width: seenW, alignment: .leading)
            Text("Show").frame(width: showW)
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .padding(.horizontal, Space.s).frame(height: 28)
    }

    private func sortButton(_ title: String, _ k: SortKey) -> some View {
        Button {
            if key == k { ascending.toggle() } else { key = k; ascending = k == .name }
        } label: {
            HStack(spacing: 3) {
                Text(title).fontWeight(key == k ? .semibold : .regular)
                if key == k {
                    Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
                }
            }
        }
        .buttonStyle(.plain)
        .help("Sort by \(title.lowercased())")
    }

    private func row(_ p: DetectedProject, maxWeek: TimeInterval) -> some View {
        let today = state.dayProjectTotals[p.name] ?? 0
        let week = state.weekProjectTotals[p.name] ?? 0
        return HStack(spacing: Space.s) {
            HStack(spacing: Space.xs) {
                ColorMenu(project: p)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.name).foregroundStyle(p.isHidden ? .secondary : .primary).lineLimit(1)
                    Text(p.rootPath.map(Fmt.path) ?? "No folder").font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            KeywordsField(project: p).frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
            Text(today > 0 ? Fmt.duration(today) : "None").monospacedDigit()
                .foregroundStyle(today > 0 ? .primary : .tertiary)
                .frame(width: todayW, alignment: .trailing)
            HStack(spacing: Space.xs) {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(KTheme.wash(0.07))
                        Capsule().fill(Color(hex: p.colorHex)).frame(width: max(3, g.size.width * CGFloat(week / maxWeek)))
                    }
                    .frame(height: 5).frame(maxHeight: .infinity)
                }
                Text(Fmt.duration(week)).monospacedDigit().frame(width: 58, alignment: .trailing)
            }
            .frame(width: weekW)
            Text(Fmt.relative(p.lastSeen).capitalizedFirst).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: seenW, alignment: .leading)
            Toggle("Show \(p.name)", isOn: Binding(get: { !p.isHidden }, set: { var q = p; q.isHidden = !$0; state.updateProject(q) }))
                .toggleStyle(.checkbox).labelsHidden()
                .help("Show this project on Resume, the timeline and the chart")
                .frame(width: showW)
        }
        .padding(.horizontal, Space.s)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .contextMenu {
            Button(p.isHidden ? "Show Project" : "Hide Project") { var q = p; q.isHidden.toggle(); state.updateProject(q) }
            Menu("Colour") { ColorChoices(project: p) }
            if let root = p.rootPath {
                Button("Copy Folder Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(root, forType: .string)
                }
            }
        }
    }
}

private struct KeywordsField: View {
    @Environment(AppState.self) private var state
    let project: DetectedProject
    @ViewState private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Title words", text: $text, prompt: Text("Add words"))
            .labelsHidden()
            .textFieldStyle(.plain)
            .focused($focused)
            .onAppear { text = project.keywords.joined(separator: ", ") }
            .onSubmit(commit)
            .onChange(of: focused) { _, f in if !f { commit() } }
    }

    private func commit() {
        let words = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard words != project.keywords else { return }
        var p = project
        p.keywords = words
        state.updateProject(p)
    }
}

/// The project's colour as a dot that opens a menu of colours.
private struct ColorMenu: View {
    let project: DetectedProject
    var body: some View {
        Menu { ColorChoices(project: project) } label: {
            Image(nsImage: ProjectPaletteColors.swatch(project.colorHex))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Change colour")
    }
}

private struct ColorChoices: View {
    @Environment(AppState.self) private var state
    let project: DetectedProject
    var body: some View {
        ForEach(ProjectPaletteColors.named, id: \.hex) { c in
            Toggle(isOn: Binding(get: { project.colorHex.caseInsensitiveCompare(c.hex) == .orderedSame },
                                 set: { _ in var p = project; p.colorHex = c.hex; state.updateProject(p) })) {
                Label { Text(c.name) } icon: { Image(nsImage: ProjectPaletteColors.swatch(c.hex)) }
            }
        }
    }
}

enum ProjectPaletteColors {
    static let named: [(name: String, hex: String)] = [
        ("Blue", "#5E8BFF"), ("Teal", "#36C2B4"), ("Orange", "#F2A65A"), ("Pink", "#E2557B"), ("Purple", "#C08CFF"),
        ("Sky", "#4FC3F7"), ("Green", "#7CCB8F"), ("Red", "#F25F5C"), ("Yellow", "#E8C14E"), ("Graphite", "#8E8E93"),
    ]
    static var all: [String] { named.map(\.hex) }

    /// Menu items need an NSImage to show a colour.
    @MainActor static func swatch(_ hex: String) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            NSColor(Color(hex: hex)).setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
