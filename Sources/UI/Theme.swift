// KinetiDesk design system
// ─────────────────────────────────────────────────────────────────────────────────────────────────
// Principle: a quiet, native Mac shell; the miniature desk (MonitorLayoutPreview) is the only
// ornament and carries the product's identity. Nothing decorative that does not carry information.
//
// Type      System text styles only, never ad hoc point sizes:
//           .title (22 bold) page hero · .title3 (15 semibold) sheet titles · .headline (13 semibold)
//           section and row titles · .body (13) · .callout (12) secondary lines · .subheadline (11)
//           metadata · .caption (10) desk captions. Times and durations always .monospacedDigit().
// Spacing   8-pt rhythm: 4 · 8 · 12 · 16 · 20 · 24 · 32 (`Space`). Page margins 24, section gap 24,
//           heading-to-content 8, row padding 8 × 12.
// Radii     6 small (thumbnails, swatches) · 10 grouped boxes and desk wells · 12 panels (HUD).
//           Nested shapes subtract their inset (inner = outer − padding).
// Colour    Semantic system colours (label, secondary, tertiary, separator, window/control
//           backgrounds) and the user's accent. Project colours appear only as 8-pt dots, thin bars
//           and the Calendar-style event tint on the timeline; never as large fills.
// Lines     1 physical pixel (`Hairline`, 1 / backingScale), separator colour.
// Controls  Real system controls: .bordered / .borderedProminent buttons (one prominent action per
//           screen, .large on heroes), Menu, Picker, Toggle(.switch / .checkbox), Form(.grouped),
//           Table, List(.inset / .sidebar), ContentUnavailableView, context menus, toolbars, sheets
//           with Cancel / Default at the bottom right.
// Motion    Only in response to the user, ≤ 0.25 s, disabled when Reduce Motion is on (`Motion`).
// Words     Sentence case, plain verbs, no ALL CAPS, no middle-dot joins, no internal identifiers.
import AppKit
import UniformTypeIdentifiers
import KinetiEngine
import KinetiModels
import SwiftUI

enum Space {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let s: CGFloat = 12
    static let m: CGFloat = 16
    static let l: CGFloat = 20
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

enum KTheme {
    static let bg        = Color(nsColor: .windowBackgroundColor)
    /// Grouped-box surface, as in System Settings.
    static let panel     = Color.dynamic(light: .white, dark: NSColor(white: 1, alpha: 0.05))
    /// Recessed surface the desk sits on.
    static let well      = Color.dynamic(light: NSColor(white: 0, alpha: 0.04), dark: NSColor(white: 0, alpha: 0.22))
    static let stroke    = Color(nsColor: .separatorColor)
    static let text      = Color(nsColor: .labelColor)
    static let textDim   = Color(nsColor: .secondaryLabelColor)
    static let textFaint = Color(nsColor: .tertiaryLabelColor)
    /// The user's system accent; the fictional demo pins blue so README images look the same for everyone.
    static var accent: Color { DemoMode.isActive ? Color(nsColor: .systemBlue) : Color.accentColor }
    static let success   = Color(nsColor: .systemGreen)
    static let warning   = Color(nsColor: .systemOrange)
    static let danger    = Color(nsColor: .systemRed)

    static let radiusSmall: CGFloat = 6
    static let radius: CGFloat = 10
    static let radiusPanel: CGFloat = 12

    /// Neutral wash that reads as "slightly raised" in both appearances.
    static func wash(_ amount: Double) -> Color {
        Color.dynamic(light: NSColor(white: 0, alpha: amount * 0.75), dark: NSColor(white: 1, alpha: amount))
    }
}

enum Motion {
    /// A short ease that collapses to no animation when Reduce Motion is on.
    static func quick(_ reduce: Bool) -> Animation? { reduce ? nil : .easeOut(duration: 0.2) }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        let v = UInt64(s, radix: 16) ?? 0x5E8BFF
        self.init(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255, opacity: 1)
    }

    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
    }

    /// Stable per-app hue (fallback icon tint only).
    static func app(_ bundleID: String) -> Color {
        var h: UInt64 = 1469598103934665603
        for b in bundleID.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return Color(hue: Double(h % 360) / 360, saturation: 0.42, brightness: 0.82)
    }

    static func project(_ name: String?, projects: [DetectedProject] = []) -> Color {
        guard let name else { return Color(nsColor: .systemGray) }
        if let p = projects.first(where: { $0.name == name }) { return Color(hex: p.colorHex) }
        return Color(hex: ProjectPalette.color(for: name))
    }
}

// MARK: - Formatting

enum Fmt {
    static func duration(_ t: TimeInterval) -> String {
        let m = Int(t / 60)
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        return "\(m / 60)h \(String(format: "%02d", m % 60))m"
    }

    static func time(_ d: Date) -> String {
        d.formatted(date: .omitted, time: .shortened)
    }

    static func range(_ a: Date, _ b: Date) -> String { "\(time(a)) to \(time(b))" }

    static func relative(_ d: Date) -> String {
        if abs(d.timeIntervalSinceNow) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: d, relativeTo: Date())
    }

    static func dayAndTime(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "Today at \(time(d))" }
        if cal.isDateInYesterday(d) { return "Yesterday at \(time(d))" }
        return d.formatted(.dateTime.weekday(.wide).hour().minute())
    }

    /// Time for today, "Yesterday", then weekday: for compact right-hand columns.
    static func shortWhen(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return time(d) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.abbreviated))
    }

    static func path(_ p: String) -> String { KinetiPaths.abbreviate(p) }

    static func count(_ n: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(n) \(n == 1 ? singular : (plural ?? singular + "s"))"
    }

    /// "Antigravity IDE, Terminal and Safari" / "A, B and 2 more".
    static func list(_ items: [String], max: Int = 3) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default:
            if items.count <= max { return items.dropLast().joined(separator: ", ") + " and " + items.last! }
            return items.prefix(max - 1).joined(separator: ", ") + " and \(items.count - (max - 1)) more"
        }
    }

    /// "Until 3:00 PM", "Until you turn it back on", "Recording is turned off".
    @MainActor static func pause(_ p: PrivacyController) -> String {
        guard let until = p.pausedUntil, until > Date() else {
            return p.rules.trackingEnabled ? "Recording" : "Recording is turned off"
        }
        if until == .distantFuture { return "Until you turn it back on" }
        let cal = Calendar.current
        if cal.isDateInToday(until) { return "Until \(time(until))" }
        if cal.isDateInTomorrow(until) { return "Until tomorrow at \(time(until))" }
        return "Until \(until.formatted(date: .abbreviated, time: .shortened))"
    }

    static func confidence(_ c: Double) -> String {
        c >= 0.75 ? "High confidence" : c >= 0.45 ? "Likely" : "Unsure"
    }
}

// MARK: - Surfaces

/// One physical pixel, in the separator colour.
struct Hairline: View {
    var vertical = false
    @Environment(\.displayScale) private var scale
    var body: some View {
        Rectangle().fill(KTheme.stroke)
            .frame(width: vertical ? 1 / scale : nil, height: vertical ? nil : 1 / scale)
    }
}

/// A System-Settings style group: one rounded box; rows separated with `KRowDivider()`.
struct KGroup<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.displayScale) private var scale
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: KTheme.radius, style: .continuous).fill(KTheme.panel))
            .overlay(RoundedRectangle(cornerRadius: KTheme.radius, style: .continuous)
                .strokeBorder(KTheme.stroke.opacity(0.6), lineWidth: 1 / scale))
    }
}

struct KRowDivider: View {
    var inset: CGFloat = Space.s
    var body: some View { Hairline().padding(.leading, inset) }
}

/// Section heading in the System Settings voice: .headline, optional trailing detail.
struct SectionLabel: View {
    let text: String
    var trailing: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.headline)
            Spacer()
            if let trailing {
                Text(trailing).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Space.xxs)
    }
}

// MARK: - Small vocabulary

struct ProjectDot: View {
    let color: Color
    var size: CGFloat = 8
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

/// Inline, quiet confidence: "High confidence 92%".
struct ConfidenceLabel: View {
    let confidence: Double
    var body: some View {
        let pct = Int((confidence * 100).rounded())
        Text("\(Fmt.confidence(confidence)) (\(pct)%)")
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .help("How sure KinetiDesk is about the project")
    }
}

/// Plain-language list of what a set of capabilities brings back.
enum CapabilityText {
    static func phrases(_ c: RestoreCapabilitySet) -> [String] {
        var out: [String] = []
        if c.contains(.workspacePath) { out.append("project folders") }
        if c.contains(.cwd) { out.append("terminal folders") }
        if c.contains(.tabs) { out.append("browser tabs") }
        if c.contains(.documents) { out.append("documents") }
        if c.contains(.geometry) { out.append("window layout") }
        return out
    }
}

/// The note you left yourself: a quiet quotation, not a sticky.
struct NoteQuote: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
            Image(systemName: "quote.opening").foregroundStyle(.secondary).font(.callout)
            Text(text).font(.body).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.s).padding(.vertical, Space.xs + 2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(KTheme.wash(0.05)))
    }
}

// MARK: - App icons

@MainActor
enum AppIconCache {
    private static var cache: [String: NSImage] = [:]

    /// The app's icon, or the system's generic application icon when it isn't installed.
    static func icon(for bundleID: String) -> NSImage? {
        if let i = cache[bundleID] { return i }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            let generic = NSWorkspace.shared.icon(for: .applicationBundle)
            cache[bundleID] = generic
            return generic
        }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        cache[bundleID] = img
        return img
    }
}

struct AppIcon: View {
    let bundleID: String
    var size: CGFloat = 18
    var body: some View {
        if let img = AppIconCache.icon(for: bundleID) {
            Image(nsImage: img).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            // Not installed: a neutral app-shaped placeholder at macOS icon proportions.
            RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
                .fill(Color(nsColor: .systemGray).opacity(0.35))
                .overlay(Image(systemName: "app.dashed").font(.system(size: size * 0.42)).foregroundStyle(.secondary))
                .frame(width: size * 0.8, height: size * 0.8)
                .frame(width: size, height: size)
        }
    }
}

/// Icons side by side (macOS icons have their own padding and shadow).
struct AppIconStack: View {
    let bundleIDs: [String]
    var size: CGFloat = 18
    var limit = 6
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(bundleIDs.prefix(limit).enumerated()), id: \.offset) { _, b in
                AppIcon(bundleID: b, size: size)
            }
            if bundleIDs.count > limit {
                Text("+\(bundleIDs.count - limit)").font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary).padding(.leading, 2)
            }
        }
    }
}

/// A workspace's identity: its symbol on a colour squircle, System Settings icon style.
struct ProfileGlyph: View {
    let symbol: String
    let colorHex: String
    var size: CGFloat = 28
    var body: some View {
        let c = Color(hex: colorHex)
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        shape.fill(c.gradient)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.48, weight: .medium)).foregroundStyle(.white))
            .frame(width: size, height: size)
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
