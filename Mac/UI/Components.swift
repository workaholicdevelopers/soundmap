import AppKit
import SoundmapCore
import SwiftUI

// MARK: - App icons

/// Real app icons from the system, plus each icon's glow colour.
@MainActor
public final class IconCache {
    public static let shared = IconCache()
    private var images: [String: NSImage] = [:]
    private var colors: [String: Color] = [:]

    public func icon(_ bundleID: String, pids: [Int32] = []) -> NSImage {
        if let i = images[bundleID] { return i }
        var img: NSImage?
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            img = NSWorkspace.shared.icon(forFile: url.path)
        } else if let pid = pids.first, let app = NSRunningApplication(processIdentifier: pid), let i = app.icon {
            img = i
        }
        let out = img ?? NSWorkspace.shared.icon(for: .application)
        images[bundleID] = out
        return out
    }

    /// Average colour of the icon's saturated pixels (used for the glow ring).
    public func glow(_ bundleID: String, pids: [Int32] = []) -> Color {
        if let c = colors[bundleID] { return c }
        let img = icon(bundleID, pids: pids)
        var color = Color(hex: 0x5EEAD4)
        let n = 16
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            img.draw(in: NSRect(x: 0, y: 0, width: n, height: n))
            NSGraphicsContext.restoreGraphicsState()
            var r = 0.0, g = 0.0, b = 0.0, w = 0.0
            for x in 0..<n { for y in 0..<n {
                guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5 else { continue }
                let mx = max(c.redComponent, c.greenComponent, c.blueComponent), mn = min(c.redComponent, c.greenComponent, c.blueComponent)
                let sat = mx > 0 ? (mx - mn) / mx : 0
                let weight = Double(sat * sat * mx) + 0.0001
                r += Double(c.redComponent) * weight; g += Double(c.greenComponent) * weight; b += Double(c.blueComponent) * weight; w += weight
            } }
            if w > 0.05 {
                // push towards a bright, saturated version
                var (rr, gg, bb) = (r / w, g / w, b / w)
                let mx = max(rr, gg, bb, 0.001)
                rr /= mx; gg /= mx; bb /= mx
                color = Color(.sRGB, red: 0.15 + 0.85 * rr, green: 0.15 + 0.85 * gg, blue: 0.15 + 0.85 * bb)
            }
        }
        colors[bundleID] = color
        return color
    }

    /// 64 px PNG for the remote protocol.
    public func pngBase64(_ bundleID: String, size: Int = 64) -> String? {
        let img = icon(bundleID)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])?.base64EncodedString()
    }
}

/// App icon with a glow ring that follows the app's live level.
public struct AppIconView: View {
    @Environment(\.palette) var p
    var bundleID: String
    var pids: [Int32]
    var size: CGFloat
    var level: Float
    var muted: Bool
    public init(bundleID: String, pids: [Int32] = [], size: CGFloat = 40, level: Float = 0, muted: Bool = false) {
        self.bundleID = bundleID; self.pids = pids; self.size = size; self.level = level; self.muted = muted
    }
    public var body: some View {
        let glow = IconCache.shared.glow(bundleID, pids: pids)
        let lv = Double(min(1, max(0, muted ? 0 : level)))
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.36, style: .continuous)
                .strokeBorder(glow, lineWidth: 2)
                .frame(width: size + 10, height: size + 10)
                .opacity(lv > 0.02 ? 0.35 + 0.65 * lv : 0)
                .shadow(color: glow.opacity(lv), radius: 4 + 14 * lv)
            Image(nsImage: IconCache.shared.icon(bundleID, pids: pids))
                .resizable().interpolation(.high)
                .frame(width: size * 1.14, height: size * 1.14)
                .saturation(muted ? 0 : 1)
                .opacity(muted ? 0.45 : 1)
                .shadow(color: .black.opacity(p.isDark ? 0.45 : 0.15), radius: 5, y: 3)
            if muted {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: size * 0.28, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(size * 0.08)
                    .background(Circle().fill(p.rose))
                    .offset(x: size * 0.36, y: size * 0.36)
            }
        }
        .frame(width: size + 12, height: size + 12)
        // no implicit animation on the level: it changes 20 times a second, and each change animated at the full
        // display rate (the levels are already smoothed by the controller's decay)
    }
}

// MARK: - Sliders

/// Maps 0…4 volume to slider position: 0–100 % uses the first 75 % of the track, boost the rest.
public enum VolumeScale {
    public static let split = 0.75
    public static func position(_ v: Double, boost: Bool) -> Double {
        guard boost else { return min(1, max(0, v)) }
        return v <= 1 ? v * split : split + (min(4, v) - 1) / 3 * (1 - split)
    }
    public static func value(_ pos: Double, boost: Bool) -> Double {
        let x = min(1, max(0, pos))
        guard boost else { return x }
        let v = x <= split ? x / split : 1 + (x - split) / (1 - split) * 3
        return abs(v - 1) < 0.03 ? 1 : v   // gentle snap to 100 %
    }
    public static func label(_ v: Double) -> String { "\(Safe.int((v * 100).rounded()))%" }
}

/// Gradient slider with a white thumb (design: 6 pt track, 18 pt thumb). Boost range turns amber.
public struct GradientSlider: View {
    @Environment(\.palette) var p
    @Binding var value: Double
    var boost: Bool
    var height: CGFloat
    var thumb: CGFloat
    var onEditingEnd: (() -> Void)?
    @State private var dragging = false
    public init(value: Binding<Double>, boost: Bool = false, height: CGFloat = 6, thumb: CGFloat = 18, onEditingEnd: (() -> Void)? = nil) {
        _value = value; self.boost = boost; self.height = height; self.thumb = thumb; self.onEditingEnd = onEditingEnd
    }
    public var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let pos = VolumeScale.position(value, boost: boost)
            let x = pos * (w - thumb) + thumb / 2
            let stops = value > 1 ? p.boostStops : p.accentStops
            ZStack(alignment: .leading) {
                Capsule(style: .circular).fill(p.track).frame(height: height)
                Capsule(style: .circular).fill(LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, x), height: height)
                if boost {
                    Rectangle().fill(p.ink3.opacity(0.6)).frame(width: 1.5, height: height + 6)
                        .offset(x: VolumeScale.split * (w - thumb) + thumb / 2 - 0.75)
                }
                Circle().fill(Color.white)
                    .frame(width: thumb, height: thumb)
                    .shadow(color: .black.opacity(p.isDark ? 0.5 : 0.25), radius: 4, y: 2)
                    .overlay(Circle().stroke(p.isDark ? Color.white.opacity(0.08) : Color(hex: 0x0F172A, alpha: 0.08), lineWidth: 4).padding(-4))
                    .scaleEffect(dragging ? 1.12 : 1)
                    .offset(x: x - thumb / 2)
            }
            .frame(height: g.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    dragging = true
                    value = VolumeScale.value((v.location.x - thumb / 2) / max(1, w - thumb), boost: boost)
                }
                .onEnded { _ in dragging = false; onEditingEnd?() })
        }
        .frame(height: max(thumb, 24))
        .animation(.easeOut(duration: 0.08), value: dragging)
    }
}

// MARK: - Small pieces

public struct Pill<Content: View>: View {
    @Environment(\.palette) var p
    var content: Content
    public init(@ViewBuilder _ c: () -> Content) { content = c() }
    public var body: some View {
        HStack(spacing: 6) { content }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(p.ink2)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule(style: .circular).fill(p.isDark ? Color.white.opacity(0.07) : Color.white.opacity(0.8)))
            .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(p.line, lineWidth: 1))
            .fixedSize()
    }
}

public struct StatusDot: View {
    var color: Color
    public init(_ c: Color) { color = c }
    public var body: some View { Circle().fill(color).frame(width: 7, height: 7).shadow(color: color, radius: 4) }
}

public struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.palette) var p
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(p.isDark ? p.onAccent : .white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.isDark ? p.accent : LinearGradient(colors: [p.teal, p.sky, p.violet], startPoint: .leading, endPoint: .trailing))
                .shadow(color: p.sky.opacity(p.isDark ? 0.6 : 0.35), radius: 14, y: 8))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

public struct GlassButtonStyle: ButtonStyle {
    @Environment(\.palette) var p
    var compact: Bool
    public init(compact: Bool = false) { self.compact = compact }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
            .foregroundStyle(p.ink)
            .padding(.horizontal, compact ? 11 : 16).padding(.vertical, compact ? 6 : 10)
            .background(RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous)
                .fill(p.isDark ? Color.white.opacity(configuration.isPressed ? 0.14 : 0.08) : Color.white.opacity(configuration.isPressed ? 0.7 : 0.95)))
            .overlay(RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous).strokeBorder(p.line2, lineWidth: 1))
            .shadow(color: p.isDark ? .clear : Color(hex: 0x0F172A, alpha: 0.06), radius: 4, y: 2)
    }
}

/// Gradient on/off switch (design: 40×24).
public struct GradientToggle: View {
    @Environment(\.palette) var p
    @Binding var isOn: Bool
    public init(isOn: Binding<Bool>) { _isOn = isOn }
    public var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule(style: .circular).fill(isOn ? AnyShapeStyle(p.accent) : AnyShapeStyle(p.track)).frame(width: 40, height: 24)
                .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(isOn ? Color.clear : p.line2, lineWidth: 1))
            Circle().fill(.white).frame(width: 18, height: 18).padding(3).shadow(color: .black.opacity(0.3), radius: 3, y: 1)
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isOn)
        .onTapGesture { isOn.toggle() }
        .accessibilityAddTraits(.isButton)
    }
}

/// Vertical LED-style level meter.
public struct MeterBar: View {
    @Environment(\.palette) var p
    var level: Float
    var width: CGFloat
    public init(level: Float, width: CGFloat = 8) { self.level = level; self.width = width }
    public var body: some View {
        // a clip path, not a mask: a mask needs an offscreen pass on every level change
        ZStack {
            RoundedRectangle(cornerRadius: width * 0.6).fill(p.isDark ? Color.white.opacity(0.07) : Color(hex: 0x0F172A, alpha: 0.06))
            p.meterGradient.clipShape(BottomFill(fraction: CGFloat(min(1, meterPos(level))), radius: width * 0.6))
        }
        .frame(width: width)
    }
    /// dB-ish meter position: -60 dB … 0 dB
    func meterPos(_ l: Float) -> Float {
        guard l > 0.0005 else { return 0 }
        return max(0, min(1, powf(l, 0.7) * 0.92))
    }
}

/// The lower `fraction` of a rect, with rounded corners.
struct BottomFill: Shape {
    var fraction: CGFloat
    var radius: CGFloat
    func path(in r: CGRect) -> Path {
        let h = r.height * max(0, min(1, fraction))
        guard h > 0 else { return Path() }
        return Path(roundedRect: CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h), cornerRadius: min(radius, h / 2))
    }
}

/// Six little bars for the outputs rail.
public struct MiniMeter: View {
    @Environment(\.palette) var p
    var level: Float
    var color: Color
    var seed: Int
    public init(level: Float, color: Color, seed: Int = 0) { self.level = level; self.color = color; self.seed = seed }
    public var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: level <= 0.001)) { t in
            let time = t.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2) {
                ForEach(0..<6) { i in
                    let wob = abs(sin(time * 3.1 + Double(i) * 0.9 + Double(seed)))
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(color.opacity(0.85))
                        .frame(width: 4, height: max(3, 22 * CGFloat(Double(min(1, level * 1.3)) * (0.3 + 0.7 * wob))))
                }
            }
            .frame(width: 36, height: 22, alignment: .bottom)
        }
    }
}

/// Small EQ curve (strip header). Click opens the 10-band sheet.
public struct EQCurveView: View {
    @Environment(\.palette) var p
    var gains: [Double]
    var color: Color
    var filled: Bool
    /// dB at the top edge (v1: ±12; device EQ uses ±6 so gentle curves read)
    var range: Double
    public init(gains: [Double], color: Color, filled: Bool = false, range: Double = 12) { self.gains = gains; self.color = color; self.filled = filled; self.range = range }
    public var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 7), with: .color(p.isDark ? Color.white.opacity(0.04) : Color.white.opacity(0.7)))
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 7), with: .color(p.line), lineWidth: 1)
            var mid = Path(); mid.move(to: CGPoint(x: 4, y: size.height / 2)); mid.addLine(to: CGPoint(x: size.width - 4, y: size.height / 2))
            ctx.stroke(mid, with: .color(p.line), lineWidth: 1)
            var path = Path()
            let n = 48
            for i in 0...n {
                let fx = Double(i) / Double(n)
                let f = 20 * pow(1000, fx)      // 20 Hz … 20 kHz
                let db = EQMath.response(gains: gains, at: f)
                let x = 4 + fx * (size.width - 8)
                let y = size.height / 2 - CGFloat(max(-range, min(range, db))) * (size.height / 2 - 4) / CGFloat(range)
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            if filled && range < 12 {
                var area = path
                area.addLine(to: CGPoint(x: size.width - 4, y: size.height / 2)); area.addLine(to: CGPoint(x: 4, y: size.height / 2)); area.closeSubpath()
                ctx.fill(area, with: .color(color.opacity(p.isDark ? 0.18 : 0.14)))
            }
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        }
    }
}

/// Output chip: glyph + device name.
public struct DeviceChip: View {
    @Environment(\.palette) var p
    var kind: DeviceKind
    var text: String
    var color: Color
    public init(kind: DeviceKind, text: String, color: Color) { self.kind = kind; self.text = text; self.color = color }
    public var body: some View {
        HStack(spacing: 5) {
            Glyph(Glyph.device(kind), size: 12).foregroundStyle(color)
            Text(text).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold)).foregroundStyle(p.ink3)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(p.ink2)
        .padding(.horizontal, 8).padding(.vertical, 3.5)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.line, lineWidth: 1))
    }
}

public extension Palette {
    /// Colour that identifies an output kind (chips, map lines).
    func color(for k: DeviceKind) -> Color {
        switch k {
        case .screen: return teal
        case .tv: return violet
        case .usb, .bluetooth: return sky
        case .builtin: return isDark ? Color(hex: 0xCBD5E1) : Color(hex: 0x475569)
        case .virtual, .aggregate, .other: return ink3
        case .airplay: return sky
        }
    }
}


// MARK: live meters
// Each of these reads the 20 Hz levels in its own small body, so a level change redraws only the meter,
// never the strip, row or map around it (the Mixer used 14–27 % CPU when whole strips redrew).

public enum LevelSource: Equatable {
    case app(String, channel: Int), master(channel: Int), device(String, factor: Float), mic(factor: Float)
}

public struct LiveMeterBar: View {
    @Environment(\.metersLive) var live
    var c: SoundmapController
    var source: LevelSource
    var muted: Bool
    var width: CGFloat
    public init(_ c: SoundmapController, _ source: LevelSource, muted: Bool = false, width: CGFloat = 8) {
        self.c = c; self.source = source; self.muted = muted; self.width = width
    }
    // 48 steps (~6 pt on a tall strip): a level change smaller than a step doesn't redraw the bar
    public var body: some View { MeterBar(level: muted || !live ? 0 : quantized(c.levels.value(source), 48), width: width) }
}

public struct LiveMiniMeter: View {
    @Environment(\.metersLive) var live
    var c: SoundmapController
    var uid: String
    var color: Color
    var seed: Int
    public init(_ c: SoundmapController, uid: String, color: Color, seed: Int = 0) { self.c = c; self.uid = uid; self.color = color; self.seed = seed }
    public var body: some View { MiniMeter(level: live ? quantized(c.levels.devices[uid] ?? 0, 12) : 0, color: color, seed: seed) }
}

public struct LiveAppIcon: View {
    @Environment(\.metersLive) var live
    var c: SoundmapController
    var bundleID: String
    var pids: [Int32]
    var size: CGFloat
    var muted: Bool
    public init(_ c: SoundmapController, bundleID: String, pids: [Int32], size: CGFloat, muted: Bool) {
        self.c = c; self.bundleID = bundleID; self.pids = pids; self.size = size; self.muted = muted
    }
    // the glow is a blurred shadow, the costliest thing on screen: 10 steps are enough to see the beat
    public var body: some View { AppIconView(bundleID: bundleID, pids: pids, size: size, level: live ? quantized(c.levels.level(bundleID), 10) : 0, muted: muted) }
}

/// Rounds a 0…1 level to `steps` steps (a tiny non-zero level stays visible as the first step).
func quantized(_ x: Float, _ steps: Float) -> Float {
    guard x > 0.001 else { return 0 }
    return max(1 / steps, (min(1, x) * steps).rounded() / steps)
}

extension LevelStore {
    func value(_ s: LevelSource) -> Float {
        switch s {
        case let .app(b, ch): return apps[b].map { $0[min(ch, $0.count - 1)] } ?? 0
        case let .master(ch): return master[min(ch, master.count - 1)]
        case let .device(u, f): return (devices[u] ?? 0) * f
        case let .mic(f): return mic * f
        }
    }
}
