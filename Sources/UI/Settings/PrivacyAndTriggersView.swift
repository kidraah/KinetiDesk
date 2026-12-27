// Privacy and settings, built the way System Settings is: a grouped Form, one setting per row,
// explanations as row subtitles and section footers, standard switches, pop-up buttons and menus.
import AppKit
import KinetiModels
import SwiftUI

struct PrivacyAndTriggersView: View {
    @Environment(AppState.self) private var state
    @ViewState private var confirmWipe = false
    @ViewState private var newDomain = ""
    @ViewState private var newPattern = ""
    @ViewState private var patternError = false

    var body: some View {
        GeometryReader { g in
            ScrollViewReader { proxy in
                form.contentMargins(.horizontal, max(Space.xl, (g.size.width - 720) / 2), for: .scrollContent)
                    .onAppear {
                        // Demo captures can open the page at a section: --scroll-to permissions
                        if let id = DemoMode.argument("scroll-to") {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { proxy.scrollTo(id, anchor: .top) }
                        }
                    }
            }
        }
        .confirmationDialog("Erase all history?", isPresented: $confirmWipe) {
            Button("Erase History", role: .destructive) { state.wipeAllHistory() }
        } message: {
            Text("Deletes every recorded activity, session, snapshot and restore report. Workspaces and settings are kept. This can't be undone.")
        }
    }

    private var form: some View {
        Form {
            overview
            recording
            apps
            websites
            titles
            snapshots.id("snapshots")
            permissions.id("permissions")
            tools
            erase
        }
        .formStyle(.grouped)
    }

    // MARK: Overview

    private var overview: some View {
        Section {
            HStack(alignment: .center, spacing: Space.s) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(nsColor: .systemBlue).gradient)
                    .overlay(Image(systemName: "hand.raised.fill").font(.title2).foregroundStyle(.white))
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Everything stays on this Mac").font(.headline)
                    Text("No screenshots, keystrokes or clipboard, and nothing is sent anywhere. History lives in a private database only your user account can read.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, Space.xxs)
        }
    }

    // MARK: Recording

    private var recording: some View {
        let p = state.privacy
        return Section("Recording") {
            Toggle(isOn: Binding(get: { p.rules.trackingEnabled }, set: { p.setTrackingEnabled($0) })) {
                Text("Record the apps and windows you use")
                Text("Only the app in front, its window title and folder. Used for Resume and the timeline.")
            }
            LabeledContent {
                if p.isPrivateMode {
                    Button("Resume Recording") { p.resume() }
                } else {
                    Menu("Pause") {
                        Button("For 15 Minutes") { p.pause(minutes: 15) }
                        Button("For 1 Hour") { p.pause(minutes: 60) }
                        Button("Until Tomorrow") { p.pauseUntilTomorrow() }
                        Button("Until I Turn It Back On") { p.pause() }
                    }
                    .fixedSize()
                }
            } label: {
                Text("Private Mode")
                Text(p.isPrivateMode ? "Paused. \(Fmt.pause(p))." : "Stop recording for a while. Also in the menu bar, or press ⇧⌘P.")
            }
            Picker("Keep history for", selection: Binding(get: { p.rules.retentionDays },
                                                          set: { p.setRetentionDays($0); state.applyRetention() })) {
                Text("7 days").tag(7)
                Text("30 days").tag(30)
                Text("90 days").tag(90)
                Text("Forever").tag(0)
            }
        }
    }

    // MARK: Exclusions

    private var runningApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    private var apps: some View {
        let p = state.privacy
        return Section {
            ForEach(p.rules.excludedBundleIDs.sorted { appName($0) < appName($1) }, id: \.self) { bid in
                appRow(bid, detail: nil) { p.include(bundleID: bid) }
            }
            ForEach(p.rules.titleExcludedBundleIDs.sorted { appName($0) < appName($1) }, id: \.self) { bid in
                appRow(bid, detail: "App name only, never window titles") { p.include(bundleID: bid) }
            }
            HStack(spacing: Space.xs) {
                Spacer()
                Menu("Hide Window Titles for…") {
                    ForEach(runningApps, id: \.processIdentifier) { app in
                        Button(app.localizedName ?? "") { if let b = app.bundleIdentifier { p.excludeTitles(bundleID: b) } }
                    }
                }
                .fixedSize()
                Menu("Add App…") {
                    ForEach(runningApps, id: \.processIdentifier) { app in
                        Button(app.localizedName ?? app.bundleIdentifier ?? "") {
                            if let b = app.bundleIdentifier { state.excludeAndForget(bundleID: b) }
                        }
                    }
                }
                .fixedSize()
            }
        } header: {
            Text("Never record these apps")
        } footer: {
            Text("Adding an app also deletes what was already recorded for it. Password managers are excluded from the start.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func appRow(_ bid: String, detail: String?, remove: @escaping () -> Void) -> some View {
        HStack(spacing: Space.xs) {
            AppIcon(bundleID: bid, size: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(appName(bid))
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer()
            removeButton(remove)
        }
    }

    private var websites: some View {
        let p = state.privacy
        return Section("Never record these websites") {
            ForEach(p.rules.excludedDomains, id: \.self) { d in
                HStack {
                    Text(d)
                    Spacer()
                    removeButton { p.removeExcludedDomain(d) }
                }
            }
            HStack(spacing: Space.xs) {
                TextField("Website", text: $newDomain, prompt: Text("example.com"))
                    .labelsHidden()
                    .onSubmit(addDomain)
                Button("Add", action: addDomain)
                    .disabled(newDomain.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private var titles: some View {
        let p = state.privacy
        return Section {
            ForEach(p.rules.redactionPatterns, id: \.self) { r in
                HStack {
                    Text(r).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    removeButton { p.removeRedactionPattern(r) }
                }
            }
            HStack(spacing: Space.xs) {
                TextField("Pattern", text: $newPattern, prompt: Text("(?i)secret-project"))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .onSubmit(addPattern)
                    .onChange(of: newPattern) { _, _ in patternError = false }
                Button("Add", action: addPattern).disabled(newPattern.isEmpty)
            }
        } header: {
            Text("Hide text in window titles")
        } footer: {
            Text(patternError ? "That isn't a valid regular expression." : "Matching text is removed before anything is saved. Uses regular expressions.")
                .font(.callout).foregroundStyle(patternError ? KTheme.danger : .secondary)
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "minus.circle") }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Remove")
            .accessibilityLabel("Remove")
    }

    private func addDomain() {
        let d = newDomain.trimmingCharacters(in: .whitespaces)
        guard !d.isEmpty else { return }
        state.privacy.addExcludedDomain(d)
        newDomain = ""
    }

    private func addPattern() {
        patternError = !state.privacy.addRedactionPattern(newPattern)
        if !patternError { newPattern = "" }
    }

    // MARK: Snapshots

    private var snapshots: some View {
        Section {
            Picker("Save a snapshot", selection: Binding(get: { state.autoSnapshotMinutes }, set: { state.setAutoSnapshot(minutes: $0) })) {
                Text("Every 15 minutes").tag(15)
                Text("Every 30 minutes").tag(30)
                Text("Every hour").tag(60)
                Text("Never").tag(0)
            }
            Toggle("Open KinetiDesk at login", isOn: Binding(get: { state.launchAtLogin }, set: { state.setLaunchAtLogin($0) }))
        } header: {
            Text("Snapshots")
        } footer: {
            Text("A snapshot is also saved when your Mac goes to sleep. Press ⇧⌘K anywhere to leave yourself a note before you close the lid.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Permissions

    private var permissions: some View {
        let p = state.privacy
        return Section {
            LabeledContent {
                if state.accessibilityTrusted {
                    HStack(spacing: Space.xxs + 1) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(KTheme.success)
                        Text("Allowed").foregroundStyle(.secondary)
                    }
                } else {
                    Button("Open System Settings…") { state.requestAccessibility() }
                }
            } label: {
                Text("Accessibility")
                Text("Lets KinetiDesk move windows back into place. Apps, folders, tabs and terminals reopen without it.")
            }
            Toggle(isOn: Binding(get: { p.rules.browserTabHarvesting }, set: { p.setBrowserTabHarvesting($0) })) {
                Text("Remember browser tabs")
                Text("Reads open tabs in Safari, Chrome, Arc, Brave and Edge so they can reopen. macOS asks once per browser. Private windows are skipped where the browser reports them.")
            }
            Toggle(isOn: Binding(get: { state.lookInsideProtectedFolders }, set: { state.setLookInsideProtectedFolders($0) })) {
                Text("Detect projects in Desktop, Documents and Downloads")
                Text("When this is off, KinetiDesk never opens these folders, iCloud Drive or external drives, so macOS never asks. Turn it on if you keep projects there; macOS will ask once per folder.")
            }
        } header: {
            Text("Permissions")
        } footer: {
            Text("KinetiDesk needs one permission: Accessibility, to move windows. The only other features that make macOS ask are the two switches above, and only after you turn them on.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: Tools

    private var tools: some View {
        Section("Command line and terminal") {
            LabeledContent {
                Menu("Install for…") {
                    ForEach(ShellKind.allCases, id: \.self) { shell in
                        Button(shell.rawValue) { installHook(shell) }
                    }
                }
                .fixedSize()
            } label: {
                Text("Terminal folder tracking")
                Text("Optional. Shows KinetiDesk which folder each terminal tab is in. Writes a small file to ~/.config/kinetidesk and never edits your shell settings.")
            }
            LabeledContent {
                Button("Copy Link Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("ln -sf \"\(Bundle.main.bundlePath)/Contents/MacOS/kdesk\" ~/.local/bin/kdesk", forType: .string)
                    state.flash("Copied. Paste it into Terminal.")
                }
            } label: {
                Text("Command-line tool")
                Text(state.ipcListening || DemoMode.isActive ? "kdesk is ready. Link it into your PATH to use it from any terminal."
                     : "kdesk can't connect right now. Another copy of KinetiDesk may be running.")
            }
        }
    }

    private func installHook(_ shell: ShellKind) {
        do {
            let r = try state.shellHooks.install(for: shell)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(r.sourceLine, forType: .string)
            state.flash("Installed. The line to add to your shell settings is on the clipboard.")
        } catch {
            state.flash("Couldn't install: \(error.localizedDescription)")
        }
    }

    // MARK: Erase

    private var erase: some View {
        Section {
            LabeledContent {
                Button("Erase History…", role: .destructive) { confirmWipe = true }
            } label: {
                Text("Erase all history")
                Text("Deletes activity, sessions, snapshots and restore reports. Keeps your workspaces and settings.")
            }
        }
    }

    private func appName(_ bid: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        let known = ["com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7",
                     "com.bitwarden.desktop": "Bitwarden", "com.dashlane.dashlanephonefinal": "Dashlane",
                     "com.lastpass.LastPass": "LastPass", "com.apple.keychainaccess": "Keychain Access",
                     "com.apple.Passwords": "Passwords"]
        return known[bid] ?? bid
    }
}
