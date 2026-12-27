// Edit a workspace: a grouped Form in a sheet, Cancel and Save at the bottom right.
import KinetiModels
import SwiftUI

struct ProfileEditorView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @ViewState var profile: WorkspaceProfile

    private let symbols: [(String, String)] = [
        ("square.grid.2x2", "Grid"), ("server.rack", "Server"), ("chevron.left.forwardslash.chevron.right", "Code"),
        ("hammer", "Hammer"), ("paintbrush.pointed", "Brush"), ("doc.text", "Document"), ("terminal", "Terminal"),
        ("globe", "Globe"), ("chart.xyaxis.line", "Chart"), ("tray.full", "Tray"), ("square.on.circle", "Shapes"),
        ("film", "Film"), ("book", "Book"), ("briefcase", "Briefcase"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(spacing: Space.s) {
                        ProfileGlyph(symbol: profile.symbol, colorHex: profile.colorHex, size: 40)
                        TextField("Name", text: $profile.name, prompt: Text("Workspace name"))
                            .labelsHidden()
                            .font(.title3)
                            .textFieldStyle(.plain)
                    }
                    Picker("Symbol", selection: $profile.symbol) {
                        ForEach(symbolChoices, id: \.0) { s, name in
                            Label(name, systemImage: s).tag(s)
                        }
                    }
                    LabeledContent("Colour") {
                        HStack(spacing: Space.xs) {
                            ForEach(ProjectPaletteColors.named, id: \.hex) { c in
                                let on = profile.colorHex.caseInsensitiveCompare(c.hex) == .orderedSame
                                Button { profile.colorHex = c.hex } label: {
                                    Circle().fill(Color(hex: c.hex)).frame(width: 16, height: 16)
                                        .overlay(Circle().strokeBorder(.white, lineWidth: on ? 2 : 0).padding(1))
                                        .overlay(Circle().strokeBorder(Color.primary.opacity(on ? 0.5 : 0), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help(c.name)
                                .accessibilityLabel(c.name)
                                .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                    }
                    Picker("Project", selection: Binding(get: { profile.projectName ?? "" },
                                                         set: { profile.projectName = $0.isEmpty ? nil : $0 })) {
                        Text("None").tag("")
                        ForEach(state.projects) { p in Text(p.name).tag(p.name) }
                    }
                    TextField("Note", text: $profile.notes, prompt: Text("Shown when you restore this workspace"), axis: .vertical)
                        .lineLimit(2...4)
                    Toggle("Hide other apps when restoring", isOn: $profile.hideOtherApps)
                }

                Section("Layout") {
                    MonitorLayoutPreview(displays: profile.displays, windows: profile.windows, connected: state.displays,
                                         tint: Color(hex: profile.colorHex))
                        .frame(height: 190)
                        .padding(.vertical, Space.xs)
                }

                Section {
                    ForEach($profile.apps) { $app in
                        AppResourceEditor(app: $app, windowCount: profile.windows(for: app.bundleID).count) {
                            let bid = app.bundleID
                            profile.apps.removeAll { $0.id == app.id }
                            profile.windows.removeAll { $0.bundleID == bid }
                        }
                    }
                } header: {
                    Text("Apps")
                } footer: {
                    Text("To add apps, arrange your desktop and choose Update from Current Desktop in the workspace's menu.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            Hairline()
            HStack(spacing: Space.xs) {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    profile.updatedAt = Date()
                    state.save(profile)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .controlSize(.large)
            .padding(.horizontal, Space.l).padding(.vertical, Space.m)
        }
        .frame(width: 620, height: 720)
    }

    private var symbolChoices: [(String, String)] {
        symbols.contains { $0.0 == profile.symbol } ? symbols : [(profile.symbol, "Current")] + symbols
    }
}

private struct AppResourceEditor: View {
    @Binding var app: AppResource
    let windowCount: Int
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.s) {
                AppIcon(bundleID: app.bundleID, size: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text(app.appName)
                    Text(windowCount == 0 ? "Opens without arranging windows" : "Arranges \(Fmt.count(windowCount, "window"))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Open if not running", isOn: $app.launchIfNeeded).toggleStyle(.checkbox)
                Button(action: onRemove) { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
                    .help("Remove \(app.appName) from this workspace")
                    .accessibilityLabel("Remove \(app.appName)")
            }
            PathList(title: "Project folders", items: $app.workspacePaths, display: Fmt.path)
            PathList(title: "Terminal folders", items: $app.terminalDirectories, display: Fmt.path)
            PathList(title: "Documents", items: $app.documentPaths, display: Fmt.path)
            if !app.browserTabs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tabs").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(Array(app.browserTabs.enumerated()), id: \.offset) { i, tab in
                        HStack {
                            Text(tab.title.isEmpty ? tab.url : tab.title).font(.callout).lineLimit(1)
                            Spacer()
                            Button { app.browserTabs.remove(at: i) } label: { Image(systemName: "xmark") }
                                .buttonStyle(.borderless).foregroundStyle(.tertiary).help("Remove tab")
                        }
                    }
                }
                .padding(.leading, 24 + Space.s)
            }
        }
        .padding(.vertical, Space.xxs)
    }
}

private struct PathList: View {
    let title: String
    @Binding var items: [String]
    let display: (String) -> String

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { i, p in
                    HStack {
                        Text(display(p)).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { items.remove(at: i) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless).foregroundStyle(.tertiary).help("Remove")
                    }
                }
            }
            .padding(.leading, 24 + Space.s)
        }
    }
}
