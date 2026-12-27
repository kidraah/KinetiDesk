// The restore sheet: one native sheet whose checklist carries through three phases.
//   Preview   where every window will land (drawn on the displays connected now), what each app
//             will reopen, a checkbox per app. Cancel / Restore at the bottom right.
//   Running   the same rows; each checkbox becomes a spinner, then a tick.
//   Report    the same rows with their outcome, windows in a disclosure group, one Done button.
import KinetiEngine
import KinetiModels
import SwiftUI

struct RestorePreviewSheet: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Group {
            switch state.restoreFlow {
            case .idle: EmptyView()
            case .preview(let plan): PreviewPane(plan: plan)
            case .running(let plan, let live): RunningPane(plan: plan, live: live)
            case .finished(let report): ReportPane(report: report)
            }
        }
        .frame(width: 720, height: 660)
    }
}

// MARK: - Shared chrome

private struct SheetHeader<Leading: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var leading: Leading
    var body: some View {
        HStack(alignment: .center, spacing: Space.s) {
            leading.frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.l).padding(.top, Space.l).padding(.bottom, Space.m)
    }
}

private struct SheetFooter<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(spacing: Space.xs) {
                leading
                Spacer()
                trailing
            }
            .controlSize(.large)
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
        }
    }
}

/// Saved display → today's display, in words. Nil when nothing changes.
enum DisplayWords {
    static func sentence(_ m: DisplayMapping, done: Bool) -> String? {
        guard m.isAdapted else { return nil }
        return done
            ? "\(m.savedDisplayName) wasn't connected, so its windows were placed on \(m.targetDisplayName)."
            : "\(m.savedDisplayName) isn't connected. Its windows will be placed on \(m.targetDisplayName)."
    }
}

/// The plan drawn on the displays connected now, with windows where they will land.
private struct TargetDesk: View {
    @Environment(AppState.self) private var state
    let plan: RestorePlan

    var body: some View {
        let source = state.restoreSource
        let current = state.displays.isEmpty ? (source?.displays ?? []) : state.displays
        let enabled = Set(plan.items.filter(\.isEnabled).map(\.bundleID))
        let windows: [CapturedWindow] = (source?.windows ?? []).filter { enabled.contains($0.bundleID) }.map { w in
            guard let s = source,
                  let t = DisplayTopology.targetFrame(for: w, savedDisplays: s.displays, current: current,
                                                      mappings: plan.displayMappings) else { return w }
            var c = w
            c.absoluteFrame = t.frame
            if let m = t.mapping { c.displayUUID = m.targetDisplayUUID }
            if !current.contains(where: { $0.uuid == c.displayUUID }),
               let hit = current.first(where: { $0.frame.cgRect.contains(CGPoint(x: t.frame.cgRect.midX, y: t.frame.cgRect.midY)) }) {
                c.displayUUID = hit.uuid
            }
            return c
        }
        DeskWell(padding: Space.m) {
            MonitorLayoutPreview(displays: current, windows: windows, connected: current)
        }
    }
}

/// One app in the checklist; the leading control and trailing status change with the phase.
private struct ChecklistRow<Leading: View>: View {
    let bundleID: String
    let name: String
    let lines: [String]
    var failures: [String] = []
    let status: String
    var statusColor: Color = .secondary
    var dimmed = false
    @ViewBuilder var leading: Leading

    var body: some View {
        HStack(alignment: .top, spacing: Space.s) {
            leading.frame(width: 18, height: 24)
            AppIcon(bundleID: bundleID, size: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).frame(minHeight: 24, alignment: .center)
                ForEach(lines, id: \.self) { l in
                    Text(l).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                ForEach(failures, id: \.self) { l in
                    Text(l).font(.callout).foregroundStyle(KTheme.danger).lineLimit(2)
                }
            }
            Spacer(minLength: Space.s)
            Text(status).font(.callout).foregroundStyle(statusColor).frame(minHeight: 24)
        }
        .opacity(dimmed ? 0.5 : 1)
        .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
    }
}

// MARK: - Preview

private struct PreviewPane: View {
    @Environment(AppState.self) private var state
    let plan: RestorePlan

    var body: some View {
        let isProfile = plan.sourceKind == .profile
        let profile = isProfile ? state.profiles.first { $0.id == plan.sourceID } : nil
        let enabled = plan.items.filter(\.isEnabled).count
        VStack(spacing: 0) {
            SheetHeader(title: isProfile ? "Restore “\(plan.sourceName)”" : "Resume where you left off",
                        subtitle: isProfile ? "Nothing has changed yet. Untick anything you don't want."
                            : "\(sessionName). Nothing has changed yet. Untick anything you don't want.") {
                if let profile {
                    ProfileGlyph(symbol: profile.symbol, colorHex: profile.colorHex, size: 36)
                } else {
                    Image(systemName: "clock.arrow.circlepath").font(.title).foregroundStyle(.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    if let note = plan.stickyNote { NoteQuote(text: note) }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        TargetDesk(plan: plan).frame(height: 200)
                        ForEach(plan.displayMappings.compactMap { DisplayWords.sentence($0, done: false) }, id: \.self) { s in
                            Label(s, systemImage: "display.2").font(.callout).foregroundStyle(.secondary)
                        }
                        ForEach(otherWarnings, id: \.self) { w in
                            Label(w, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    if !plan.accessibilityTrusted { AccessibilityBanner() }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        SectionLabel(text: "Apps", trailing: "\(enabled) of \(plan.items.count) selected")
                        KGroup {
                            ForEach(Array(plan.items.enumerated()), id: \.element.id) { i, item in
                                ChecklistRow(bundleID: item.bundleID, name: item.appName, lines: item.actions,
                                             status: item.isInstalled ? (item.isRunning ? "Open now" : "Will open") : "Not installed",
                                             statusColor: item.isInstalled ? .secondary : KTheme.danger,
                                             dimmed: !item.isEnabled) {
                                    Toggle("Include \(item.appName)", isOn: Binding(get: { item.isEnabled },
                                                                               set: { _ in state.toggleItem(item.id) }))
                                        .toggleStyle(.checkbox).labelsHidden()
                                        .disabled(!item.isInstalled)
                                }
                                if i < plan.items.count - 1 { KRowDivider(inset: Space.s + 18 + Space.s) }
                            }
                        }
                    }
                }
                .padding(.horizontal, Space.l).padding(.bottom, Space.l)
            }
            SheetFooter {
                EmptyView()
            } trailing: {
                Button("Cancel") { state.dismissRestore() }.keyboardShortcut(.cancelAction)
                Button(isProfile ? "Restore" : "Resume") { Task { await state.executeRestore() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(enabled == 0)
            }
        }
    }

    private var sessionName: String {
        plan.sourceName.replacingOccurrences(of: " · ", with: ", ")
    }

    private var otherWarnings: [String] {
        let mappingNotes = Set(plan.displayMappings.map(\.note))
        return plan.warnings.filter { !mappingNotes.contains($0) }.map {
            $0.contains("Hide other apps") ? "Other apps will be hidden, as set for this workspace." : $0
        }
    }
}

// MARK: - Running

private struct RunningPane: View {
    @Environment(AppState.self) private var state
    let plan: RestorePlan
    let live: LiveRestore

    private var items: [RestorePlan.Item] { plan.items.filter(\.isEnabled) }

    /// 0…1: each app counts once for opening and once per window arranged.
    private var fraction: Double {
        let total = items.reduce(0) { $0 + 1 + $1.windowCount }
        let done = items.reduce(0) { acc, i in
            acc + (live.apps[i.appName] == nil ? 0 : 1) + (live.windows[i.appName]?.done ?? 0)
        }
        return total == 0 ? 0 : min(1, Double(done) / Double(total))
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: plan.sourceKind == .profile ? "Restoring “\(plan.sourceName)”" : "Resuming where you left off",
                        subtitle: live.stage.replacingOccurrences(of: "…", with: "") + "…") {
                if let p = state.profiles.first(where: { $0.id == plan.sourceID }) {
                    ProfileGlyph(symbol: p.symbol, colorHex: p.colorHex, size: 36)
                } else {
                    Image(systemName: "clock.arrow.circlepath").font(.title).foregroundStyle(.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Restore progress")
                    if let note = plan.stickyNote { NoteQuote(text: note) }
                    KGroup {
                        ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                            let s = status(item)
                            ChecklistRow(bundleID: item.bundleID, name: item.appName, lines: item.actions,
                                         status: s.text, statusColor: s.failed ? KTheme.danger : .secondary) {
                                if s.finished {
                                    Image(systemName: s.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                        .foregroundStyle(s.failed ? KTheme.danger : KTheme.success)
                                } else if s.started {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "circle").foregroundStyle(.tertiary)
                                }
                            }
                            if i < items.count - 1 { KRowDivider(inset: Space.s + 18 + Space.s) }
                        }
                    }
                }
                .padding(.horizontal, Space.l).padding(.bottom, Space.l)
            }
            SheetFooter {
                EmptyView()
            } trailing: {
                Button("Done") {}.disabled(true).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func status(_ item: RestorePlan.Item) -> (text: String, started: Bool, finished: Bool, failed: Bool) {
        let outcome = live.apps[item.appName]
        let win = live.windows[item.appName]
        guard let outcome else {
            let first = items.first { live.apps[$0.appName] == nil }?.id == item.id
            return (first ? (item.isRunning ? "Checking…" : "Opening…") : "Waiting", first, false, false)
        }
        if !outcome.isSuccess { return (outcome.label, true, true, true) }
        if item.windowCount == 0 { return (outcome.label, true, true, false) }
        if let win, win.total > 0, win.done >= win.total { return ("\(Fmt.count(win.total, "window")) in place", true, true, false) }
        if win != nil { return ("Arranging \(Fmt.count(item.windowCount, "window"))…", true, false, false) }
        return (outcome.label, true, false, false)
    }
}

// MARK: - Report

private struct ReportPane: View {
    @Environment(AppState.self) private var state
    let report: RestorationReport
    @ViewState private var showWindows = false

    private var allGood: Bool {
        report.appsRestored == report.appResults.count && report.windowsRestored == report.windowResults.count
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: allGood ? "Everything is back" : "Restored with some problems",
                        subtitle: summary) {
                Image(systemName: allGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(allGood ? KTheme.success : KTheme.warning)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    if let note = report.stickyNote { NoteQuote(text: note) }
                    ForEach(report.displayMappings.compactMap { DisplayWords.sentence($0, done: true) }, id: \.self) { s in
                        Label(s, systemImage: "display.2").font(.callout).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: Space.xs) {
                        SectionLabel(text: "Apps", trailing: "\(report.appsRestored) of \(report.appResults.count)")
                        KGroup {
                            ForEach(Array(report.appResults.enumerated()), id: \.element.id) { i, r in
                                ChecklistRow(bundleID: r.bundleID, name: r.appName,
                                             lines: Array(r.restoredItems.prefix(3)) + (r.message.map { [$0] } ?? [])
                                                 + (r.restoredItems.count > 3 ? ["and \(r.restoredItems.count - 3) more"] : []),
                                             failures: r.failedItems.map { "Couldn't open \($0)" },
                                             status: r.outcome.label,
                                             statusColor: r.outcome.isSuccess ? .secondary : KTheme.danger) {
                                    Image(systemName: r.outcome.isSuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                        .foregroundStyle(r.outcome.isSuccess ? KTheme.success : KTheme.danger)
                                }
                                if i < report.appResults.count - 1 { KRowDivider(inset: Space.s + 18 + Space.s) }
                            }
                        }
                    }
                    if !report.windowResults.isEmpty {
                        DisclosureGroup(isExpanded: $showWindows) {
                            KGroup {
                                ForEach(Array(report.windowResults.enumerated()), id: \.element.id) { i, w in
                                    HStack(spacing: Space.s) {
                                        AppIcon(bundleID: w.bundleID, size: 18)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(w.title.isEmpty ? w.appName : w.title).lineLimit(1).truncationMode(.middle)
                                            if let d = w.spaceNote {
                                                Text(d).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                        Spacer(minLength: Space.s)
                                        Text(Self.label(w.outcome)).font(.callout)
                                            .foregroundStyle(w.outcome.isSuccess || w.outcome == .skipped ? .secondary : KTheme.warning)
                                    }
                                    .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
                                    if i < report.windowResults.count - 1 { KRowDivider(inset: Space.s + 18 + Space.s) }
                                }
                            }
                            .padding(.top, Space.xs)
                        } label: {
                            Text("Windows: \(report.windowsRestored) of \(report.windowResults.count) in place")
                                .font(.headline)
                        }
                    }
                    ForEach(report.notes.filter { n in !report.displayMappings.contains { $0.note == n } }, id: \.self) { n in
                        Label(n, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, Space.l).padding(.bottom, Space.l)
            }
            SheetFooter {
                EmptyView()
            } trailing: {
                Button("Done") { state.dismissRestore() }.keyboardShortcut(.defaultAction)
            }
        }
        .onAppear { showWindows = !allGood || report.windowResults.count <= 8 }
    }

    private var summary: String {
        let secs = report.duration < 10 ? String(format: "%.1f", report.duration) : "\(Int(report.duration.rounded()))"
        return "\(report.appsRestored) of \(Fmt.count(report.appResults.count, "app")) and \(report.windowsRestored) of \(Fmt.count(report.windowResults.count, "window")) restored in \(secs) seconds."
    }

    static func label(_ o: WindowRestoreOutcome) -> String {
        switch o {
        case .restoredExact: "In place"
        case .restoredAdapted: "Moved to fit"
        case .restoredLaunchOnly: "Opened, not moved"
        case .attributeUnsupported: "Can't be moved"
        case .permissionMissing: "Needs Accessibility"
        case .appTimedOut: "App didn't respond"
        case .windowNotFound: "Window not found"
        case .skipped: "Skipped"
        }
    }
}
