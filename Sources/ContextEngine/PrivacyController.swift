// OPUS — Privacy state: pause / Private Mode, exclusions, redaction, retention.
//
// Guarantees enforced across KinetiDesk: no screenshots, no keystrokes, no clipboard,
// no network. Everything ContextSwitch records passes through `sanitize(_:)`.
import Foundation
import KinetiModels
import Observation

@MainActor
@Observable
public final class PrivacyController {
    public private(set) var rules: PrivacyRules
    /// `.distantFuture` = paused indefinitely; nil = not paused.
    public private(set) var pausedUntil: Date?

    /// Called whenever rules or pause state change (AppState persists them).
    @ObservationIgnored public var onChange: ((PrivacyRules, Date?) -> Void)?

    public init(rules: PrivacyRules = .default, pausedUntil: Date? = nil) {
        self.rules = rules
        self.pausedUntil = pausedUntil
    }

    // MARK: Pause / Private Mode

    /// True while Private Mode is on or tracking is disabled.
    public var isPaused: Bool {
        if !rules.trackingEnabled { return true }
        guard let until = pausedUntil else { return false }
        return until > Date()
    }

    public var isPrivateMode: Bool {
        guard let until = pausedUntil else { return false }
        return until > Date()
    }

    /// Pause for `minutes`, or indefinitely when nil.
    public func pause(minutes: Int? = nil) {
        pausedUntil = minutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) } ?? .distantFuture
        notify()
    }

    public func pauseUntilTomorrow() {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date())) ?? Date()
        pausedUntil = cal.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow)
        notify()
    }

    public func resume() {
        pausedUntil = nil
        if !rules.trackingEnabled { rules.trackingEnabled = true }
        notify()
    }

    public func togglePrivateMode() {
        if isPrivateMode { resume() } else { pause() }
    }

    /// Clears an expired pause; returns true if state changed.
    @discardableResult public func expireIfNeeded() -> Bool {
        if let until = pausedUntil, until <= Date() {
            pausedUntil = nil
            notify()
            return true
        }
        return false
    }

    public var pauseDescription: String {
        guard let until = pausedUntil, until > Date() else {
            return rules.trackingEnabled ? "Tracking" : "Tracking off"
        }
        if until == .distantFuture { return "Private Mode" }
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = Calendar.current.isDateInToday(until) ? .none : .short
        return "Paused until \(f.string(from: until))"
    }

    // MARK: Rules

    public func update(_ mutate: (inout PrivacyRules) -> Void) {
        var copy = rules
        mutate(&copy)
        guard copy != rules else { return }
        rules = copy
        notify()
    }

    public func setTrackingEnabled(_ enabled: Bool) { update { $0.trackingEnabled = enabled } }
    public func setRetentionDays(_ days: Int) { update { $0.retentionDays = days } }
    public func setBrowserTabHarvesting(_ on: Bool) { update { $0.browserTabHarvesting = on } }

    public func exclude(bundleID: String) { update { $0.excludedBundleIDs.insert(bundleID) } }
    public func include(bundleID: String) {
        update { $0.excludedBundleIDs.remove(bundleID); $0.titleExcludedBundleIDs.remove(bundleID) }
    }
    public func excludeTitles(bundleID: String) { update { $0.titleExcludedBundleIDs.insert(bundleID) } }

    public func addExcludedDomain(_ domain: String) {
        let d = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !d.isEmpty else { return }
        update { if !$0.excludedDomains.contains(d) { $0.excludedDomains.append(d) } }
    }
    public func removeExcludedDomain(_ domain: String) { update { $0.excludedDomains.removeAll { $0 == domain } } }

    /// Adds a regex after validating it compiles. Returns false for invalid patterns.
    @discardableResult public func addRedactionPattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty, (try? NSRegularExpression(pattern: pattern)) != nil else { return false }
        update { if !$0.redactionPatterns.contains(pattern) { $0.redactionPatterns.append(pattern) } }
        return true
    }
    public func removeRedactionPattern(_ pattern: String) { update { $0.redactionPatterns.removeAll { $0 == pattern } } }

    // MARK: Enforcement

    public func shouldRecord(bundleID: String) -> Bool {
        !isPaused && !rules.isExcluded(bundleID: bundleID)
    }

    /// Apply title exclusion, redaction and URL filtering. Returns nil when the event must not be stored.
    public func sanitize(_ event: ActivityEvent) -> ActivityEvent? {
        if event.kind != .focus { return event }
        guard shouldRecord(bundleID: event.bundleID) else { return nil }
        var e = event
        if rules.allowsTitle(for: e.bundleID) {
            e.windowTitle = e.windowTitle.map(rules.redact)
        } else {
            e.windowTitle = nil
        }
        if let url = e.url, !rules.browserTabHarvesting || !rules.allowsURL(url) { e.url = nil }
        return e
    }

    /// Cut-off date for retention purges, nil when keeping forever.
    public var retentionCutoff: Date? {
        guard rules.retentionDays > 0 else { return nil }
        return Calendar.current.date(byAdding: .day, value: -rules.retentionDays, to: Date())
    }

    private func notify() { onChange?(rules, pausedUntil) }
}
