// FROZEN CONTRACT — owned by Opus. Do not modify from worker agents.
import Foundation

/// A raw foreground span: one app / window was frontmost from `start` until `end`.
///
/// `ActivityCaptureEngine` opens a span when focus changes and closes the previous
/// one (setting `end`). Spans are what the "Apps" lane of the timeline renders and
/// what `ProjectInferenceEngine` clusters into `ActivitySession`s.
public struct ActivityEvent: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Hashable {
        /// Normal foreground app / window focus.
        case focus
        /// User idle (no input) — spans with this kind are excluded from project time.
        case idle
        /// Tracking paused / Private Mode — recorded without any app detail.
        case paused
        /// System asleep / screen locked.
        case asleep
    }

    public var id: UUID
    public var kind: Kind
    public var start: Date
    /// Equal to `start` while the span is still open.
    public var end: Date
    public var bundleID: String
    public var appName: String
    /// Redacted window title (nil when the app is title-excluded).
    public var windowTitle: String?
    /// `kAXDocumentAttribute` path or editor workspace path, if known.
    public var documentPath: String?
    /// Terminal working directory, if the frontmost app is a terminal.
    public var workingDirectory: String?
    /// Active browser URL (only with browser tab harvesting enabled; domain-filtered).
    public var url: String?
    /// Project assigned by inference / override (denormalized for fast timeline queries).
    public var projectName: String?

    public init(id: UUID = UUID(), kind: Kind = .focus, start: Date, end: Date? = nil, bundleID: String,
                appName: String, windowTitle: String? = nil, documentPath: String? = nil,
                workingDirectory: String? = nil, url: String? = nil, projectName: String? = nil) {
        self.id = id; self.kind = kind; self.start = start; self.end = end ?? start
        self.bundleID = bundleID; self.appName = appName; self.windowTitle = windowTitle
        self.documentPath = documentPath; self.workingDirectory = workingDirectory; self.url = url
        self.projectName = projectName
    }

    public var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }
}
