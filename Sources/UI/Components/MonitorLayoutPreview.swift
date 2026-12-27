// The desk, in miniature: the product's signature. Displays are drawn at their true size and
// arrangement (as in System Settings › Displays) with a wallpaper, menu bar and notch; windows are
// tiny macOS windows (title bar, traffic lights, real app icon, title when there is room), spaced
// apart slightly the way Mission Control does. A saved display that is not connected now is drawn
// as an empty dashed outline.
import KinetiModels
import SwiftUI

struct MonitorLayoutPreview: View {
    let displays: [DisplayFingerprint]
    let windows: [CapturedWindow]
    /// Currently connected displays; saved displays not in this list are drawn as disconnected.
    var connected: [DisplayFingerprint]? = nil
    var showLabels = true
    /// Pulls the wallpaper toward a workspace colour; nil = the house wallpaper.
    var tint: Color? = nil
    /// Hover a window for its title and size.
    var interactive = true

    @ViewState private var hovered: UUID?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var pixel

    var body: some View {
        GeometryReader { geo in
            let layout = Layout(displays: displays, size: geo.size, caption: showLabels ? 20 : 0)
            ZStack(alignment: .topLeading) {
                ForEach(displays) { d in screen(d, layout: layout) }
                ForEach(drawOrder) { w in window(w, layout: layout) }
                ForEach(displays) { d in caption(d, layout: layout) }
                if let id = hovered, let w = windows.first(where: { $0.id == id }) {
                    tooltip(w, layout: layout, size: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard interactive else { return }
                switch phase {
                case .active(let p): hovered = hit(p, layout: layout)
                case .ended: hovered = nil
                }
            }
        }
        .overlay {
            if displays.isEmpty {
                Text("No display information").font(.callout).foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let names = displays.map(\.name)
        return "Layout of \(Fmt.count(windows.count, "window")) on \(Fmt.list(names))"
    }

    // MARK: Layout

    /// Fits the union of display frames into the view, leaving `caption` points under the displays.
    private struct Layout {
        let scale: CGFloat
        let origin: CGPoint
        let bounds: CGRect

        init(displays: [DisplayFingerprint], size: CGSize, caption: CGFloat) {
            let union = displays.map(\.frame.cgRect).reduce(CGRect.null) { $0.union($1) }
            bounds = union.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : union
            let pad: CGFloat = 2
            let sx = (size.width - pad * 2) / max(bounds.width, 1)
            let sy = (size.height - pad * 2 - caption) / max(bounds.height, 1)
            scale = max(0.0001, min(sx, sy))
            let drawn = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            origin = CGPoint(x: ((size.width - drawn.width) / 2).rounded(),
                             y: ((size.height - caption - drawn.height) / 2).rounded())
        }

        func rect(_ f: FrameRect) -> CGRect {
            CGRect(x: origin.x + (f.x - bounds.minX) * scale, y: origin.y + (f.y - bounds.minY) * scale,
                   width: f.width * scale, height: f.height * scale)
        }
    }

    /// Screens sit a few points apart (as in the Displays pane) instead of touching.
    private func screenRect(_ d: DisplayFingerprint, _ layout: Layout) -> CGRect {
        let r = layout.rect(d.frame)
        let inset = displays.count > 1 ? min(5, max(2, r.width * 0.012)) : 0
        return r.insetBy(dx: inset, dy: inset)
    }

    /// Back-to-front: higher window index first; focused window last.
    private var drawOrder: [CapturedWindow] {
        windows.filter { !$0.isMinimized }.sorted {
            if $0.isFocused != $1.isFocused { return !$0.isFocused }
            return $0.windowIndex > $1.windowIndex
        }
    }

    private func isConnected(_ d: DisplayFingerprint) -> Bool {
        guard let connected else { return true }
        return connected.contains { $0.uuid == d.uuid }
    }

    private func display(of w: CapturedWindow) -> DisplayFingerprint? {
        displays.first { $0.uuid == w.displayUUID }
            ?? displays.first { $0.frame.cgRect.contains(CGPoint(x: w.absoluteFrame.cgRect.midX, y: w.absoluteFrame.cgRect.midY)) }
    }

    private static func screenRadius(_ r: CGRect) -> CGFloat { min(8, max(3, r.width * 0.016)) }

    // MARK: Screen

    @ViewBuilder
    private func screen(_ d: DisplayFingerprint, layout: Layout) -> some View {
        let r = screenRect(d, layout)
        let online = isConnected(d)
        let radius = Self.screenRadius(r)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let menuBar = max(2.5, (d.visibleFrame.y - d.frame.y) * layout.scale)
        Group {
            if online {
                ZStack(alignment: .top) {
                    Wallpaper(tint: tint, dark: scheme == .dark)
                    menuBarView(height: menuBar, width: r.width)
                    if d.isBuiltin && r.width > 50 {
                        UnevenRoundedRectangle(bottomLeadingRadius: menuBar * 0.4, bottomTrailingRadius: menuBar * 0.4,
                                               style: .continuous)
                            .fill(Color.black)
                            .frame(width: r.width * 0.11, height: menuBar)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(Color.black.opacity(scheme == .dark ? 0.9 : 0.55), lineWidth: max(1, min(3, r.width * 0.007))))
                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 3, y: 1.5)
            } else {
                shape.fill(KTheme.wash(0.035))
                    .overlay(shape.strokeBorder(KTheme.textFaint, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .overlay {
                        if r.height > 40 {
                            Image(systemName: "display.trianglebadge.exclamationmark")
                                .font(.system(size: min(22, r.height * 0.22)))
                                .foregroundStyle(.tertiary)
                        }
                    }
            }
        }
        .frame(width: r.width, height: r.height)
        .offset(x: r.minX, y: r.minY)
    }

    /// Translucent menu bar with a hint of menu titles and status items when it is big enough to read.
    private func menuBarView(height: CGFloat, width: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(.white.opacity(scheme == .dark ? 0.16 : 0.32))
            if height >= 4 {
                let h = max(1.5, height * 0.3)
                HStack(spacing: height * 0.7) {
                    Image(systemName: "apple.logo").font(.system(size: height * 0.55)).foregroundStyle(.white.opacity(0.85))
                    ForEach([1.6, 2.2, 1.9, 2.4], id: \.self) { w in
                        Capsule().fill(.white.opacity(0.55)).frame(width: height * w, height: h)
                    }
                    Spacer(minLength: 0)
                    ForEach([1.0, 1.0, 3.2], id: \.self) { w in
                        Capsule().fill(.white.opacity(0.55)).frame(width: height * w, height: h)
                    }
                }
                .padding(.horizontal, height * 0.9)
            }
        }
        .frame(width: width, height: height)
    }

    @ViewBuilder
    private func caption(_ d: DisplayFingerprint, layout: Layout) -> some View {
        if showLabels {
            let r = screenRect(d, layout)
            let online = isConnected(d)
            Text(online ? d.name : "\(d.name), not connected")
                .font(.caption)
                .foregroundStyle(online ? .secondary : .tertiary)
                .lineLimit(1).truncationMode(.middle)
                .frame(width: max(60, r.width), alignment: .center)
                .offset(x: r.minX - max(0, (60 - r.width) / 2), y: r.maxY + 5)
        }
    }

    // MARK: Window

    private func windowRect(_ w: CapturedWindow, _ layout: Layout) -> CGRect {
        var full = layout.rect(w.absoluteFrame)
        if let d = display(of: w) {
            let s = screenRect(d, layout)
            let menuBar = max(2.5, (d.visibleFrame.y - d.frame.y) * layout.scale)
            full = full.intersection(CGRect(x: s.minX, y: s.minY + menuBar, width: s.width, height: s.height - menuBar))
            if full.isNull { full = layout.rect(w.absoluteFrame) }
        }
        // Mission Control breathing room: windows sit inside their true frame so the wallpaper shows
        // between them; proportional to the display, so a tiled layout still reads as tiled.
        let screenW = display(of: w).map { screenRect($0, layout).width } ?? full.width
        let gap = max(1.5, min(7, screenW * 0.013))
        return full.insetBy(dx: gap, dy: gap)
    }

    @ViewBuilder
    private func window(_ w: CapturedWindow, layout: Layout) -> some View {
        let r = windowRect(w, layout)
        let online = display(of: w).map(isConnected) ?? true
        let isHover = hovered == w.id
        let dark = scheme == .dark
        let radius = min(6, max(2, min(r.width, r.height) * 0.03))
        let bar = min(16, max(4, r.height * 0.075))
        // One icon size for the whole desk (a fixed size in desktop points, scaled with the drawing),
        // shrunk only when a window is too small for it.
        let iconSize = max(10, min(min(48, max(14, layout.scale * 210)), min(r.width, r.height) * 0.42))
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        VStack(spacing: 0) {
            // Title bar
            HStack(spacing: bar * 0.3) {
                if bar >= 6 && r.width > 40 {
                    ForEach([Color(hex: "#FF5F57"), Color(hex: "#FEBC2E"), Color(hex: "#28C840")], id: \.self) { c in
                        Circle().fill(c).frame(width: bar * 0.4, height: bar * 0.4)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, bar * 0.45)
            .frame(height: bar)
            .background(dark ? Color(white: 0.24) : Color(white: 0.93))
            Rectangle().fill(dark ? Color.black.opacity(0.5) : Color.black.opacity(0.1)).frame(height: 1 / pixel)
            // Content: the app, legibly.
            VStack(spacing: max(2, iconSize * 0.1)) {
                AppIcon(bundleID: w.bundleID, size: iconSize)
                if showLabels && r.width > 96 && r.height > 74 {
                    VStack(spacing: 1) {
                        Text(w.appName)
                            .font(.system(size: min(12, max(9, iconSize * 0.26)), weight: .semibold))
                            .foregroundStyle(dark ? Color.white.opacity(0.85) : Color.black.opacity(0.75))
                        if r.height > 104 && r.width > 130 && !w.title.isEmpty && w.title != w.appName {
                            Text(w.title)
                                .font(.system(size: min(11, max(9, iconSize * 0.22))))
                                .foregroundStyle(dark ? Color.white.opacity(0.55) : Color.black.opacity(0.5))
                                .truncationMode(.tail)
                        }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(dark ? Color(white: 0.16) : Color(white: 0.985))
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(isHover ? KTheme.accent : (dark ? Color.white.opacity(0.14) : Color.black.opacity(0.14)),
                                    lineWidth: isHover ? 2 : 1 / pixel))
        .shadow(color: .black.opacity(w.isFocused ? 0.42 : 0.26), radius: min(8, max(1, r.width * 0.025)), y: min(3, max(0.5, r.width * 0.008)))
        .opacity(online ? 1 : 0.5)
        .frame(width: max(3, r.width), height: max(3, r.height))
        .offset(x: r.minX, y: r.minY)
    }

    private func tooltip(_ w: CapturedWindow, layout: Layout, size: CGSize) -> some View {
        let r = windowRect(w, layout)
        let width: CGFloat = 240
        let x = min(max(4, r.midX - width / 2), size.width - width - 4)
        let y = r.maxY + 6 + 64 > size.height ? max(4, r.minY - 70) : r.maxY + 6
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                AppIcon(bundleID: w.bundleID, size: 16)
                Text(w.appName).font(.headline)
            }
            if !w.title.isEmpty {
                Text(w.title).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Text("\(Int(w.absoluteFrame.width)) × \(Int(w.absoluteFrame.height)) points")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.tertiary)
        }
        .padding(Space.xs + 2)
        .frame(width: width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(KTheme.stroke, lineWidth: 1 / pixel))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .offset(x: x, y: y)
        .allowsHitTesting(false)
    }

    private func hit(_ p: CGPoint, layout: Layout) -> UUID? {
        drawOrder.reversed().first { windowRect($0, layout).contains(p) }?.id
    }
}

/// The house wallpaper: a soft, macOS-like abstract gradient. A workspace colour pulls one of the
/// colour fields toward it; light appearance uses the brighter "day" variant.
struct Wallpaper: View {
    var tint: Color?
    var dark = true

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            let base: [Color] = dark
                ? [Color(hex: "#141B33"), Color(hex: "#23214A"), Color(hex: "#0F2C3A")]
                : [Color(hex: "#9DB7F0"), Color(hex: "#C7B8F2"), Color(hex: "#A9DCE6")]
            ctx.fill(Path(rect), with: .linearGradient(Gradient(colors: base), startPoint: .zero,
                                                       endPoint: CGPoint(x: size.width, y: size.height)))
            var blobs = ctx
            blobs.addFilter(.blur(radius: max(4, size.width * 0.09)))
            let accent = tint ?? Color(hex: "#6F7CFF")
            func blob(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ c: Color) {
                let e = CGRect(x: size.width * x, y: size.height * y, width: size.width * w, height: size.height * h)
                blobs.fill(Path(ellipseIn: e), with: .color(c))
            }
            blob(-0.1, 0.25, 0.75, 0.9, accent.opacity(dark ? 0.75 : 0.65))
            blob(0.5, -0.25, 0.65, 0.75, Color(hex: dark ? "#3E7BD6" : "#7FB0FF").opacity(dark ? 0.55 : 0.6))
            blob(0.6, 0.6, 0.55, 0.6, Color(hex: dark ? "#1E8C8A" : "#8FE0D2").opacity(dark ? 0.5 : 0.65))
        }
    }
}
