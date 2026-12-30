import SoundmapCore
import SwiftUI

// MARK: - Scenes

struct ScenesPage: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    @State private var naming = false
    @State private var newName = ""
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader("Scenes", subtitle: "One click sets volumes, outputs and EQ for every app.") {
                    Button { newName = ""; naming = true } label: { HStack(spacing: 6) { Glyph(.plus, size: 13); Text("Save current as scene") } }
                        .buttonStyle(PrimaryButtonStyle())
                }
                let scenes = c.settings.scenes
                Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                    ForEach(Array(stride(from: 0, to: scenes.count, by: 2)), id: \.self) { i in
                        GridRow {
                            SceneCard(c: c, scene: scenes[i])
                            if i + 1 < scenes.count { SceneCard(c: c, scene: scenes[i + 1]) } else { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                        }
                    }
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
        }
        .sheet(isPresented: $naming) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Save current as scene").font(.system(size: 18, weight: .bold)).foregroundStyle(p.ink)
                Text("Remembers every app's volume, mute, output and EQ, plus the main volume.").font(.system(size: 13)).foregroundStyle(p.ink2)
                TextField("Scene name", text: $newName).textFieldStyle(.roundedBorder)
                HStack { Spacer()
                    Button("Cancel") { naming = false }.buttonStyle(GlassButtonStyle())
                    Button("Save") { let s = c.saveCurrentAsScene(name: newName.isEmpty ? "My scene" : newName); c.activateScene(s.id); naming = false }
                        .buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 420).themed().background(AuroraBackground(intensity: 0.5))
        }
    }
}

struct SceneCard: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var scene: SoundScene
    var body: some View {
        let on = c.settings.activeSceneID == scene.id
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Glyph(Glyph.scene(scene.symbol), size: 22).foregroundStyle(tint)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(tint.opacity(on ? 0.2 : 0.1)))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(tint.opacity(on ? 0.6 : 0.3)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(scene.name).font(.system(size: 17, weight: .bold)).foregroundStyle(p.ink)
                    Text(scene.subtitle).font(.system(size: 12.5)).foregroundStyle(p.ink3)
                }
                Spacer()
                if on { Pill { StatusDot(p.teal); Text("Active") } }
            }
            VStack(alignment: .leading, spacing: 6) {
                if let v = scene.masterVolume { line("speaker.wave.2", "Main volume \(VolumeScale.label(v))") }
                if scene.limiter { line("waveform.path", "Quiet limiter on, no sudden peaks") }
                if !scene.apps.isEmpty { line("square.stack", "\(scene.apps.count) app setting\(scene.apps.count == 1 ? "" : "s") saved") }
                switch scene.id {
                case "movie": line("tv", "Everything plays on the TV")
                case "meeting": line("headphones", "Calls on the headset, music ducked")
                case "work": line("hifispeaker", "Back to your usual speakers")
                default: EmptyView()
                }
                ForEach(scene.triggers.indices, id: \.self) { i in
                    line("bolt", triggerText(scene.triggers[i]) + (scene.autoEnabled ? "" : " (off)"))
                }
            }
            Spacer(minLength: 0)
            HStack {
                if on {
                    Text("Playing this way now").font(.system(size: 12.5)).foregroundStyle(p.teal)
                } else {
                    Button("Activate") { c.activateScene(scene.id) }.buttonStyle(PrimaryCompact())
                }
                Spacer()
                if !scene.triggers.isEmpty {
                    Text("Switch on by itself").font(.system(size: 12)).foregroundStyle(p.ink2)
                    GradientToggle(isOn: Binding(get: { scene.autoEnabled }, set: { var s = scene; s.autoEnabled = $0; c.updateScene(s) })).scaleEffect(0.85)
                }
                if !scene.builtIn {
                    Button { c.deleteScene(scene.id) } label: { Image(systemName: "trash").foregroundStyle(p.ink3) }.buttonStyle(.plain).help("Delete scene")
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card(18, highlighted: on, tint: tint)
    }
    var tint: Color {
        switch scene.symbol { case "meeting": return p.sky; case "movie": return p.violet; case "night": return p.amber; default: return p.teal }
    }
    func line(_ icon: String, _ t: String) -> some View {
        HStack(spacing: 8) { Image(systemName: icon).frame(width: 16).foregroundStyle(p.ink3); Text(t) }.font(.system(size: 13)).foregroundStyle(p.ink2)
    }
    func triggerText(_ t: SceneTrigger) -> String {
        switch t {
        case .appStarts(let b): return "When \(c.apps.first { $0.bundleID == b }?.name ?? appName(b)) starts"
        case .deviceConnects(let u): return "When \(c.deviceName(u)) connects"
        case .timeWindow(let a, let b): return String(format: "From %02d:%02d to %02d:%02d", a / 60, a % 60, b / 60, b % 60)
        }
    }
    func appName(_ b: String) -> String { b == "us.zoom.xos" ? "Zoom" : b.components(separatedBy: ".").last?.capitalized ?? b }
}

struct PrimaryCompact: ButtonStyle {
    @Environment(\.palette) var p
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.isDark ? p.onAccent : .white)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 9).fill(p.accent))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

struct AnyButtonStyle: ButtonStyle {
    let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ s: S) { make = { AnyView(s.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

// MARK: - Outputs

struct OutputsPage: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var initiallyOpen: String? = nil
    @State private var expanded: String?
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader("Outputs", subtitle: "Every speaker, screen and headset this Mac can play on.")
                VStack(spacing: 10) {
                    ForEach(c.outputRows) { o in OutputCard(c: c, row: o, expanded: expanded == o.uid) { expanded = expanded == o.uid ? nil : o.uid } }
                }
                Eyebrow("Backup order").padding(.top, 8)
                Text("If the output in use disappears, Soundmap moves sound to the first one still connected.").font(.system(size: 13)).foregroundStyle(p.ink2)
                PreferredOrderList(c: c)
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
        }
        .onAppear { if expanded == nil { expanded = initiallyOpen ?? c.mainOutputUID } }
    }
}

struct OutputCard: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var row: OutputRow
    var expanded: Bool
    var toggle: () -> Void
    @State private var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Glyph(Glyph.device(row.kind), size: 22).foregroundStyle(p.color(for: row.kind))
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(p.isDark ? Color.white.opacity(0.06) : Color.white))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(p.line))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(row.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.ink)
                        if row.isMain { tag("MAIN", p.teal) }
                        if row.isAlert { tag("ALERTS", p.violet) }
                        if c.settings.space.enabled && c.isHeadphones(row.uid) { tag("SPACE", p.sky) }
                        if row.settings.surround == true && row.channels >= 6 { tag("5.1 UPMIX", p.violet) }
                        if let eq = row.settings.eq, !eq.isFlat { tag("EQ · \(eq.preset.label.uppercased())", p.teal) }
                    }
                    Text((row.subtitle.contains("5.1") ? row.subtitle : "\(row.subtitle) · \(row.channels) ch") + " · \(Int(row.sampleRate / 1000)) kHz")
                        .font(.system(size: 12)).foregroundStyle(p.ink3)
                }
                Spacer()
                if !expanded {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.wave.2.fill").font(.system(size: 11)).foregroundStyle(p.ink3)
                        GradientSlider(value: Binding(get: { c.settings.device(row.uid).volume }, set: { c.setDeviceVolume(row.uid, $0) }), height: 5, thumb: 14)
                            .frame(width: 160)
                        Text(VolumeScale.label(row.settings.volume)).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(p.ink2).frame(width: 40, alignment: .trailing)
                    }.padding(.trailing, 12)
                }
                if row.active { LiveMiniMeter(c, uid: row.uid, color: p.teal) } else { Pill { Text("idle") } }
                Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0)).foregroundStyle(p.ink3)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            if expanded {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Text("Name").frame(width: 90, alignment: .leading).foregroundStyle(p.ink2)
                        TextField(row.systemName, text: $name, onCommit: { c.renameDevice(row.uid, name) })
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                        Text("macOS calls it “\(row.systemName)”").font(.system(size: 12)).foregroundStyle(p.ink3)
                    }
                    HStack(spacing: 10) {
                        Text("Type").frame(width: 90, alignment: .leading).foregroundStyle(p.ink2)
                        Picker("", selection: Binding(get: { row.kind }, set: { c.setDeviceKind(row.uid, $0) })) {
                            ForEach([DeviceKind.screen, .tv, .usb, .bluetooth, .builtin, .airplay, .virtual, .other], id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden().frame(width: 160)
                    }
                    sliderRow("Volume", Binding(get: { c.settings.device(row.uid).volume }, set: { c.setDeviceVolume(row.uid, $0) }), VolumeScale.label(row.settings.volume))
                    sliderRow("Balance", Binding(get: { (c.settings.device(row.uid).balance + 1) / 2 }, set: { c.setDeviceBalance(row.uid, $0 * 2 - 1) }),
                              balanceText(row.settings.balance))
                    sliderRow("Delay", Binding(get: { c.settings.device(row.uid).delayMs / 500 }, set: { c.setDeviceDelay(row.uid, ($0 * 500).rounded()) }),
                              "\(Safe.int(row.settings.delayMs)) ms")
                    HStack(alignment: .top, spacing: 10) {
                        Text("Sound").frame(width: 90, alignment: .leading).foregroundStyle(p.ink2).padding(.top, 4)
                        DeviceSoundControls(c: c, uid: row.uid, curveHeight: 54).frame(maxWidth: 470)
                    }
                    // what this output is: Soundmap's guess (Bluetooth class, name) or the person's word (M5)
                    HStack(spacing: 10) {
                        Text("This is").frame(width: 90, alignment: .leading).foregroundStyle(p.ink2)
                        Picker("", selection: Binding(get: { c.settings.device(row.uid).headphones }, set: { c.setDeviceHeadphones(row.uid, $0) })) {
                            Text("Automatic").tag(Bool?.none)
                            Text("Headphones").tag(Bool?.some(true))
                            Text("Speakers").tag(Bool?.some(false))
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 270)
                        Text(c.settings.device(row.uid).headphones == nil
                             ? (c.isHeadphones(row.uid) ? "Looks like headphones: Space plays here" : "Looks like speakers: Space never plays here")
                             : (c.isHeadphones(row.uid) ? "Space plays here when it's on" : "Space never plays here"))
                            .font(.system(size: 12)).foregroundStyle(p.ink3).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    if row.channels >= 6 {
                        HStack(spacing: 10) {
                            Text("Surround").frame(width: 90, alignment: .leading).foregroundStyle(p.ink2)
                            GradientToggle(isOn: Binding(get: { row.settings.surround == true }, set: { c.setDeviceSurround(row.uid, $0) }))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Surround 5.1 upmix").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                                Text("Only useful with a 5.1 soundbar or receiver. Stereo apps are spread to all \(row.channels) channels.")
                                    .font(.system(size: 12)).foregroundStyle(p.ink3)
                            }
                        }
                    }
                    HStack(spacing: 8) {
                        Text("").frame(width: 90)
                        Button("Test left") { actions.speakerTest(row.uid, 0) }.buttonStyle(GlassButtonStyle(compact: true))
                        Button("Test right") { actions.speakerTest(row.uid, 1) }.buttonStyle(GlassButtonStyle(compact: true))
                        if !row.isMain { Button("Make main output") { c.setMainOutput(row.uid) }.buttonStyle(GlassButtonStyle(compact: true)) }
                        if !row.isAlert { Button("Use for alerts") { c.setAlertDevice(row.uid) }.buttonStyle(GlassButtonStyle(compact: true)) }
                    }
                }
                .font(.system(size: 13))
                .padding(.leading, 56)
                .onAppear { name = c.settings.device(row.uid).friendlyName ?? "" }
            }
        }
        .padding(16)
        .card(16, highlighted: row.active)
    }
    func tag(_ t: String, _ col: Color) -> some View {
        Text(t).font(.system(size: 9.5, weight: .bold)).tracking(1).foregroundStyle(col)
            .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule(style: .circular).fill(col.opacity(0.14)))
    }
    func sliderRow(_ label: String, _ v: Binding<Double>, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 90, alignment: .leading).foregroundStyle(p.ink2)
            GradientSlider(value: v, thumb: 16).frame(maxWidth: 320)
            Text(value).monospacedDigit().foregroundStyle(p.ink2).frame(width: 70, alignment: .leading)
        }
    }
    func balanceText(_ b: Double) -> String { abs(b) < 0.02 ? "Centre" : b < 0 ? "L \(Safe.int(-b * 100))" : "R \(Safe.int(b * 100))" }
}

struct PreferredOrderList: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var body: some View {
        let rows = orderedRows
        VStack(spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.element.uid) { i, o in
                HStack(spacing: 12) {
                    Text("\(i + 1)").font(.system(size: 13, weight: .bold)).monospacedDigit().foregroundStyle(p.teal).frame(width: 22)
                    Glyph(Glyph.device(o.kind), size: 16).foregroundStyle(p.ink2)
                    Text(o.name).font(.system(size: 13.5)).foregroundStyle(p.ink)
                    Spacer()
                    Button { move(o.uid, -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).disabled(i == 0)
                    Button { move(o.uid, 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).disabled(i == rows.count - 1)
                    Image(systemName: "line.3.horizontal").foregroundStyle(p.ink3)
                }
                .foregroundStyle(p.ink3)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .card(12)
                .draggable(o.uid)
                .dropDestination(for: String.self) { items, _ in
                    guard let u = items.first, u != o.uid else { return false }
                    var order = rows.map(\.uid); order.removeAll { $0 == u }
                    order.insert(u, at: order.firstIndex(of: o.uid) ?? order.count)
                    c.setPreferredOrder(order); return true
                }
            }
        }
        .frame(maxWidth: 520)
    }
    var orderedRows: [OutputRow] {
        let rows = c.outputRows.filter { $0.kind != .virtual }
        let order = c.settings.preferredOutputOrder
        return rows.sorted { (order.firstIndex(of: $0.uid) ?? 99 + (rows.firstIndex(of: $0) ?? 0)) < (order.firstIndex(of: $1.uid) ?? 99 + (rows.firstIndex(of: $1) ?? 0)) }
    }
    func move(_ uid: String, _ d: Int) {
        var order = orderedRows.map(\.uid)
        guard let i = order.firstIndex(of: uid) else { return }
        let j = max(0, min(order.count - 1, i + d))
        order.swapAt(i, j); c.setPreferredOrder(order)
    }
}

// MARK: - Microphone

struct MicrophonePage: View {
    @Environment(\.palette) var p
    @Environment(\.metersLive) var live
    /// nothing is shown when the input is not metered (a Bluetooth headset mic, H1)
    var micLevel: Float { live && c.micMeterNote == nil ? c.levels.mic : 0 }
    @Environment(\.actions) var actions
    var c: SoundmapController
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                PageHeader("Microphone", subtitle: "Pick the microphone apps use and mute it from anywhere with \(c.settings.micMuteShortcut.display).")
                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 18) {
                        ZStack {
                            Circle().fill(RadialGradient(colors: [(c.micMuted ? p.rose : p.teal).opacity(0.25), .clear], center: .center, startRadius: 0, endRadius: 110))
                            ForEach(0..<3, id: \.self) { i in
                                Circle().strokeBorder((c.micMuted ? p.rose : p.teal).opacity(0.25 - Double(i) * 0.06), lineWidth: 2)
                                    .frame(width: 110 + CGFloat(i) * 34 + CGFloat(c.micMuted ? 0 : micLevel * 40))
                            }
                            Glyph(.mic, size: 46, lineWidth: 2.2).foregroundStyle(c.micMuted ? p.rose : p.ink)
                            if c.micMuted { Rectangle().fill(p.rose).frame(width: 70, height: 3).rotationEffect(.degrees(-45)) }
                        }.frame(width: 220, height: 220)
                        Button(c.micMuted ? "Unmute microphone" : "Mute microphone") { c.setMicMuted(!c.micMuted) }
                            .buttonStyle(PrimaryButtonStyle())
                        HStack(spacing: 6) {
                            Text("Shortcut").foregroundStyle(p.ink3)
                            Text(c.settings.micMuteShortcut.display).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.ink)
                                .padding(.horizontal, 8).padding(.vertical, 3).background(RoundedRectangle(cornerRadius: 6).fill(p.glass2))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(p.line))
                        }.font(.system(size: 12.5))
                    }
                    .padding(24).frame(width: 300).card(20)
                    VStack(alignment: .leading, spacing: 10) {
                        Eyebrow("Input")
                        ForEach(c.inputDevices.filter { !$0.name.hasPrefix("BlackHole") || c.inputDevices.count < 3 }) { d in
                            let on = (c.shownInputUID ?? c.inputUID) == d.uid
                            HStack(spacing: 12) {
                                Glyph(d.transport == .usb || d.transport == .bluetooth ? .headset : d.transport == .builtIn ? .mac : .mic, size: 18)
                                    .foregroundStyle(on ? p.teal : p.ink2).frame(width: 36, height: 36)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(p.glass2))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(c.deviceName(d.uid)).font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                                    Text("\(d.transport.label) · \(d.inputChannels) ch").font(.system(size: 12)).foregroundStyle(p.ink3)
                                }
                                Spacer()
                                if on { MeterBar(level: c.micMuted ? 0 : micLevel, width: 6).frame(height: 30).rotationEffect(.degrees(0)) }
                                Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? p.teal : p.ink3)
                            }
                            .padding(12).card(14, highlighted: on)
                            .contentShape(Rectangle())
                            .onTapGesture { c.setInputDevice(d.uid) }
                        }
                        Eyebrow("Level").padding(.top, 10)
                        VStack(alignment: .leading, spacing: 10) {
                            LEDBar(level: c.micMuted ? 0 : micLevel, segments: 36).frame(height: 18)
                            HStack {
                                Text(c.micMeterNote ?? "Speak normally: the bar should reach the yellow part.").font(.system(size: 12.5))
                                    .foregroundStyle(c.micMeterNote != nil ? p.amber : p.ink2).fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Text(c.micMuted ? "muted" : c.micMeterNote != nil ? "not metered" : micLevel > 0.001 ? String(format: "%.0f dB", 20 * log10(Double(micLevel))) : "silent")
                                    .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(c.micMuted ? p.rose : p.ink3)
                            }
                        }
                        .padding(16).card(14)
                        Eyebrow("While muted").padding(.top, 10)
                        HStack(spacing: 14) {
                            MicMutedBadge()
                            Text("This badge stays on top of every window, on the screen with your mouse, until you unmute.")
                                .font(.system(size: 12.5)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16).card(14)
                        Text("The level meter needs microphone permission. Soundmap never records or sends your voice anywhere.")
                            .font(.system(size: 12)).foregroundStyle(p.ink3).padding(.top, 4)
                    }
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
        }
        .onAppear { c.startMicMeter() }
        .onDisappear { c.stopMicMeter() }
    }
}

// MARK: - Settings

struct SettingsPage: View {
    /// Round 5: is the iPhone remote part of this build? (`RemoteFeature.available`; screenshots of the remote's own
    /// rows pass true)
    var remoteAvailable = RemoteFeature.available
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    @State private var confirmReset = false
    @State private var confirmUninstall = false
    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader("Settings")
                group("General") {
                    row("Appearance") {
                        Segmented(items: ["System", "Light", "Dark"], selection: Binding(
                            get: { [.system, .light, .dark].firstIndex(of: c.settings.appearance) ?? 0 },
                            set: { c.settings.appearance = [Appearance.system, .light, .dark][$0] }))
                    }
                    // round 4 (F5): the switch shows what macOS itself reports, not what the settings file says (a
                    // settings file brought over from another Mac said "on" while no login item was registered)
                    row("Open at login") { GradientToggle(isOn: Binding(get: { actions.launchAtLoginIsOn() ?? c.settings.launchAtLogin },
                                                                         set: { actions.setLaunchAtLogin($0); c.settings.launchAtLogin = actions.launchAtLoginIsOn() ?? $0 })) }
                    row("Open the panel") { KeyCap(c.settings.panelShortcut.display) }
                    row("Mute microphone") { KeyCap(c.settings.micMuteShortcut.display) }
                }
                group("Sound") {
                    row("Per-app volume", detail: "Turn off to leave every app untouched.") {
                        GradientToggle(isOn: Binding(get: { c.settings.engineEnabled }, set: { c.setEngineEnabled($0) }))
                    }
                    row("Sound follows window") { GradientToggle(isOn: Binding(get: { c.settings.followWindow }, set: { c.setFollowWindow($0) })) }
                    row("Lower other sound during calls", detail: "Other apps drop to \(Safe.int(c.settings.duckingLevel * 100))% while a call app is playing.") {
                        HStack(spacing: 12) {
                            GradientSlider(value: Binding(get: { c.settings.duckingLevel }, set: { c.settings.duckingLevel = (($0 * 20).rounded() / 20); c.replan() }), height: 5, thumb: 14)
                                .frame(width: 140).opacity(c.settings.duckingEnabled ? 1 : 0.4).disabled(!c.settings.duckingEnabled)
                            GradientToggle(isOn: Binding(get: { c.settings.duckingEnabled }, set: { c.settings.duckingEnabled = $0; c.replan() }))
                        }
                    }
                }
                group("iPhone remote") {
                    // Round 5: switched off in this version: ONE plain line, no switch, no button, no list of phones
                    if !remoteAvailable {
                        row(RemoteFeature.offLine, detail: nil) { EmptyView() }
                    }
                    if remoteAvailable {
                    row("Allow the iPhone remote", detail: "Paired iPhones on this Wi-Fi can change volumes and where apps play.") {
                        GradientToggle(isOn: Binding(get: { c.settings.remoteEnabled }, set: { c.settings.remoteEnabled = $0 }))
                    }
                    }
                    if remoteAvailable, c.settings.remoteEnabled {
                        // Fix round 4 (F2): Soundmap is on the network only while a phone is paired or a code is showing
                        let status = RemoteWords.status(running: c.remote.running, port: c.remote.port, error: c.remote.lastError,
                                                        phones: c.settings.pairedPhones.count, codeShowing: c.remote.pairingCode != nil, macName: c.remote.macName)
                        row(status.title, detail: status.detail) {
                            if c.remote.running || c.remote.lastError != nil {
                                Button("Local Network…") { actions.openSystemSettings(.localNetwork) }.buttonStyle(GlassButtonStyle(compact: true))
                            }
                        }
                        row("Pair an iPhone", detail: RemoteWords.pairDetail) {
                            Button("Pair an iPhone") { actions.startPairing() }.buttonStyle(GlassButtonStyle(compact: true))
                        }
                        ForEach(c.settings.pairedPhones.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }), id: \.key) { tok, name in
                            row(name, detail: c.remote.connected.contains(name) ? "Connected now" : "Paired") {
                                Button("Remove") { c.settings.pairedPhones[tok] = nil }.buttonStyle(GlassButtonStyle(compact: true))
                            }
                        }
                        if !c.settings.pairedPhones.isEmpty {
                            row(RemoteWords.notEncryptedTitle, detail: RemoteWords.notEncryptedDetail) {
                                Image(systemName: "wifi.exclamationmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.amber)
                            }
                        }
                    }
                }
                group("Privacy") {
                    row("System Audio Recording", detail: "Needed to set each app's volume. Audio never leaves your Mac.") {
                        Button("Open") { actions.openSystemSettings(.audioCapture) }.buttonStyle(GlassButtonStyle(compact: true))
                    }
                    row("Reset Soundmap", detail: "Forgets every setting, name and scene.") {
                        Button("Reset…") { confirmReset = true }.buttonStyle(GlassButtonStyle(compact: true))
                    }
                    row("Uninstall Soundmap", detail: UninstallWords.settingsRow) {
                        Button("Uninstall…") { confirmUninstall = true }.buttonStyle(GlassButtonStyle(compact: true))
                    }
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(UninstallWords.title, isPresented: $confirmUninstall) {
            Button(UninstallWords.confirm, role: .destructive) { actions.uninstall() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(UninstallWords.detail) }
        .alert("Reset Soundmap?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { c.resetEverything() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Every setting, name and scene goes back to the start.") }
    }

    func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(title).padding(.bottom, 8)
            VStack(spacing: 0) { content() }.card(16)
        }
    }
    func row<C: View>(_ title: String, detail: String? = nil, @ViewBuilder _ trailing: () -> C) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14)).foregroundStyle(p.ink)
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(p.ink3) }
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(p.line).frame(height: 1).padding(.leading, 16) }
    }
}

struct KeyCap: View {
    @Environment(\.palette) var p
    var text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 7).fill(p.glass2))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(p.line2))
    }
}

/// Segmented input meter.
struct LEDBar: View {
    @Environment(\.palette) var p
    var level: Float
    var segments: Int
    var body: some View {
        let lit = Int((min(1, powf(level, 0.6)) * Float(segments)).rounded())
        HStack(spacing: 3) {
            ForEach(0..<segments, id: \.self) { i in
                let f = Double(i) / Double(segments)
                let col = f > 0.85 ? p.rose : f > 0.65 ? p.amber : p.teal
                RoundedRectangle(cornerRadius: 2).fill(i < lit ? col : (f > 0.65 ? col.opacity(p.isDark ? 0.18 : 0.16) : (p.isDark ? Color.white.opacity(0.07) : Color(hex: 0x0F172A, alpha: 0.07))))
                    .shadow(color: i < lit ? col.opacity(0.6) : .clear, radius: 3)
            }
        }
    }
}

/// Floating "microphone muted" badge (also shown by the app as a small always-on-top panel).
public struct MicMutedBadge: View {
    @Environment(\.palette) var p
    public init() {}
    public var body: some View {
        HStack(spacing: 8) {
            ZStack {
                Glyph(.mic, size: 16, lineWidth: 2).foregroundStyle(.white)
                Rectangle().fill(.white).frame(width: 20, height: 2).rotationEffect(.degrees(-45))
            }
            .frame(width: 30, height: 30)
            .background(Circle().fill(LinearGradient(colors: [p.rose, Color(hex: 0xE11D48)], startPoint: .top, endPoint: .bottom)))
            Text("Mic muted").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.isDark ? .white : p.ink)
        }
        .padding(.leading, 5).padding(.trailing, 14).padding(.vertical, 5)
        .fixedSize()
        .background(Capsule(style: .circular).fill(p.isDark ? Color(hex: 0x1A1F2B, alpha: 0.95) : Color.white.opacity(0.97)))
        .overlay(Capsule(style: .circular).strokeBorder(p.rose.opacity(0.5), lineWidth: 1))
        .shadow(color: p.rose.opacity(0.3), radius: 12, y: 4)
    }
}
