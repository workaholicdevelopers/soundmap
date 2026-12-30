import AppKit
import SwiftUI

public enum SoundmapUIInfo { public static let version = "2.1.0" }

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255, opacity: alpha)
    }
}

/// The two approved palettes (SPEC section 3).
public struct Palette: Equatable {
    public var isDark: Bool
    public var bg: Color, bg2: Color
    public var ink: Color, ink2: Color, ink3: Color
    public var glass: Color, glass2: Color, glassStrong: Color
    public var line: Color, line2: Color
    public var teal: Color, sky: Color, violet: Color, amber: Color, rose: Color, green: Color
    public var shadow: Color
    public var track: Color
    public var onAccent: Color
    public var faderCapTop: Color, faderCapBottom: Color
    public var screenFill: [Color]
    public var screenBezel: Color

    public static let dark = Palette(
        isDark: true,
        bg: Color(hex: 0x07090E), bg2: Color(hex: 0x0B0F17),
        ink: Color(hex: 0xEEF2F8), ink2: Color(hex: 0xA7B0C0), ink3: Color(hex: 0x6B7486),
        glass: Color(.sRGB, red: 22 / 255, green: 27 / 255, blue: 38 / 255, opacity: 0.72), glass2: Color.white.opacity(0.045),
        glassStrong: Color(.sRGB, red: 26 / 255, green: 32 / 255, blue: 46 / 255, opacity: 0.92),
        line: Color.white.opacity(0.09), line2: Color.white.opacity(0.16),
        teal: Color(hex: 0x5EEAD4), sky: Color(hex: 0x60A5FA), violet: Color(hex: 0xA78BFA),
        amber: Color(hex: 0xFBBF24), rose: Color(hex: 0xFB7185), green: Color(hex: 0x4ADE80),
        shadow: Color.black.opacity(0.7), track: Color.white.opacity(0.10), onAccent: Color(hex: 0x06121A),
        faderCapTop: Color(hex: 0xF4F6FA), faderCapBottom: Color(hex: 0xB9C0CC),
        screenFill: [Color(hex: 0x1A2233), Color(hex: 0x0D121C)], screenBezel: Color(hex: 0x2A3246))

    public static let light = Palette(
        isDark: false,
        bg: Color(hex: 0xF4F6FB), bg2: Color(hex: 0xEBEEF6),
        ink: Color(hex: 0x0F172A), ink2: Color(hex: 0x475569), ink3: Color(hex: 0x64748B),
        glass: Color.white.opacity(0.72), glass2: Color(hex: 0x0F172A, alpha: 0.035),
        glassStrong: Color.white.opacity(0.92),
        line: Color(hex: 0x0F172A, alpha: 0.08), line2: Color(hex: 0x0F172A, alpha: 0.13),
        teal: Color(hex: 0x0D9488), sky: Color(hex: 0x2563EB), violet: Color(hex: 0x7C3AED),
        amber: Color(hex: 0xD97706), rose: Color(hex: 0xE11D48), green: Color(hex: 0x16A34A),
        shadow: Color(hex: 0x0F172A, alpha: 0.16), track: Color(hex: 0x0F172A, alpha: 0.09), onAccent: .white,
        faderCapTop: .white, faderCapBottom: Color(hex: 0xD5DBE5),
        screenFill: [Color(hex: 0xFFFFFF), Color(hex: 0xE8ECF4)], screenBezel: Color(hex: 0xCBD3E1))

    public var accent: LinearGradient { LinearGradient(colors: [teal, sky, violet], startPoint: .leading, endPoint: .trailing) }
    public var accentStops: [Gradient.Stop] { [.init(color: teal, location: 0), .init(color: sky, location: 0.55), .init(color: violet, location: 1)] }
    public var boostStops: [Gradient.Stop] { [.init(color: teal, location: 0), .init(color: sky, location: 0.45), .init(color: violet, location: 0.7), .init(color: amber, location: 1)] }
    public var meterGradient: LinearGradient {
        LinearGradient(stops: [.init(color: green, location: 0), .init(color: Color(hex: isDark ? 0xA3E635 : 0x65A30D), location: 0.6),
                               .init(color: amber, location: 0.82), .init(color: rose, location: 1)], startPoint: .bottom, endPoint: .top)
    }
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.dark }
public extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

/// Picks the palette from the color scheme (System/Dark/Light is applied as the scheme by the host).
public struct Themed: ViewModifier {
    @Environment(\.colorScheme) var scheme
    public func body(content: Content) -> some View {
        content.environment(\.palette, scheme == .dark ? .dark : .light)
    }
}
public extension View { func themed() -> some View { modifier(Themed()) } }

// MARK: - Backgrounds

/// The teal / violet aurora behind every window.
public struct AuroraBackground: View {
    @Environment(\.palette) var p
    var intensity: Double = 1
    public init(intensity: Double = 1) { self.intensity = intensity }
    public var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            ZStack {
                LinearGradient(colors: [p.bg2, p.bg], startPoint: .top, endPoint: .bottom)
                if p.isDark {
                    RadialGradient(colors: [Color(hex: 0x1D3A52).opacity(0.95 * intensity), .clear], center: UnitPoint(x: 0.12, y: 0.05), startRadius: 0, endRadius: max(w, h) * 0.65)
                    RadialGradient(colors: [Color(hex: 0x3B2A5E).opacity(0.9 * intensity), .clear], center: UnitPoint(x: 0.9, y: 0.15), startRadius: 0, endRadius: max(w, h) * 0.7)
                    RadialGradient(colors: [Color(hex: 0x0F3D3A).opacity(0.9 * intensity), .clear], center: UnitPoint(x: 0.6, y: 1.05), startRadius: 0, endRadius: max(w, h) * 0.6)
                } else {
                    RadialGradient(colors: [Color(hex: 0x5EEAD4).opacity(0.30 * intensity), .clear], center: UnitPoint(x: 0.1, y: 0.0), startRadius: 0, endRadius: max(w, h) * 0.6)
                    RadialGradient(colors: [Color(hex: 0xA78BFA).opacity(0.26 * intensity), .clear], center: UnitPoint(x: 0.92, y: 0.12), startRadius: 0, endRadius: max(w, h) * 0.65)
                    RadialGradient(colors: [Color(hex: 0x60A5FA).opacity(0.16 * intensity), .clear], center: UnitPoint(x: 0.55, y: 1.05), startRadius: 0, endRadius: max(w, h) * 0.6)
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// Glass card: translucent fill, hairline border, inner highlight, soft drop shadow.
public struct Glass: ViewModifier {
    @Environment(\.palette) var p
    var radius: CGFloat
    var strong: Bool
    var shadow: Bool
    public func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(strong ? p.glassStrong : p.glass)
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [p.isDark ? Color.white.opacity(0.20) : Color.white, p.line2],
                                                         startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    )
                    .shadow(color: shadow ? p.shadow.opacity(p.isDark ? 0.8 : 0.9) : .clear, radius: p.isDark ? 40 : 30, x: 0, y: p.isDark ? 24 : 14)
            )
    }
}

/// Small inset card (rows, tiles).
public struct Card: ViewModifier {
    @Environment(\.palette) var p
    var radius: CGFloat
    var highlighted: Bool
    var tint: Color?
    public func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(highlighted
                      ? AnyShapeStyle(LinearGradient(colors: [(tint ?? p.teal).opacity(p.isDark ? 0.14 : 0.12), p.sky.opacity(p.isDark ? 0.06 : 0.05)], startPoint: .topLeading, endPoint: .bottomTrailing))
                      : AnyShapeStyle(p.isDark ? p.glass2 : Color.white.opacity(0.62)))
                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(highlighted ? (tint ?? p.teal).opacity(p.isDark ? 0.45 : 0.40) : p.line, lineWidth: 1))
                .shadow(color: p.isDark ? .clear : Color(hex: 0x0F172A, alpha: 0.05), radius: 6, y: 2)
        )
    }
}

public extension View {
    func glass(_ radius: CGFloat = 22, strong: Bool = false, shadow: Bool = true) -> some View { modifier(Glass(radius: radius, strong: strong, shadow: shadow)) }
    func card(_ radius: CGFloat = 14, highlighted: Bool = false, tint: Color? = nil) -> some View { modifier(Card(radius: radius, highlighted: highlighted, tint: tint)) }
}

// MARK: - Type

public enum SMFont {
    static func display(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font { .system(size: size, weight: weight, design: .default) }
    static func eyebrow() -> Font { .system(size: 11.5, weight: .semibold) }
}

public struct Eyebrow: View {
    @Environment(\.palette) var p
    var text: String
    var trailing: String? = nil
    public init(_ text: String, trailing: String? = nil) { self.text = text; self.trailing = trailing }
    public var body: some View {
        HStack {
            Text(text.uppercased()).font(SMFont.eyebrow()).tracking(1.4).foregroundStyle(p.ink3)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 12, weight: .medium)).foregroundStyle(p.ink3) }
        }
    }
}

/// Renders `**bold**` segments of history sentences.
public func richText(_ s: String, ink: Color, ink2: Color, size: CGFloat = 12.5) -> Text {
    var out = Text("")
    var bold = false
    for part in s.components(separatedBy: "**") {
        out = out + Text(part).font(.system(size: size, weight: bold ? .semibold : .regular)).foregroundColor(bold ? ink : ink2)
        bold.toggle()
    }
    return out
}
