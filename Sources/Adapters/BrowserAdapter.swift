// Browsers: opt-in tab capture via bounded AppleScript, tab restore via NSWorkspace.
//
// Privacy:
//  * Nothing is read unless `PrivacyRules.browserTabHarvesting` is on.
//  * Chromium browsers: windows whose `mode` is "incognito" are skipped; if the mode cannot be
//    read the window is skipped too (fail closed). Arc: `incognito of window`, same fail-closed rule.
//  * Safari cannot report private windows over AppleScript, so none can be filtered there;
//    `PrivacyRules.excludedDomains` is the only protection (applied to every URL).
//  * Only http(s) URLs are kept, and every URL passes `PrivacyRules.allowsURL`.
import Foundation
import KinetiModels

public struct BrowserAdapter: AppAdapter {
    public let id = "browser"
    public let displayName = "Browsers"
    public let supportedBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "company.thebrowser.Browser", // Arc
        "com.brave.Browser",
        "com.microsoft.edgemac",
    ]
    public let capabilities: RestoreCapabilitySet = [.launch, .geometry, .tabs]

    /// Upper bound on tabs kept per browser.
    static let maxTabs = 200

    public init() {}

    enum Flavor: Equatable {
        case safari, chromium, arc
    }

    static func flavor(forBundleID bundleID: String) -> Flavor {
        switch bundleID {
        case "com.apple.Safari": .safari
        case "company.thebrowser.Browser": .arc
        default: .chromium
        }
    }

    // MARK: Scripts

    /// Output format, one tab per line: `windowIndex<TAB>isActive<TAB>url<TAB>title`
    /// (windowIndex is 0-based, front window first).
    static func tabListScript(forBundleID bundleID: String) -> String {
        let flavor = flavor(forBundleID: bundleID)
        switch flavor {
        case .safari:
            return """
            tell application id "\(bundleID)"
              set out to ""
              set wi to 0
              repeat with w in windows
                try
                  set urls to URL of every tab of w
                  set names to name of every tab of w
                  set ai to index of current tab of w
                  repeat with i from 1 to (count of urls)
                    set u to item i of urls
                    set n to item i of names
                    if u is missing value then set u to ""
                    if n is missing value then set n to ""
                    set act to "0"
                    if i is ai then set act to "1"
                    set out to out & wi & tab & act & tab & u & tab & n & linefeed
                  end repeat
                end try
                set wi to wi + 1
              end repeat
              return out
            end tell
            """
        case .chromium, .arc:
            return """
            tell application id "\(bundleID)"
              set out to ""
              set wi to 0
              repeat with w in windows
                try
                  \(privateGuard(flavor))
                  if not isPrivate then
                    set urls to URL of every tab of w
                    set names to title of every tab of w
                    set ai to active tab index of w
                    repeat with i from 1 to (count of urls)
                      set act to "0"
                      if i is ai then set act to "1"
                      set out to out & wi & tab & act & tab & (item i of urls) & tab & (item i of names) & linefeed
                    end repeat
                  end if
                end try
                set wi to wi + 1
              end repeat
              return out
            end tell
            """
        }
    }

    /// Output: `url<TAB>title` of the front window's active tab (empty for private/unreadable windows).
    static func activeTabScript(forBundleID bundleID: String) -> String {
        let flavor = flavor(forBundleID: bundleID)
        switch flavor {
        case .safari:
            return """
            tell application id "\(bundleID)"
              if (count of windows) is 0 then return ""
              set t to current tab of front window
              return (URL of t) & tab & (name of t)
            end tell
            """
        case .chromium, .arc:
            return """
            tell application id "\(bundleID)"
              if (count of windows) is 0 then return ""
              set w to front window
              \(privateGuard(flavor))
              if isPrivate then return ""
              set t to active tab of w
              return (URL of t) & tab & (title of t)
            end tell
            """
        }
    }

    /// AppleScript that sets `isPrivate` for window `w`; true unless the window is positively normal.
    private static func privateGuard(_ flavor: Flavor) -> String {
        switch flavor {
        case .safari:
            return "set isPrivate to false"
        case .chromium:
            return """
            set isPrivate to true
                  try
                    set isPrivate to ((mode of w) is "incognito")
                  end try
            """
        case .arc:
            return """
            set isPrivate to true
                  try
                    set isPrivate to (incognito of w)
                  on error
                    try
                      set isPrivate to ((mode of w) is "incognito")
                    end try
                  end try
            """
        }
    }

    // MARK: Parsing & filtering (pure)

    /// True for http(s) URLs with a host that pass the privacy domain filter.
    static func isCapturable(_ urlString: String, privacy: PrivacyRules) -> Bool {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return false }
        return privacy.allowsURL(urlString)
    }

    /// Parse `tabListScript` output into tabs, dropping non-web and privacy-excluded URLs.
    static func parseTabListing(_ text: String, privacy: PrivacyRules, limit: Int = BrowserAdapter.maxTabs) -> [BrowserTab] {
        var tabs: [BrowserTab] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3, let window = Int(fields[0].trimmingCharacters(in: .whitespaces)) else { continue }
            let url = fields[2].trimmingCharacters(in: .whitespaces)
            guard isCapturable(url, privacy: privacy) else { continue }
            let rawTitle = fields.count > 3 ? fields[3] : ""
            tabs.append(BrowserTab(url: url, title: privacy.redact(rawTitle), windowIndex: window,
                                   isActive: fields[1] == "1"))
            if tabs.count >= limit { break }
        }
        return tabs
    }

    /// Parse `activeTabScript` output.
    static func parseActiveTab(_ text: String, privacy: PrivacyRules) -> (url: String, title: String)? {
        let fields = text.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let first = fields.first else { return nil }
        let url = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isCapturable(url, privacy: privacy) else { return nil }
        return (url, privacy.redact(fields.count > 1 ? fields[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""))
    }

    // MARK: AppAdapter

    public func capture(app: RunningAppInfo, windows: [CapturedWindow], options: CaptureOptions) async -> AppResource {
        var tabs: [BrowserTab] = []
        if options.includeBrowserTabs, !options.privacy.isExcluded(bundleID: app.bundleID),
           let out = await AdapterSupport.runOSAScript(Self.tabListScript(forBundleID: app.bundleID),
                                                       timeout: options.appleEventTimeout) {
            tabs = Self.parseTabListing(out, privacy: options.privacy)
        }
        var caps: RestoreCapabilitySet = [.launch, .geometry]
        if !tabs.isEmpty { caps.insert(.tabs) }
        return AppResource(bundleID: app.bundleID, appName: app.name, adapterID: id, browserTabs: tabs,
                           capabilities: caps)
    }

    public func liveContext(app: RunningAppInfo, focusedWindow: CapturedWindow?,
                            options: CaptureOptions) async -> LiveAppContext {
        guard options.includeBrowserTabs, !options.privacy.isExcluded(bundleID: app.bundleID),
              let out = await AdapterSupport.runOSAScript(Self.activeTabScript(forBundleID: app.bundleID),
                                                          timeout: options.appleEventTimeout),
              let tab = Self.parseActiveTab(out, privacy: options.privacy) else { return .empty }
        return LiveAppContext(url: tab.url, urlTitle: tab.title.isEmpty ? nil : tab.title)
    }

    public func plannedActions(for resource: AppResource) -> [String] {
        let tabs = resource.browserTabs
        if tabs.isEmpty { return ["Launch \(resource.appName)"] }
        let windows = Set(tabs.map(\.windowIndex)).count
        let hosts = AdapterSupport.unique(tabs.compactMap { URL(string: $0.url)?.host }).prefix(3).joined(separator: ", ")
        return ["Open \(tabs.count) tab\(tabs.count == 1 ? "" : "s") from \(windows) window\(windows == 1 ? "" : "s") in \(resource.appName)"
                + (hosts.isEmpty ? "" : " (\(hosts)…)")]
    }

    public func restore(_ resource: AppResource, options: RestoreOptions) async -> AppRestoreResult {
        var urls: [URL] = []
        var skipped: [String] = []
        for tab in resource.browserTabs {
            if Self.isCapturable(tab.url, privacy: options.privacy), let u = URL(string: tab.url) {
                urls.append(u)
            } else {
                skipped.append("\(tab.url) — excluded by privacy rules")
            }
        }
        let targets = urls.isEmpty ? [] : [AdapterSupport.OpenTarget(
            label: "\(urls.count) tabs", urls: urls, labels: urls.map(\.absoluteString))]
        var result = await AdapterSupport.restore(resource: resource, adapterID: id, options: options, targets: targets)
        if !skipped.isEmpty, options.openResources {
            result.failedItems += skipped
            if result.outcome == .resourcesOpened { result.outcome = .partiallyRestored }
        }
        return result
    }
}
