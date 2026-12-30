import SoundmapCore
import SwiftUI

/// Actions the hosting app provides (windows, System Settings, etc.).
public struct UIActions {
    public var openStudio: (StudioPage) -> Void = { _ in }
    public var openSystemSettings: (SettingsPane) -> Void = { _ in }
    public var closePanel: () -> Void = {}
    public var startPairing: () -> Void = {}
    public var quit: () -> Void = {}
    public var speakerTest: (String, Int) -> Void = { _, _ in }
    public var installHelper: () -> Void = {}
    /// Settings › Uninstall Soundmap (the documented way: it also removes the helper and the login item)
    public var uninstall: () -> Void = {}
    public var setLaunchAtLogin: (Bool) -> Void = { _ in }
    /// Round 4 (F5): is Soundmap registered with macOS to open at login, as macOS itself reports it? (nil = unknown here)
    public var launchAtLoginIsOn: () -> Bool? = { nil }
    public var finishOnboarding: () -> Void = {}
    public var closePairing: () -> Void = {}
    public var enableRemote: () -> Void = {}
    /// v2: camera head tracking — make the current direction the front
    public var recentreHead: () -> Void = {}
    public init() {}
}

public enum SettingsPane: String { case audioCapture, localNetwork, loginItems, microphone, sound, camera, bluetooth }

private struct ActionsKey: EnvironmentKey { static let defaultValue = UIActions() }
public extension EnvironmentValues {
    var actions: UIActions {
        get { self[ActionsKey.self] }
        set { self[ActionsKey.self] = newValue }
    }
}

/// Screen 1 — the menu-bar panel.
public struct PanelView: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    @State private var selected: String?
    @FocusState private var focused: Bool
    @Environment(\.panelMaxHeight) var maxHeight
    @State private var rowsHeight: CGFloat = 0
    @State private var panelHeight: CGFloat = 0
    @State private var pickingMain = false
    @State private var listHeight: CGFloat = 0

    public init(controller: SoundmapController) { c = controller }

    /// Height of "Playing now": all rows, or what is left of the screen (the rest scrolls).
    private var listCap: CGFloat {
        let others = panelHeight - listHeight
        guard maxHeight.isFinite, panelHeight > 0 else { return .infinity }
        return max(130, maxHeight - others)
    }

    public var body: some View {
        let rows = c.playingApps
        VStack(spacing: 0) {
            header
            masterCard.padding(.top, 16)
            scenes.padding(.top, 12)
            if c.soundServiceWaiting { WaitingBanner(compact: true).padding(.top, 12) }
            // fix round 3 (B2): the settings file could not be read at this start
            if let st = c.store, st.settingsLine != nil, !st.settingsLineSeen { SettingsFileBanner(c: c, compact: true).padding(.top, 12) }
            if c.engineState == .permissionMissing { permissionCard.padding(.top, 12) }
            if c.headset?.callMode == true { HiFiBanner(c: c, compact: true).padding(.top, 12) }
            if c.cardHeadphones != nil { AirPodsPanelCard(c: c).padding(.top, 12) }
            Eyebrow("Playing now", trailing: rows.isEmpty ? nil : "\(rows.count) app\(rows.count == 1 ? "" : "s")")
                .padding(.horizontal, 2).padding(.top, 18).padding(.bottom, 6)
            if rows.isEmpty {
                emptyState
            } else {
                let list = VStack(spacing: 2) {
                    ForEach(rows) { r in
                        AppPanelRow(c: c, row: r, selected: selected == r.bundleID)
                            .onTapGesture { selected = r.bundleID }
                            .id(r.bundleID)
                    }
                }
                .background(GeometryReader { g in Color.clear.preference(key: RowsHeightKey.self, value: g.size.height) })
                if rowsHeight > listCap {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) { list }
                            .scrollIndicators(.automatic)
                            .frame(height: listCap)
                            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.92),
                                                         .init(color: .black.opacity(0.25), location: 1)], startPoint: .top, endPoint: .bottom))
                            .onChange(of: selected) { _, s in if let s { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(s) } } }
                            .background(GeometryReader { g in Color.clear.preference(key: ListHeightKey.self, value: g.size.height) })
                    }
                } else {
                    list.background(GeometryReader { g in Color.clear.preference(key: ListHeightKey.self, value: g.size.height) })
                }
            }
            footer.padding(.top, 14)
        }
        .padding(18)
        .frame(width: 400)
        .background(GeometryReader { g in Color.clear.preference(key: PanelHeightKey.self, value: g.size.height) })
        .onPreferenceChange(RowsHeightKey.self) { rowsHeight = $0 }
        .onPreferenceChange(ListHeightKey.self) { listHeight = $0 }
        .onPreferenceChange(PanelHeightKey.self) { panelHeight = $0 }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.downArrow) { move(1, rows); return .handled }
        .onKeyPress(.upArrow) { move(-1, rows); return .handled }
        .onKeyPress(.leftArrow) { nudge(-0.05); return .handled }
        .onKeyPress(.rightArrow) { nudge(0.05); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "mM")) { _ in
            if let s = selected { c.toggleMute(s) } else { c.setMasterMuted(!c.settings.masterMuted) }
            return .handled
        }
        .onKeyPress(.escape) { actions.closePanel(); return .handled }
    }

    private func move(_ d: Int, _ rows: [AppRow]) {
        guard !rows.isEmpty else { return }
        let i = rows.firstIndex { $0.bundleID == selected } ?? (d > 0 ? -1 : rows.count)
        selected = rows[max(0, min(rows.count - 1, i + d))].bundleID
    }

    private func nudge(_ d: Double) {
        if let s = selected { c.setVolume(s, c.settings.app(s).volume + d) } else { c.setMaster(c.settings.masterVolume + d) }
    }

    var header: some View {
        HStack {
            HStack(spacing: 10) {
                LogoTile(size: 28)
                Text("Soundmap").font(.system(size: 17, weight: .bold)).foregroundStyle(p.ink)
            }
            Spacer()
            Pill {
                StatusDot(c.doctor.ok ? p.green : p.amber)
                Text("\(c.externalScreens.count) screen\(c.externalScreens.count == 1 ? "" : "s") · \(c.outputDevices.count) output\(c.outputDevices.count == 1 ? "" : "s")")
            }
        }
    }

    var masterCard: some View {
        let main = c.mainOutputUID
        let vol = Binding(get: { c.settings.masterVolume }, set: { c.setMaster($0) })
        return VStack(spacing: 6) {
            HStack(alignment: .center) {
                Button { pickingMain.toggle() } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sound plays from").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.ink3)
                            Text(main.map(c.deviceName) ?? "No output").font(.system(size: 15, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                            Text(main.map { c.deviceSubtitle($0) } ?? "Connect a speaker").font(.system(size: 12.5)).foregroundStyle(p.ink3).lineLimit(1)
                        }
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(p.teal)
                            .frame(width: 26, height: 26).background(Circle().fill(p.teal.opacity(0.14)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Change where sound plays")
                .popover(isPresented: $pickingMain, arrowEdge: .bottom) { MainOutputPicker(c: c).environment(\.actions, actions).themedPopover() }
                Spacer(minLength: 8)
                Button { c.setMasterMuted(!c.settings.masterMuted) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: c.settings.masterMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(c.settings.masterMuted ? p.rose : p.ink3)
                        Text(c.settings.masterMuted ? "Muted" : VolumeScale.label(c.settings.masterVolume))
                            .font(.system(size: 26, weight: .bold)).monospacedDigit().tracking(-0.5)
                            .foregroundStyle(c.settings.masterMuted ? p.rose : p.ink)
                    }
                }.buttonStyle(.plain).help("Mute everything (M)")
            }
            GradientSlider(value: vol)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .card(16)
    }

    var scenes: some View {
        HStack(spacing: 8) {
            ForEach(c.settings.scenes.prefix(4)) { s in
                let on = c.settings.activeSceneID == s.id
                Button { c.activateScene(s.id) } label: {
                    VStack(spacing: 5) {
                        Glyph(Glyph.scene(s.symbol), size: 20).opacity(0.9)
                        Text(s.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    }
                    .foregroundStyle(on ? (p.isDark ? Color.white : p.ink) : p.ink2)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(on ? AnyShapeStyle(LinearGradient(colors: [p.teal.opacity(p.isDark ? 0.25 : 0.18), p.sky.opacity(p.isDark ? 0.18 : 0.10)], startPoint: .topLeading, endPoint: .bottomTrailing))
                              : AnyShapeStyle(p.isDark ? Color.white.opacity(0.04) : Color.white.opacity(0.7))))
                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(on ? p.teal.opacity(0.55) : p.line, lineWidth: 1))
                    .shadow(color: on ? p.teal.opacity(p.isDark ? 0.45 : 0.25) : .clear, radius: 12, y: 6)
                }
                .buttonStyle(.plain)
            }
        }
    }

    var permissionCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Glyph(.warn, size: 18).foregroundStyle(p.amber)
            VStack(alignment: .leading, spacing: 6) {
                Text("Soundmap can't hear apps yet").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(p.ink)
                Text("Allow System Audio Recording so it can set each app's volume. Apps keep playing normally meanwhile.")
                    .font(.system(size: 12)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open System Settings") { actions.openSystemSettings(.audioCapture) }.buttonStyle(GlassButtonStyle(compact: true))
                    Button("Try again") { c.retryEngine() }.buttonStyle(GlassButtonStyle(compact: true))
                }
            }
        }
        .padding(12)
        .card(14, highlighted: true, tint: p.amber)
    }

    var emptyState: some View {
        VStack(spacing: 8) {
            ZStack {
                ForEach(0..<3) { i in
                    Circle().strokeBorder(p.teal.opacity(0.18 - Double(i) * 0.05), lineWidth: 1.5).frame(width: 46 + CGFloat(i) * 22)
                }
                LogoMark(size: 30)
            }.frame(height: 96)
            Text("Nothing is playing").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
            Text("Apps show up here the moment they make a sound.").font(.system(size: 12)).foregroundStyle(p.ink3)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10)
    }

    var footer: some View {
        HStack {
            Button { if !c.doctor.ok { actions.openStudio(.doctor) } } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle().fill((c.doctor.ok ? p.green : p.amber).opacity(0.15))
                        Circle().strokeBorder((c.doctor.ok ? p.green : p.amber).opacity(0.5), lineWidth: 1)
                        Glyph(c.doctor.ok ? .check : .warn, size: 14).foregroundStyle(c.doctor.ok ? p.green : p.amber)
                    }.frame(width: 28, height: 28)
                    Text(c.doctor.summary).font(.system(size: 13)).foregroundStyle(c.doctor.ok ? p.ink2 : p.amber).lineLimit(1)
                }
            }.buttonStyle(.plain)
            Spacer()
            Button("Open Studio") { actions.openStudio(.mixer) }.buttonStyle(GlassButtonStyle())
            Menu {
                Button("Open Studio") { actions.openStudio(.mixer) }
                Button("Sound Doctor") { actions.openStudio(.doctor) }
                Button("Settings…") { actions.openStudio(.settings) }
                Divider()
                Button("Quit Soundmap") { actions.quit() }.keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold)).foregroundStyle(p.ink2)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.8)))
                    .overlay(Circle().strokeBorder(p.line2))
                    .contentShape(Circle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("More: Settings, Sound Doctor, Quit")
            .accessibilityLabel("More")
        }
        .padding(.top, 14)
        .overlay(alignment: .top) { Rectangle().fill(p.line).frame(height: 1) }
    }
}

private struct RowsHeightKey: PreferenceKey { static let defaultValue: CGFloat = 0; static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) } }
private struct ListHeightKey: PreferenceKey { static let defaultValue: CGFloat = 0; static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) } }
private struct PanelHeightKey: PreferenceKey { static let defaultValue: CGFloat = 0; static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) } }

private struct PanelMaxHeightKey: EnvironmentKey { static let defaultValue: CGFloat = .infinity }
public extension EnvironmentValues {
    /// The tallest the panel may be (the screen under the menu bar); "Playing now" scrolls beyond that.
    var panelMaxHeight: CGFloat {
        get { self[PanelMaxHeightKey.self] }
        set { self[PanelMaxHeightKey.self] = newValue }
    }
}

/// One app in "Playing now".
struct AppPanelRow: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var row: AppRow
    var selected: Bool
    @State private var picking = false

    var body: some View {
        let vol = Binding(get: { c.settings.app(row.bundleID).volume }, set: { c.setVolume(row.bundleID, $0) })
        // fix round 3 (B6 / E3): Soundmap is leaving this app alone for a while; the row says so in plain words
        let aside = c.routeStatus[row.bundleID].flatMap { $0.isSetAside() ? $0 : nil }
        VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .center, spacing: 12) {
            LiveAppIcon(c, bundleID: row.bundleID, pids: row.pids, size: 36, muted: row.muted)
                .frame(width: 44, height: 44)
                .onTapGesture { c.toggleMute(row.bundleID) }
                .help(row.muted ? "Unmute" : "Mute")
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(row.name).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                    if row.ducked { Text("ducked").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(p.sky).padding(.horizontal, 5).padding(.vertical, 1).background(Capsule(style: .circular).fill(p.sky.opacity(0.14))) }
                    Spacer()
                    if aside != nil {
                        Text("on its own").font(.system(size: 13, weight: .medium)).foregroundStyle(p.sky)
                    } else {
                    Text(row.muted ? "muted" : row.volume > 1.0 ? "\(VolumeScale.label(row.volume)) boost" : VolumeScale.label(row.volume))
                        .font(.system(size: 13, weight: .medium)).monospacedDigit()
                        .foregroundStyle(row.muted ? p.rose : row.volume > 1.0 ? p.amber : p.ink2)
                    }
                }
                HStack(spacing: 8) {
                    GradientSlider(value: vol, boost: true).opacity(aside != nil ? 0.35 : 1)
                    Button { picking.toggle() } label: { chip }
                        .buttonStyle(.plain)
                        .popover(isPresented: $picking, arrowEdge: .bottom) {
                            OutputPicker(c: c, bundleID: row.bundleID).themedPopover()
                        }
                }
            }
        }
        if let line = aside?.line(app: row.name) {
            // (the volume and the output chosen here are kept and apply again when Soundmap takes the app back)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "pause.circle").font(.system(size: 12, weight: .semibold)).foregroundStyle(p.sky).padding(.top, 1)
                Text(line).font(.system(size: 11.5)).foregroundStyle(p.ink2).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 56)
        }
        }
        .padding(.vertical, 8).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(selected ? (p.isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.75)) : .clear))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(selected ? p.line : .clear, lineWidth: 1))
        .contentShape(Rectangle())
    }

    var chip: some View {
        let outs = row.outputs
        let first = outs.first
        let dev = first.flatMap { uid in c.outputDevices.first { $0.uid == uid } }
        let k = dev.map(c.kind(of:)) ?? .other
        let text = outs.count > 1 ? "\(outs.count) outputs" : first.map(c.deviceName) ?? "None"
        return DeviceChip(kind: outs.count > 1 ? .virtual : k, text: text, color: p.color(for: k))
            .frame(maxWidth: 150, alignment: .trailing)
    }
}

/// The main output: every speaker with where it is, and a test sound to hear which one it is.
public struct MainOutputPicker: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    @Environment(\.dismiss) var dismiss
    var c: SoundmapController
    public init(c: SoundmapController) { self.c = c }
    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Eyebrow("Play sound from").padding(.horizontal, 8).padding(.bottom, 4)
            ForEach(c.outputRows) { o in
                HStack(spacing: 10) {
                    Button { c.setMainOutput(o.uid); dismiss() } label: {
                        HStack(spacing: 10) {
                            Glyph(Glyph.device(o.kind), size: 16).foregroundStyle(p.color(for: o.kind)).frame(width: 30, height: 30)
                                .background(RoundedRectangle(cornerRadius: 8).fill(p.glass2)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.line))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(o.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                                Text(o.subtitle).font(.system(size: 11)).foregroundStyle(p.ink3).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            if o.isMain { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(p.teal) }
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button("Test") { actions.speakerTest(o.uid, 0) }.buttonStyle(GlassButtonStyle(compact: true)).help("Play a short sound on this speaker")
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 10).fill(o.isMain ? p.teal.opacity(0.10) : .clear))
            }
            Text("Not sure which is which? Press Test and listen.").font(.system(size: 11.5)).foregroundStyle(p.ink3)
                .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
        }
        .padding(10)
        .frame(width: 340)
    }
}

/// Pick one output, or several (multi-output).
public struct OutputPicker: View {
    @Environment(\.palette) var p
    @Environment(\.dismiss) var dismiss
    var c: SoundmapController
    var bundleID: String
    public init(c: SoundmapController, bundleID: String) { self.c = c; self.bundleID = bundleID }
    public var body: some View {
        let chosen = c.settings.app(bundleID).outputs
        let current = c.router.outputs(for: bundleID).uids
        VStack(alignment: .leading, spacing: 4) {
            Eyebrow("Play on").padding(.horizontal, 8).padding(.bottom, 4)
            ForEach(c.outputRows) { o in
                let on = current.contains(o.uid)
                HStack(spacing: 10) {
                    Glyph(Glyph.device(o.kind), size: 16).foregroundStyle(p.color(for: o.kind)).frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8).fill(p.glass2)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(p.line))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(o.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                        Text(o.subtitle).font(.system(size: 11)).foregroundStyle(p.ink3)
                    }
                    Spacer(minLength: 16)
                    Button { c.toggleOutput(bundleID, o.uid) } label: {
                        Image(systemName: on ? "plus.circle.fill" : "plus.circle").foregroundStyle(on ? p.teal : p.ink3)
                    }.buttonStyle(.plain).help("Also play here (multi-output)")
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(on ? p.teal : .clear)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 10).fill(on ? p.teal.opacity(0.10) : .clear))
                .contentShape(Rectangle())
                .onTapGesture { c.setOutputs(bundleID, [o.uid]); dismiss() }   // a pick closes the menu; "+" keeps it open
            }
            Divider().padding(.vertical, 4)
            Button { c.setOutputs(bundleID, []); dismiss() } label: {
                HStack { Image(systemName: chosen.isEmpty ? "checkmark" : "arrow.uturn.backward"); Text("Follow the main output") }
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(p.ink2)
            }.buttonStyle(.plain).padding(.horizontal, 8).padding(.bottom, 4)
        }
        .padding(10)
        .frame(width: 300)
    }
}

extension View {
    func themedPopover() -> some View { self.themed().background(AuroraBackground(intensity: 0.4)) }
}
