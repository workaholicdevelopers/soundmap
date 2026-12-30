import SoundmapCore
import SwiftUI

/// Our own device / scene / nav glyphs, drawn on a 24×24 grid (same drawings as the design file).
public struct Glyph: View {
    public enum Kind: String {
        case monitor, tv, speaker, usb, virtual, mac, headset, bluetooth, airplay
        case work, meeting, movie, night, custom
        case mixer, map, scenes, outputs, mic, doctor, settings, check, warn, plus, power, link, space
    }
    var kind: Kind
    var size: CGFloat
    var lineWidth: CGFloat
    public init(_ kind: Kind, size: CGFloat = 20, lineWidth: CGFloat = 1.8) { self.kind = kind; self.size = size; self.lineWidth = lineWidth }

    public static func device(_ k: DeviceKind) -> Kind {
        switch k {
        case .screen: return .monitor
        case .tv: return .tv
        case .usb: return .usb
        case .bluetooth: return .bluetooth
        case .builtin: return .mac
        case .virtual, .aggregate, .other: return .virtual
        case .airplay: return .airplay
        }
    }
    public static func scene(_ symbol: String) -> Kind {
        switch symbol { case "work": return .work; case "meeting": return .meeting; case "movie": return .movie; case "night": return .night; default: return .custom }
    }

    public var body: some View {
        Canvas { ctx, sz in
            let s = sz.width / 24
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ rad: CGFloat) -> Path {
                Path(roundedRect: CGRect(x: x * s, y: y * s, width: w * s, height: h * s), cornerRadius: rad * s)
            }
            func p(_ build: (inout Path) -> Void) -> Path { var path = Path(); build(&path); return path }
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            let st = StrokeStyle(lineWidth: lineWidth * s, lineCap: .round, lineJoin: .round)
            let ink = GraphicsContext.Shading.foreground
            switch kind {
            case .monitor:
                ctx.stroke(r(3, 4, 18, 12, 2), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(9, 20)); $0.addLine(to: pt(15, 20)); $0.move(to: pt(12, 16)); $0.addLine(to: pt(12, 20)) }, with: ink, style: st)
            case .tv:
                ctx.stroke(r(2, 5, 20, 13, 2), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(8, 21)); $0.addLine(to: pt(16, 21)) }, with: ink, style: st)
            case .speaker:
                ctx.stroke(r(6, 2.5, 12, 19, 3), with: ink, style: st)
                ctx.stroke(Path(ellipseIn: CGRect(x: 8.8 * s, y: 11.3 * s, width: 6.4 * s, height: 6.4 * s)), with: ink, style: st)
                ctx.fill(Path(ellipseIn: CGRect(x: 10.8 * s, y: 5.8 * s, width: 2.4 * s, height: 2.4 * s)), with: ink)
            case .usb:
                ctx.stroke(p {
                    $0.move(to: pt(12, 3)); $0.addLine(to: pt(12, 17)); $0.move(to: pt(12, 3)); $0.addLine(to: pt(9.5, 6))
                    $0.move(to: pt(12, 3)); $0.addLine(to: pt(14.5, 6)); $0.move(to: pt(8, 10)); $0.addLine(to: pt(8, 13)); $0.addLine(to: pt(12, 15))
                    $0.move(to: pt(16, 9)); $0.addLine(to: pt(16, 11)); $0.addLine(to: pt(12, 13))
                }, with: ink, style: st)
                ctx.fill(Path(ellipseIn: CGRect(x: 10 * s, y: 17 * s, width: 4 * s, height: 4 * s)), with: ink)
            case .virtual:
                ctx.stroke(Path(ellipseIn: CGRect(x: 4 * s, y: 4 * s, width: 16 * s, height: 16 * s)), with: ink,
                           style: StrokeStyle(lineWidth: lineWidth * s, dash: [3 * s, 3 * s]))
                ctx.fill(Path(ellipseIn: CGRect(x: 9.5 * s, y: 9.5 * s, width: 5 * s, height: 5 * s)), with: ink)
            case .mac:
                ctx.stroke(r(4, 8, 16, 9, 2.5), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(8, 13)); $0.addLine(to: pt(10, 13)) }, with: ink, style: st)
            case .space:
                // a head seen from above, with sound around it
                ctx.stroke(Path(ellipseIn: CGRect(x: 8.5 * s, y: 8.5 * s, width: 7 * s, height: 7 * s)), with: ink, style: st)
                ctx.fill(p { $0.move(to: pt(10.6, 8.9)); $0.addLine(to: pt(12, 6.6)); $0.addLine(to: pt(13.4, 8.9)); $0.closeSubpath() }, with: ink)
                ctx.stroke(p { $0.addArc(center: pt(12, 12), radius: 7.5 * s, startAngle: .degrees(200), endAngle: .degrees(250), clockwise: false)
                               $0.move(to: pt(12 + 7.5 * cos(290 * .pi / 180), 12 + 7.5 * sin(290 * .pi / 180)))
                               $0.addArc(center: pt(12, 12), radius: 7.5 * s, startAngle: .degrees(290), endAngle: .degrees(340), clockwise: false)
                               $0.move(to: pt(12 + 7.5 * cos(20 * .pi / 180), 12 + 7.5 * sin(20 * .pi / 180)))
                               $0.addArc(center: pt(12, 12), radius: 7.5 * s, startAngle: .degrees(20), endAngle: .degrees(70), clockwise: false)
                               $0.move(to: pt(12 + 7.5 * cos(110 * .pi / 180), 12 + 7.5 * sin(110 * .pi / 180)))
                               $0.addArc(center: pt(12, 12), radius: 7.5 * s, startAngle: .degrees(110), endAngle: .degrees(160), clockwise: false) }, with: ink, style: st)
            case .headset, .meeting:
                ctx.stroke(p { $0.move(to: pt(4, 13)); $0.addLine(to: pt(4, 12)); $0.addArc(center: pt(12, 12), radius: 8 * s, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false); $0.addLine(to: pt(20, 13)) }, with: ink, style: st)
                ctx.fill(r(3, 13, 4, 6, 1.5), with: ink)
                ctx.fill(r(17, 13, 4, 6, 1.5), with: ink)
            case .bluetooth:
                ctx.stroke(p { $0.move(to: pt(7, 7.5)); $0.addLine(to: pt(17, 16.5)); $0.addLine(to: pt(12, 21)); $0.addLine(to: pt(12, 3)); $0.addLine(to: pt(17, 7.5)); $0.addLine(to: pt(7, 16.5)) }, with: ink, style: st)
            case .airplay:
                ctx.stroke(p { $0.move(to: pt(6, 17)); $0.addLine(to: pt(4, 17)); $0.addQuadCurve(to: pt(3, 15), control: pt(3, 17)); $0.addLine(to: pt(3, 6)); $0.addQuadCurve(to: pt(5, 4), control: pt(3, 4)); $0.addLine(to: pt(19, 4)); $0.addQuadCurve(to: pt(21, 6), control: pt(21, 4)); $0.addLine(to: pt(21, 15)); $0.addQuadCurve(to: pt(19, 17), control: pt(21, 17)); $0.addLine(to: pt(18, 17)) }, with: ink, style: st)
                ctx.fill(p { $0.move(to: pt(12, 14)); $0.addLine(to: pt(17, 21)); $0.addLine(to: pt(7, 21)); $0.closeSubpath() }, with: ink)
            case .work:
                ctx.stroke(r(3, 7, 18, 12, 2.5), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(9, 7)); $0.addLine(to: pt(9, 5.5)); $0.addQuadCurve(to: pt(10.5, 4), control: pt(9, 4)); $0.addLine(to: pt(13.5, 4)); $0.addQuadCurve(to: pt(15, 5.5), control: pt(15, 4)); $0.addLine(to: pt(15, 7)) }, with: ink, style: st)
            case .movie:
                ctx.stroke(r(3, 5, 18, 14, 2.5), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(3, 9)); $0.addLine(to: pt(21, 9)); for x in [7.0, 12.0, 17.0] { $0.move(to: pt(x, 5)); $0.addLine(to: pt(x + 2, 9)) } }, with: ink, style: StrokeStyle(lineWidth: 1.6 * s, lineCap: .round))
            case .night:
                ctx.stroke(p {
                    $0.addArc(center: pt(12, 12), radius: 8.5 * s, startAngle: .degrees(4.86), endAngle: .degrees(265.14), clockwise: false)
                    $0.addArc(center: pt(16, 8), radius: 6.5 * s, startAngle: .degrees(223.4), endAngle: .degrees(46.6), clockwise: true)
                    $0.closeSubpath()
                }, with: ink, style: st)
            case .custom:
                ctx.stroke(p { $0.move(to: pt(12, 3)); $0.addLine(to: pt(13.8, 10.2)); $0.addLine(to: pt(21, 12)); $0.addLine(to: pt(13.8, 13.8)); $0.addLine(to: pt(12, 21)); $0.addLine(to: pt(10.2, 13.8)); $0.addLine(to: pt(3, 12)); $0.addLine(to: pt(10.2, 10.2)); $0.closeSubpath() }, with: ink, style: st)
            case .mixer:
                ctx.stroke(p { for x in [6.0, 12.0, 18.0] { $0.move(to: pt(x, 4)); $0.addLine(to: pt(x, 20)) } }, with: ink, style: StrokeStyle(lineWidth: 2 * s, lineCap: .round))
                ctx.fill(r(3.5, 13, 5, 3, 1), with: ink); ctx.fill(r(9.5, 7, 5, 3, 1), with: ink); ctx.fill(r(15.5, 15, 5, 3, 1), with: ink)
            case .map:
                ctx.stroke(r(2.5, 6, 9, 7, 1.5), with: ink, style: st)
                ctx.stroke(r(13, 4, 8.5, 6, 1.5), with: ink, style: st)
                ctx.stroke(r(13, 12, 8.5, 6, 1.5), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(5, 17)); $0.addLine(to: pt(9, 17)); $0.move(to: pt(7, 13)); $0.addLine(to: pt(7, 17)) }, with: ink, style: st)
            case .scenes:
                ctx.stroke(r(3, 7, 18, 12, 2.5), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(6, 4)); $0.addLine(to: pt(18, 4)) }, with: ink, style: st)
            case .outputs:
                ctx.stroke(r(6, 2.5, 12, 19, 3), with: ink, style: st)
                ctx.stroke(Path(ellipseIn: CGRect(x: 8.8 * s, y: 11.3 * s, width: 6.4 * s, height: 6.4 * s)), with: ink, style: st)
                ctx.fill(Path(ellipseIn: CGRect(x: 10.8 * s, y: 5.8 * s, width: 2.4 * s, height: 2.4 * s)), with: ink)
            case .mic:
                ctx.stroke(r(8, 3, 8, 13, 4), with: ink, style: st)
                ctx.stroke(p { $0.move(to: pt(5, 11)); $0.addQuadCurve(to: pt(19, 11), control: pt(12, 24)); $0.move(to: pt(12, 18)); $0.addLine(to: pt(12, 21)) }, with: ink, style: st)
            case .doctor:
                ctx.stroke(p { $0.move(to: pt(12, 21)); $0.addCurve(to: pt(5, 11), control1: pt(12, 21), control2: pt(5, 16.6)); $0.addArc(center: pt(9, 11), radius: 4 * s, startAngle: .degrees(180), endAngle: .degrees(-40), clockwise: false)
                    $0.addArc(center: pt(15, 11), radius: 4 * s, startAngle: .degrees(220), endAngle: .degrees(0), clockwise: false); $0.addCurve(to: pt(12, 21), control1: pt(19, 16.6), control2: pt(12, 21)) }, with: ink, style: st)
            case .settings:
                ctx.stroke(Path(ellipseIn: CGRect(x: 9 * s, y: 9 * s, width: 6 * s, height: 6 * s)), with: ink, style: st)
                ctx.stroke(p { for a in stride(from: 0.0, to: 360, by: 45) { let rad = a * .pi / 180; $0.move(to: pt(12 + 5.5 * cos(rad), 12 + 5.5 * sin(rad))); $0.addLine(to: pt(12 + 8.5 * cos(rad), 12 + 8.5 * sin(rad))) } }, with: ink, style: st)
            case .check:
                ctx.stroke(p { $0.move(to: pt(5, 12.5)); $0.addLine(to: pt(9.5, 17)); $0.addLine(to: pt(19, 7.5)) }, with: ink, style: StrokeStyle(lineWidth: 3 * s, lineCap: .round, lineJoin: .round))
            case .warn:
                ctx.stroke(p { $0.move(to: pt(12, 3)); $0.addLine(to: pt(22, 21)); $0.addLine(to: pt(2, 21)); $0.closeSubpath(); $0.move(to: pt(12, 10)); $0.addLine(to: pt(12, 15)) }, with: ink, style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: 10.7 * s, y: 17 * s, width: 2.6 * s, height: 2.6 * s)), with: ink)
            case .plus:
                ctx.stroke(p { $0.move(to: pt(12, 5)); $0.addLine(to: pt(12, 19)); $0.move(to: pt(5, 12)); $0.addLine(to: pt(19, 12)) }, with: ink, style: StrokeStyle(lineWidth: 2.2 * s, lineCap: .round))
            case .power:
                ctx.stroke(p { $0.addArc(center: pt(12, 13), radius: 7.5 * s, startAngle: .degrees(-60), endAngle: .degrees(240), clockwise: false); $0.move(to: pt(12, 3)); $0.addLine(to: pt(12, 12)) }, with: ink, style: st)
            case .link:
                ctx.stroke(p { $0.move(to: pt(10, 14)); $0.addLine(to: pt(14, 10)) }, with: ink, style: st)
                ctx.stroke(r(3, 11, 9, 6, 3).applying(CGAffineTransform(rotationAngle: -.pi / 4).concatenating(.init(translationX: -6 * s, y: 7 * s))), with: ink, style: st)
                ctx.stroke(r(12, 7, 9, 6, 3).applying(CGAffineTransform(rotationAngle: -.pi / 4).concatenating(.init(translationX: -1 * s, y: 12 * s))), with: ink, style: st)
            }
        }
        .frame(width: size, height: size)
    }
}

/// The Soundmap logo: a map pin with three sound bars, stroked with the accent gradient.
public struct LogoMark: View {
    @Environment(\.palette) var p
    var size: CGFloat
    var monochrome: Color?
    public init(size: CGFloat = 20, monochrome: Color? = nil) { self.size = size; self.monochrome = monochrome }
    public var body: some View {
        Canvas { ctx, sz in
            let s = sz.width / 32
            var pin = Path()
            pin.move(to: CGPoint(x: 16 * s, y: 29 * s))
            pin.addCurve(to: CGPoint(x: 7 * s, y: 14 * s), control1: CGPoint(x: 16 * s, y: 29 * s), control2: CGPoint(x: 7 * s, y: 20.7 * s))
            pin.addArc(center: CGPoint(x: 16 * s, y: 14 * s), radius: 9 * s, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
            pin.addCurve(to: CGPoint(x: 16 * s, y: 29 * s), control1: CGPoint(x: 25 * s, y: 20.7 * s), control2: CGPoint(x: 16 * s, y: 29 * s))
            pin.closeSubpath()
            var bars = Path()
            bars.move(to: CGPoint(x: 12.6 * s, y: 14.2 * s)); bars.addLine(to: CGPoint(x: 12.6 * s, y: 12.6 * s))
            bars.move(to: CGPoint(x: 16 * s, y: 16.6 * s)); bars.addLine(to: CGPoint(x: 16 * s, y: 10.2 * s))
            bars.move(to: CGPoint(x: 19.4 * s, y: 14.6 * s)); bars.addLine(to: CGPoint(x: 19.4 * s, y: 12.2 * s))
            let shading: GraphicsContext.Shading = monochrome.map { .color($0) } ?? .linearGradient(
                Gradient(stops: [.init(color: p.isDark ? Color(hex: 0x5EEAD4) : p.teal, location: 0), .init(color: p.isDark ? Color(hex: 0x60A5FA) : p.sky, location: 0.55), .init(color: p.isDark ? Color(hex: 0xA78BFA) : p.violet, location: 1)]),
                startPoint: .zero, endPoint: CGPoint(x: sz.width, y: sz.height))
            ctx.stroke(pin, with: shading, style: StrokeStyle(lineWidth: 2.4 * s, lineJoin: .round))
            ctx.stroke(bars, with: shading, style: StrokeStyle(lineWidth: 2.4 * s, lineCap: .round))
        }
        .frame(width: size, height: size)
    }
}

/// The logo in its dark tile (app icon / header).
public struct LogoTile: View {
    @Environment(\.palette) var p
    var size: CGFloat
    public init(size: CGFloat = 28) { self.size = size }
    public var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(LinearGradient(colors: p.isDark ? [Color(hex: 0x141B2B), Color(hex: 0x0B0F18)] : [.white, Color(hex: 0xEEF2F8)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).strokeBorder(p.line2, lineWidth: 1))
            .overlay(LogoMark(size: size * 0.64))
            .frame(width: size, height: size)
            .shadow(color: p.sky.opacity(p.isDark ? 0.35 : 0.22), radius: size * 0.3, y: size * 0.12)
    }
}

/// The app icon artwork (rendered into Mac/Resources/Assets.xcassets by `ScreenshotTests.testAppIcon`):
/// the map pin + sound bars on a deep night-blue tile with the aurora glow, on Apple's 1024 grid (824 body).
public struct AppIconArt: View {
    var canvas: CGFloat
    public init(canvas: CGFloat = 1024) { self.canvas = canvas }
    public var body: some View {
        let body = canvas * 824 / 1024
        let r = body * 0.2237
        ZStack {
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: 0x18213A), Color(hex: 0x0A0E18)], startPoint: .top, endPoint: .bottom))
            // aurora: teal, sky and violet glows
            ZStack {
                glow(0x2DD4BF, 0.55, x: 0.22, y: 0.80)
                glow(0x60A5FA, 0.42, x: 0.55, y: 0.12)
                glow(0xA78BFA, 0.55, x: 0.86, y: 0.72)
            }
            .frame(width: body, height: body)
            .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
            // soft inner rings like the empty-panel art
            ForEach(0..<3) { i in
                Circle().strokeBorder(Color.white.opacity(0.10 - Double(i) * 0.025), lineWidth: body * 0.008)
                    .frame(width: body * (0.62 + Double(i) * 0.17))
            }
            .frame(width: body, height: body)
            .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
            // glass edge + top light
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.35), Color.white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: max(1, body * 0.006))
            LogoMark(size: body * 0.62)
                .environment(\.palette, Palette.dark)
                .shadow(color: Color(hex: 0x60A5FA).opacity(0.6), radius: body * 0.04)
        }
        .frame(width: body, height: body)
        .shadow(color: .black.opacity(0.35), radius: canvas * 0.02, y: canvas * 0.012)
        .frame(width: canvas, height: canvas)
    }

    /// A soft coloured light (a radial gradient, so it renders the same everywhere, blur-free).
    private func glow(_ hex: UInt32, _ alpha: Double, x: Double, y: Double) -> some View {
        Rectangle().fill(RadialGradient(colors: [Color(hex: hex).opacity(alpha), Color(hex: hex).opacity(alpha * 0.35), Color(hex: hex).opacity(0)],
                                        center: UnitPoint(x: x, y: y), startRadius: 0, endRadius: canvas * 824 / 1024 * 0.62))
    }
}
