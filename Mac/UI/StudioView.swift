import SoundmapCore
import SwiftUI

public enum StudioPage: String, CaseIterable, Identifiable {
    case mixer, deskMap, scenes, outputs, space, headphones, microphone, doctor, settings
    public var id: String { rawValue }
    var title: String {
        switch self {
        case .mixer: return "Mixer"
        case .deskMap: return "Desk Map"
        case .scenes: return "Scenes"
        case .outputs: return "Outputs"
        case .space: return "Space"
        case .headphones: return "Headphones"
        case .microphone: return "Microphone"
        case .doctor: return "Sound Doctor"
        case .settings: return "Settings"
        }
    }
    var glyph: Glyph.Kind {
        switch self {
        case .mixer: return .mixer
        case .deskMap: return .monitor
        case .scenes: return .work
        case .outputs: return .speaker
        case .space: return .space
        case .headphones: return .headset
        case .microphone: return .mic
        case .doctor: return .doctor
        case .settings: return .settings
        }
    }
}

/// Screen 2 — the Studio window (sidebar + page).
public struct StudioView: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    @Binding var page: StudioPage
    var drawTrafficLights: Bool

    public init(controller: SoundmapController, page: Binding<StudioPage>, drawTrafficLights: Bool = false) {
        c = controller; _page = page; self.drawTrafficLights = drawTrafficLights
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 212)
                .background(p.isDark ? Color.black.opacity(0.18) : Color.white.opacity(0.35))
                .overlay(alignment: .trailing) { Rectangle().fill(p.line).frame(width: 1) }
            Group {
                switch page {
                case .mixer: MixerPage(c: c)
                case .deskMap: DeskMapPage(c: c)
                case .scenes: ScenesPage(c: c)
                case .outputs: OutputsPage(c: c)
                case .space: SpacePage(c: c)
                case .headphones: HeadphonesPage(c: c)
                case .microphone: MicrophonePage(c: c)
                case .doctor: DoctorPage(c: c)
                case .settings: SettingsPage(c: c)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                if drawTrafficLights {
                    ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(hex: UInt32($0))).frame(width: 12, height: 12) }
                }
            }
            .frame(height: 14).padding(.horizontal, 6).padding(.bottom, 22).padding(.top, 2)
            ForEach(StudioPage.allCases) { pg in
                NavRow(title: pg.title, glyph: pg.glyph, on: page == pg, badge: pg == .doctor ? (c.doctor.ok ? "OK" : "!") : nil,
                       badgeOK: c.doctor.ok) { page = pg }
            }
            Text("SCENES").font(.system(size: 11, weight: .semibold)).tracking(1.3).foregroundStyle(p.ink3)
                .padding(.horizontal, 12).padding(.top, 18).padding(.bottom, 8)
            ForEach(c.settings.scenes) { s in
                let on = c.settings.activeSceneID == s.id
                Button { c.activateScene(s.id) } label: {
                    HStack(spacing: 11) {
                        Circle().fill(on ? p.teal : (p.isDark ? Color(hex: 0x3A4256) : Color(hex: 0xCBD3E1)))
                            .frame(width: 8, height: 8).shadow(color: on ? p.teal : .clear, radius: 4).padding(.horizontal, 4)
                        Text(s.name).font(.system(size: 14)).foregroundStyle(on ? p.ink : p.ink2)
                        Spacer()
                        if s.autoEnabled && !s.triggers.isEmpty { Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(p.ink3) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer()
            HStack(spacing: 8) {
                LogoMark(size: 16)
                Text("Soundmap \(SoundmapUIInfo.version)").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.ink3)
            }.padding(.horizontal, 12).padding(.bottom, 4)
        }
        .padding(.horizontal, 12).padding(.vertical, 16)
    }
}

struct NavRow: View {
    @Environment(\.palette) var p
    var title: String
    var glyph: Glyph.Kind
    var on: Bool
    var badge: String?
    var badgeOK: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Glyph(glyph, size: 17, lineWidth: 2).opacity(0.85)
                Text(title).font(.system(size: 14)).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                if let badge {
                    Text(badge).font(.system(size: 11, weight: .semibold)).fixedSize()
                        .padding(.horizontal, 7).padding(.vertical, 1)
                        .background(Capsule(style: .circular).fill((badgeOK ? p.green : p.amber).opacity(0.15)))
                        .foregroundStyle(badgeOK ? p.green : p.amber)
                }
            }
            .foregroundStyle(on ? (p.isDark ? Color.white : p.ink) : p.ink2)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(on ? (p.isDark ? Color.white.opacity(0.09) : Color.white.opacity(0.9)) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on && !p.isDark ? p.line : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Page header: big title + optional trailing control.
struct PageHeader<Trailing: View>: View {
    @Environment(\.palette) var p
    var title: String
    var subtitle: String?
    var trailing: Trailing
    init(_ title: String, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) { self.title = title; self.subtitle = subtitle; self.trailing = trailing() }
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 24, weight: .bold)).tracking(-0.5).foregroundStyle(p.ink)
                if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(p.ink3) }
            }
            Spacer()
            trailing
        }
    }
}
extension PageHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil) { self.init(title, subtitle: subtitle) { EmptyView() } }
}

struct Segmented: View {
    @Environment(\.palette) var p
    var items: [String]
    @Binding var selection: Int
    var body: some View {
        HStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                Text(items[i]).font(.system(size: 13)).foregroundStyle(selection == i ? (p.isDark ? Color.white : p.ink) : p.ink2)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(selection == i ? (p.isDark ? Color.white.opacity(0.12) : Color.white) : .clear)
                        .shadow(color: selection == i && !p.isDark ? Color(hex: 0x0F172A, alpha: 0.08) : .clear, radius: 2, y: 1))
                    .contentShape(Rectangle())
                    .onTapGesture { selection = i }
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(p.isDark ? Color.white.opacity(0.06) : Color(hex: 0x0F172A, alpha: 0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.line))
    }
}

// MARK: - Mixer

struct MixerPage: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    @State private var seg = 0
    @State private var eqFor: String?

    var body: some View {
        GeometryReader { g in
            // small windows (a 1024-px screen): the outputs rail gives way — the Outputs tab shows the same devices —
            // and strips that don't fit scroll sideways
            let railWidth: CGFloat = g.size.width >= 1100 ? 300 : g.size.width >= 960 ? 250 : 0
            let stripsWidth = g.size.width - railWidth - 48
            HStack(spacing: 0) {
                VStack(spacing: 18) {
                    PageHeader("Mixer") { Segmented(items: ["Apps", "Outputs", "Inputs"], selection: $seg) }
                    let count = seg == 0 ? c.playingApps.count + 1 : seg == 1 ? min(8, c.outputRows.count) : 1
                    if CGFloat(count) * 100 > stripsWidth {
                        ScrollView(.horizontal) { strips(fixedWidth: 100).padding(.bottom, 10) }
                            .frame(maxHeight: .infinity)
                    } else {
                        strips(fixedWidth: nil).frame(maxHeight: .infinity)
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 20)
                if railWidth > 0 {
                    OutputsRail(c: c).frame(width: railWidth)
                        .background(p.isDark ? Color.black.opacity(0.12) : Color.white.opacity(0.3))
                        .overlay(alignment: .leading) { Rectangle().fill(p.line).frame(width: 1) }
                }
            }
        }
        .sheet(item: Binding(get: { eqFor.map { EQTarget(id: $0) } }, set: { eqFor = $0?.id })) { t in
            EQSheet(c: c, bundleID: t.id).themed()
        }
    }

    @ViewBuilder func strips(fixedWidth w: CGFloat?) -> some View {
        HStack(spacing: 8) {
            switch seg {
            case 0:
                let rows = c.playingApps
                if rows.isEmpty {
                    EmptyCard(title: "Nothing is playing", text: "Play something in any app and its channel strip appears here.")
                } else {
                    ForEach(rows) { r in strip(AppStrip(c: c, row: r, openEQ: { eqFor = r.bundleID }), w) }
                }
                MasterStrip(c: c).frame(width: w)
                if w == nil && rows.count < 6 { Spacer(minLength: 0) }
            case 1:
                ForEach(c.outputRows.prefix(8)) { o in strip(DeviceStrip(c: c, row: o), w) }
                if w == nil && c.outputRows.count < 7 { Spacer(minLength: 0) }
            default:
                InputStrip(c: c)
                Spacer()
            }
        }
    }

    @ViewBuilder func strip<V: View>(_ v: V, _ w: CGFloat?) -> some View {
        if let w { v.frame(width: w) } else { v.frame(maxWidth: 132) }
    }
}

struct EQTarget: Identifiable { var id: String }

struct EmptyCard: View {
    @Environment(\.palette) var p
    var title: String
    var text: String
    var body: some View {
        VStack(spacing: 8) {
            LogoMark(size: 34)
            Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.ink)
            Text(text).font(.system(size: 12.5)).foregroundStyle(p.ink3).multilineTextAlignment(.center)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity).card(16)
    }
}

/// Vertical fader 0…400 % (100 % at three quarters).
struct VerticalFader: View {
    @Environment(\.palette) var p
    @Binding var value: Double
    var boost: Bool = true
    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let pos = VolumeScale.position(value, boost: boost)
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2).fill(p.isDark ? Color.white.opacity(0.08) : Color(hex: 0x0F172A, alpha: 0.08)).frame(width: 4)
                RoundedRectangle(cornerRadius: 2)
                    .fill(LinearGradient(stops: value > 1 ? p.boostStops : p.accentStops, startPoint: .bottom, endPoint: .top))
                    .frame(width: 4, height: max(0, h * pos))
                // 0 dB tick
                if boost {
                    Rectangle().fill(p.ink3.opacity(0.7)).frame(width: 14, height: 1).offset(y: -h * VolumeScale.split)
                }
                FaderCap().offset(y: -(h * pos) + 9)
            }
            .frame(width: 30, height: h)
            .overlay(alignment: .trailing) {
                VStack {
                    Text("+").frame(maxHeight: .infinity, alignment: .top)
                    Text("0").offset(y: -h * (VolumeScale.split - 0.5))
                    Spacer()
                    Text("−")
                }.font(.system(size: 9)).foregroundStyle(p.ink3).offset(x: 12).opacity(boost ? 1 : 0)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                value = VolumeScale.value(1 - v.location.y / max(1, h), boost: boost)
            })
        }
        .frame(width: 30)
    }
}

struct FaderCap: View {
    @Environment(\.palette) var p
    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(LinearGradient(colors: [p.faderCapTop, p.faderCapBottom], startPoint: .top, endPoint: .bottom))
            .frame(width: 30, height: 18)
            .overlay(RoundedRectangle(cornerRadius: 1).fill(Color.black.opacity(0.35)).frame(width: 18, height: 2))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.black.opacity(p.isDark ? 0 : 0.08)))
            .shadow(color: .black.opacity(p.isDark ? 0.6 : 0.25), radius: 5, y: 4)
    }
}

struct MSButton: View {
    @Environment(\.palette) var p
    var label: String
    var on: Bool
    var color: Color
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 11, weight: .bold))
                .frame(width: 26, height: 22)
                .foregroundStyle(on ? color : p.ink3)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? color.opacity(0.2) : (p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9))))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? color.opacity(0.5) : p.line))
        }.buttonStyle(.plain)
    }
}

struct StripShell<Content: View>: View {
    @Environment(\.palette) var p
    var master: Bool = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 10) { content }
            .padding(.horizontal, 6).padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(master ? AnyShapeStyle(LinearGradient(colors: [p.sky.opacity(p.isDark ? 0.10 : 0.10), p.violet.opacity(p.isDark ? 0.06 : 0.05)], startPoint: .top, endPoint: .bottom))
                      : AnyShapeStyle(p.isDark ? Color.white.opacity(0.035) : Color.white.opacity(0.6))))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(master ? p.sky.opacity(0.35) : p.line))
    }
}

struct AppStrip: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var row: AppRow
    var openEQ: () -> Void
    @State private var picking = false
    var body: some View {
        StripShell {
            LiveAppIcon(c, bundleID: row.bundleID, pids: row.pids, size: 34, muted: row.muted)
                .frame(width: 46, height: 46)
            // two copies of one app ("afplay · 1069", "afplay · 1070") keep their number on a second line
            let parts = row.name.components(separatedBy: " · ")
            VStack(spacing: 0) {
                Text(parts.first ?? row.name).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                // always two lines, so every strip's EQ curve and fader line up
                Text(parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : " ").font(.system(size: 10)).monospacedDigit().foregroundStyle(p.ink3).lineLimit(1)
            }
            .help(row.name)
            EQCurveView(gains: row.eq.gains, color: p.teal).frame(height: 34).onTapGesture(perform: openEQ).help("Equaliser")
            HStack(spacing: 6) {
                LiveMeterBar(c, .app(row.bundleID, channel: 0), muted: row.muted); LiveMeterBar(c, .app(row.bundleID, channel: 1), muted: row.muted)
                VerticalFader(value: Binding(get: { c.settings.app(row.bundleID).volume }, set: { c.setVolume(row.bundleID, $0) }))
                    .padding(.leading, 2)
            }
            .frame(maxHeight: .infinity)
            Text(VolumeScale.label(row.volume)).font(.system(size: 13)).monospacedDigit().foregroundStyle(row.volume > 1 ? p.amber : p.ink2)
            HStack(spacing: 6) {
                MSButton(label: "M", on: row.muted, color: p.rose) { c.toggleMute(row.bundleID) }
                MSButton(label: "S", on: row.soloed, color: p.amber) { c.toggleSolo(row.bundleID) }
            }
            Button { picking.toggle() } label: {
                Text(row.outputs.count > 1 ? "\(row.outputs.count) outputs" : row.outputs.first.map(c.deviceName) ?? "None")
                    .font(.system(size: 10.5)).foregroundStyle(p.ink2).multilineTextAlignment(.center).lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 7).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.line))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $picking) { OutputPicker(c: c, bundleID: row.bundleID).themedPopover() }
        }
    }
}

struct MasterStrip: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var body: some View {
        StripShell(master: true) {
            LogoTile(size: 40).frame(width: 46, height: 46)
            Text("Master").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.ink)
            EQCurveView(gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], color: p.violet).frame(height: 34)
            HStack(spacing: 6) {
                LiveMeterBar(c, .master(channel: 0), muted: c.settings.masterMuted); LiveMeterBar(c, .master(channel: 1), muted: c.settings.masterMuted)
                VerticalFader(value: Binding(get: { c.settings.masterVolume }, set: { c.setMaster($0) }), boost: false).padding(.leading, 2)
            }
            .frame(maxHeight: .infinity)
            Text(VolumeScale.label(c.settings.masterVolume)).font(.system(size: 13)).monospacedDigit().foregroundStyle(p.ink2)
            HStack(spacing: 6) {
                MSButton(label: "M", on: c.settings.masterMuted, color: p.rose) { c.setMasterMuted(!c.settings.masterMuted) }
                MSButton(label: "S", on: false, color: p.amber) {}.disabled(true).opacity(0.5)
            }
            Text("All outputs").font(.system(size: 10.5)).foregroundStyle(p.ink2)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(RoundedRectangle(cornerRadius: 7).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.line))
        }
        .frame(maxWidth: 110)
    }
}

struct DeviceStrip: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var row: OutputRow
    var body: some View {
        StripShell {
            Glyph(Glyph.device(row.kind), size: 22).foregroundStyle(p.color(for: row.kind))
                .frame(width: 40, height: 40).background(RoundedRectangle(cornerRadius: 11).fill(p.glass2)).overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(p.line))
                .frame(width: 46, height: 46)
            Text(row.name).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
            Text(row.subtitle).font(.system(size: 10)).foregroundStyle(p.ink3).lineLimit(1).frame(height: 34)
            HStack(spacing: 6) {
                LiveMeterBar(c, .device(row.uid, factor: 1)); LiveMeterBar(c, .device(row.uid, factor: 0.92))
                VerticalFader(value: Binding(get: { c.settings.device(row.uid).volume }, set: { c.setDeviceVolume(row.uid, $0) }), boost: false).padding(.leading, 2)
            }.frame(maxHeight: .infinity)
            Text(VolumeScale.label(row.settings.volume)).font(.system(size: 13)).monospacedDigit().foregroundStyle(p.ink2)
            Text(row.active ? "playing" : "idle").font(.system(size: 10.5)).foregroundStyle(row.active ? p.teal : p.ink3)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(RoundedRectangle(cornerRadius: 7).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.line))
        }
    }
}

struct InputStrip: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var body: some View {
        StripShell {
            Glyph(.mic, size: 22).foregroundStyle(p.sky).frame(width: 46, height: 46)
            Text((c.shownInputUID ?? c.inputUID).map(c.deviceName) ?? "No microphone")
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
            HStack(spacing: 6) { LiveMeterBar(c, .mic(factor: 1), width: 10); LiveMeterBar(c, .mic(factor: 0.95), width: 10) }.frame(maxHeight: .infinity)
            Text("Input").font(.system(size: 10.5)).foregroundStyle(p.ink3)
        }
        .frame(maxWidth: 120)
    }
}

/// Right-hand rail: every output with friendly name and live mini-meter.
struct OutputsRail: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    @State private var editing: String?
    @State private var draft = ""
    var body: some View {
        let rows = c.outputRows
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow("Outputs", trailing: "\(rows.count)").padding(.bottom, 4)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(rows) { o in
                        HStack(spacing: 10) {
                            Glyph(Glyph.device(o.kind), size: 20).foregroundStyle(o.active ? p.color(for: o.kind) : p.ink2)
                                .frame(width: 38, height: 38)
                                .background(RoundedRectangle(cornerRadius: 10).fill(p.isDark ? Color.white.opacity(0.06) : Color.white))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.line))
                            VStack(alignment: .leading, spacing: 1) {
                                if editing == o.uid {
                                    TextField("Name", text: $draft, onCommit: { c.renameDevice(o.uid, draft); editing = nil })
                                        .textFieldStyle(.plain).font(.system(size: 13.5, weight: .semibold))
                                } else {
                                    Text(o.name).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                                        .onTapGesture(count: 2) { draft = o.name; editing = o.uid }
                                        .help("Double-click to rename")
                                }
                                Text(o.subtitle).font(.system(size: 11.5)).foregroundStyle(p.ink3).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if o.active {
                                LiveMiniMeter(c, uid: o.uid, color: p.teal, seed: o.uid.hashValue % 7)
                            } else {
                                Pill { Text("idle") }
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 11)
                        .card(14, highlighted: o.active)
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 20)
    }
}

// MARK: - EQ sheet

struct EQSheet: View {
    @Environment(\.palette) var p
    @Environment(\.dismiss) var dismiss
    var c: SoundmapController
    var bundleID: String
    var body: some View {
        let eq = c.settings.app(bundleID).eq
        let name = c.apps.first { $0.bundleID == bundleID }?.name ?? bundleID
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                AppIconView(bundleID: bundleID, size: 30).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Equaliser").font(.system(size: 20, weight: .bold)).foregroundStyle(p.ink)
                    Text(name).font(.system(size: 13)).foregroundStyle(p.ink3)
                }
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
            }
            HStack(spacing: 8) {
                ForEach(EQPreset.allCases.filter { $0 != .custom }, id: \.self) { pr in
                    let on = eq.preset == pr
                    Text(pr.label).font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(on ? (p.isDark ? Color.white : p.ink) : p.ink2)
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(Capsule(style: .circular).fill(on ? p.teal.opacity(0.2) : p.glass2))
                        .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(on ? p.teal.opacity(0.6) : p.line))
                        .onTapGesture { c.setEQ(bundleID, EQSettings(preset: pr)) }
                }
                if eq.preset == .custom { Pill { Text("Custom") } }
            }
            EQCurveView(gains: eq.gains, color: p.teal).frame(height: 90)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(0..<10, id: \.self) { i in
                    VStack(spacing: 6) {
                        Text(String(format: "%+.0f", eq.gains[i])).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(p.ink3)
                        BandSlider(value: Binding(get: { c.settings.app(bundleID).eq.gains[i] }, set: { v in
                            var e = c.settings.app(bundleID).eq; e.gains[i] = v; e.preset = .custom; c.setEQ(bundleID, e)
                        })).frame(height: 150)
                        Text(freqLabel(EQSettings.bandFrequencies[i])).font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.ink2)
                    }.frame(maxWidth: .infinity)
                }
            }
        }
        .padding(24)
        .frame(width: 620)
        .background(AuroraBackground(intensity: 0.6))
    }
    func freqLabel(_ f: Double) -> String { f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))" }
}

struct BandSlider: View {
    @Environment(\.palette) var p
    @Binding var value: Double   // −12 … +12 dB
    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let y = h / 2 - CGFloat(value / 12) * (h / 2 - 9)
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 2).fill(p.track).frame(width: 4).frame(maxHeight: .infinity)
                Rectangle().fill(p.ink3.opacity(0.5)).frame(width: 12, height: 1).offset(y: h / 2)
                RoundedRectangle(cornerRadius: 2).fill(p.accent).frame(width: 4, height: abs(y - h / 2)).offset(y: min(y, h / 2))
                Circle().fill(.white).frame(width: 16, height: 16).shadow(color: .black.opacity(0.35), radius: 3, y: 2).offset(y: y - 8)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let nv = Double((h / 2 - v.location.y) / (h / 2 - 9)) * 12.0
                let clamped: Double = max(-12.0, min(12.0, nv))
                value = (clamped * 2).rounded() / 2
            })
        }
    }
}
