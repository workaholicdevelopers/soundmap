import SoundmapCore
import SwiftUI

// MARK: - Headphones page (SPEC v2 V1, V7)

struct HeadphonesPage: View {
    @Environment(\.palette) var p
    var c: SoundmapController

    var body: some View {
        let card = c.cardHeadphones
        let uid = card?.outputUID ?? c.headphoneOutputs.first?.uid
        GeometryReader { geo in
        let narrow = geo.size.width < 900
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader("Headphones", subtitle: "Battery, sound quality and the microphone guard for AirPods and other headsets.")
                if c.headset?.callMode == true { HiFiBanner(c: c) }
                if card != nil || uid != nil {
                    HeadphonesHero(c: c, info: card?.info, uid: uid, narrow: narrow)
                } else {
                    noHeadphones
                }
                if narrow {
                    HiFiGuardCard(c: c)
                    if let uid { DeviceSoundCard(c: c, uid: uid) }
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        HiFiGuardCard(c: c).frame(maxWidth: .infinity)
                        if let uid { DeviceSoundCard(c: c, uid: uid).frame(maxWidth: .infinity) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
        }
        }
    }

    var noHeadphones: some View {
        HStack(spacing: 18) {
            ZStack {
                ForEach(0..<3) { i in Circle().strokeBorder(p.sky.opacity(0.22 - Double(i) * 0.06), lineWidth: 1.5).frame(width: 60 + CGFloat(i) * 26) }
                Glyph(.headset, size: 30).foregroundStyle(p.sky)
            }.frame(width: 130, height: 120)
            VStack(alignment: .leading, spacing: 5) {
                Text("No headphones connected").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.ink)
                Text("Connect AirPods or any headset: battery, sound quality and Soundmap Space show up here.")
                    .font(.system(size: 13)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(18).glass(20, shadow: false)
    }
}

/// The big AirPods card: the buds and case drawn with their battery, the sound quality, what the model can do.
struct HeadphonesHero: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var info: HeadphoneInfo?
    var uid: String?
    var narrow = false
    var body: some View {
        let hs = c.headset
        let name = info?.name ?? uid.map(c.deviceName) ?? "Headphones"
        let airPods = info?.model != nil || (info?.name.localizedCaseInsensitiveContains("airpods") ?? false)
        HStack(alignment: .center, spacing: narrow ? 18 : 26) {
            if airPods {
                AirPodsArt(left: info?.left, right: info?.right, caseLevel: info?.caseLevel)
                    .frame(width: narrow ? 170 : 230, height: narrow ? 130 : 170)
            } else {
                ZStack {
                    ForEach(0..<3) { i in Circle().strokeBorder(p.sky.opacity(0.24 - Double(i) * 0.07), lineWidth: 1.5).frame(width: 70 + CGFloat(i) * 30) }
                    Circle().fill(RadialGradient(colors: [p.sky.opacity(0.25), .clear], center: .center, startRadius: 0, endRadius: 50)).frame(width: 100)
                    Glyph(.headset, size: 44, lineWidth: 1.6).foregroundStyle(p.sky)
                }
                .frame(width: narrow ? 150 : 200, height: 150)
            }
            VStack(alignment: .leading, spacing: 8) {
                Eyebrow(hs != nil ? "Your output now" : "Connected")
                Text(name).font(.system(size: 24, weight: .bold)).tracking(-0.4).foregroundStyle(p.ink).lineLimit(1).minimumScaleFactor(0.7)
                Text([info?.model?.name, info?.firmware.map { "firmware \($0)" }].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12.5)).foregroundStyle(p.ink3)
                HStack(spacing: 8) {
                    if let hs { QualityBadge(status: hs) }
                    if let inEar = info?.inEar { Pill { StatusDot(inEar ? p.green : p.ink3); Text(inEar ? "In your ears" : "Not in your ears") } }
                    if uid.map(c.isHeadphones) == true && c.settings.space.enabled { Pill { Glyph(.space, size: 13).foregroundStyle(p.teal); Text("Space on") } }
                }
                .padding(.top, 2)
                if narrow, let info, info.lowest != nil {
                    HStack(spacing: 14) {
                        BatteryRing(label: "Left", level: info.left, size: 50)
                        BatteryRing(label: "Right", level: info.right, size: 50)
                        if info.caseLevel != nil { BatteryRing(label: "Case", level: info.caseLevel, size: 50) }
                    }.padding(.top, 4)
                } else if let m = info?.model, !m.hasMotion {
                    Text("No motion sensors in these: head tracking in Space can use the Mac's camera instead.")
                        .font(.system(size: 12)).foregroundStyle(p.ink3)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if !narrow, let info, info.lowest != nil {
                HStack(spacing: 18) {
                    BatteryRing(label: "Left", level: info.left)
                    BatteryRing(label: "Right", level: info.right)
                    BatteryRing(label: "Case", level: info.caseLevel)
                }
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 20)
        .background(
            ZStack {
                RadialGradient(colors: [p.sky.opacity(p.isDark ? 0.22 : 0.14), .clear], center: UnitPoint(x: 0.12, y: 0.5), startRadius: 0, endRadius: 260)
            }.clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        )
        .glass(20, shadow: false)
    }
}

/// Two AirPods stems and the open case, drawn; each part tinted by its battery.
struct AirPodsArt: View {
    @Environment(\.palette) var p
    var left: Int?
    var right: Int?
    var caseLevel: Int?
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let body = p.isDark ? [Color(hex: 0xF4F6FA), Color(hex: 0xBAC2CF)] : [Color.white, Color(hex: 0xD9DFE8)]
            let edge = p.isDark ? Color.white.opacity(0.55) : Color(hex: 0xA9B3C2)
            // case
            let cw = w * 0.42, ch = h * 0.50
            let caseRect = CGRect(x: w * 0.54, y: h * 0.40, width: cw, height: ch)
            ctx.fill(Path(ellipseIn: CGRect(x: caseRect.minX - 6, y: caseRect.maxY - 6, width: cw + 12, height: 16)), with: .color(.black.opacity(p.isDark ? 0.45 : 0.12)))
            let lid = CGRect(x: caseRect.minX, y: caseRect.minY - ch * 0.42, width: cw, height: ch * 0.46)
            ctx.fill(Path(roundedRect: lid, cornerRadius: 18), with: .linearGradient(Gradient(colors: body), startPoint: CGPoint(x: lid.minX, y: lid.minY), endPoint: CGPoint(x: lid.maxX, y: lid.maxY)))
            ctx.stroke(Path(roundedRect: lid, cornerRadius: 18), with: .color(edge), lineWidth: 1)
            ctx.fill(Path(roundedRect: caseRect, cornerRadius: 20), with: .linearGradient(Gradient(colors: body), startPoint: CGPoint(x: caseRect.minX, y: caseRect.minY), endPoint: CGPoint(x: caseRect.maxX, y: caseRect.maxY)))
            ctx.stroke(Path(roundedRect: caseRect, cornerRadius: 20), with: .color(edge), lineWidth: 1)
            ctx.stroke(Path { $0.move(to: CGPoint(x: caseRect.minX + 4, y: caseRect.minY + 10)); $0.addLine(to: CGPoint(x: caseRect.maxX - 4, y: caseRect.minY + 10)) }, with: .color(edge.opacity(0.7)), lineWidth: 1)
            let led = CGPoint(x: caseRect.midX, y: caseRect.minY + ch * 0.45)
            let ledCol = levelColor(caseLevel)
            ctx.fill(Path(ellipseIn: CGRect(x: led.x - 9, y: led.y - 9, width: 18, height: 18)), with: .radialGradient(Gradient(colors: [ledCol.opacity(0.7), .clear]), center: led, startRadius: 0, endRadius: 9))
            ctx.fill(Path(ellipseIn: CGRect(x: led.x - 2.5, y: led.y - 2.5, width: 5, height: 5)), with: .color(ledCol))
            // buds
            func bud(_ x: CGFloat, _ mirror: Bool, _ level: Int?) {
                var g = ctx
                g.translateBy(x: x, y: h * 0.12)
                if mirror { g.scaleBy(x: -1, y: 1) }
                g.rotate(by: .degrees(6))
                let headR = CGRect(x: -22, y: 0, width: 44, height: 40)
                let stem = CGRect(x: 4, y: 28, width: 15, height: h * 0.55)
                g.fill(Path(roundedRect: stem, cornerRadius: 7.5), with: .linearGradient(Gradient(colors: body), startPoint: CGPoint(x: stem.minX, y: 0), endPoint: CGPoint(x: stem.maxX, y: 0)))
                g.stroke(Path(roundedRect: stem, cornerRadius: 7.5), with: .color(edge), lineWidth: 1)
                g.fill(Path(ellipseIn: headR), with: .linearGradient(Gradient(colors: body), startPoint: CGPoint(x: headR.minX, y: headR.minY), endPoint: CGPoint(x: headR.maxX, y: headR.maxY)))
                g.stroke(Path(ellipseIn: headR), with: .color(edge), lineWidth: 1)
                // the speaker mesh, seen from the side: a soft grey oval
                g.fill(Path(ellipseIn: CGRect(x: -19, y: 13, width: 10, height: 13)), with: .color((p.isDark ? Color(hex: 0x3A4458) : Color(hex: 0x94A3B8)).opacity(0.75)))
                // battery bar along the stem
                if let level {
                    let full = stem.height - 14
                    let bar = CGRect(x: stem.midX - 2, y: stem.maxY - 7 - full * CGFloat(level) / 100, width: 4, height: full * CGFloat(level) / 100)
                    g.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(levelColor(level)))
                }
            }
            bud(w * 0.11, false, left)
            bud(w * 0.37, true, right)
        }
    }
    func levelColor(_ l: Int?) -> Color { guard let l else { return p.ink3 }; return l <= 10 ? p.rose : l <= 20 ? p.amber : p.green }
}

/// Battery as a ring with the number in the middle (nil = not reported).
struct BatteryRing: View {
    @Environment(\.palette) var p
    var label: String
    var level: Int?
    var size: CGFloat = 62
    var body: some View {
        let col: Color = level.map { $0 <= 10 ? p.rose : $0 <= 20 ? p.amber : p.green } ?? p.ink3
        VStack(spacing: 7) {
            ZStack {
                Circle().stroke(p.track, lineWidth: 6)
                if let level {
                    Circle().trim(from: 0, to: CGFloat(level) / 100)
                        .stroke(AngularGradient(colors: [col.opacity(0.6), col], center: .center), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .shadow(color: col.opacity(0.5), radius: 5)
                }
                Text(level.map { "\($0)" } ?? "–").font(.system(size: 17, weight: .bold)).monospacedDigit().foregroundStyle(level == nil ? p.ink3 : p.ink)
            }
            .frame(width: size, height: size)
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(p.ink2)
        }
    }
}

/// "Hi-Fi · 48 kHz" (green) or "Call mode · 24 kHz" (amber).
struct QualityBadge: View {
    @Environment(\.palette) var p
    var status: HeadsetStatus
    var compact = false
    var body: some View {
        let col = status.callMode ? p.amber : p.green
        HStack(spacing: 6) {
            Image(systemName: status.callMode ? "phone.fill" : "waveform").font(.system(size: compact ? 10 : 11, weight: .bold))
            Text(status.qualityLabel).font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
        }
        .foregroundStyle(col)
        .padding(.horizontal, compact ? 9 : 11).padding(.vertical, compact ? 4 : 5)
        .background(Capsule(style: .circular).fill(col.opacity(p.isDark ? 0.14 : 0.11)))
        .overlay(Capsule(style: .circular).strokeBorder(col.opacity(0.4)))
        .fixedSize()
    }
}

/// Shown while an app holds the headset mic and Bluetooth dropped to call quality.
struct HiFiBanner: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var compact = false
    var body: some View {
        if let hs = c.headset, hs.callMode {
            let who = hs.micHolders.map(c.appName)
            let device = c.deviceName(hs.outputUID)
            HStack(alignment: compact ? .top : .center, spacing: 12) {
                IconTile(img: Image(systemName: "phone.fill"), col: p.amber)
                VStack(alignment: .leading, spacing: 3) {
                    richText(who.isEmpty ? "**\(device)** is in call mode: an app is using its microphone." : "**\(who.joined(separator: ", "))** is using the \(device) microphone.", ink: p.ink, ink2: p.ink, size: compact ? 12.5 : 13.5)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(c.shownHiFiAdvice ?? c.hiFiAdvice ?? (c.hiFiReplacementMic == nil
                        ? "So Bluetooth dropped to call quality (\(HeadsetStatus.rateLabel(hs.sampleRate))). There is no other mic to switch to: connect a USB mic or a webcam."
                        : "So Bluetooth dropped to call quality (\(HeadsetStatus.rateLabel(hs.sampleRate))). Music sounds flat until it switches back."))
                        .font(.system(size: compact ? 11.5 : 12.5)).foregroundStyle((c.shownHiFiAdvice ?? c.hiFiAdvice) != nil ? p.amber : p.ink2).fixedSize(horizontal: false, vertical: true)
                    if compact && c.hiFiReplacementMic != nil {
                        Button("Switch back to hi-fi") { c.switchBackToHiFi() }.buttonStyle(PrimaryCompact()).padding(.top, 4)
                    }
                }
                if !compact && c.hiFiReplacementMic != nil {
                    Spacer(minLength: 8)
                    Button("Switch back to hi-fi") { c.switchBackToHiFi() }.buttonStyle(PrimaryCompact())
                }
            }
            .padding(compact ? 12 : 14)
            .card(16, highlighted: true, tint: p.amber)
        }
    }
}

/// The guard: keep the default mic off a Bluetooth headset.
struct HiFiGuardCard: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    /// The Bluetooth headset whose mic the toggle is about ("AirPods" for any AirPods); nil = none connected.
    var bluetoothHeadsetName: String? {
        let uid = c.headset?.outputUID ?? c.outputDevices.first { HiFiGuard.isBluetooth($0) && c.isHeadphones($0.uid) }?.uid
        guard let uid else { return nil }
        let n = c.deviceName(uid)
        return n.lowercased().contains("airpods") ? "AirPods" : n
    }
    var body: some View {
        let g = c.settings.hiFiGuard
        let mic = c.hiFiReplacementMic
        let inputs = c.inputDevices.filter { $0.transport != .bluetooth && $0.transport != .bluetoothLE && $0.transport != .aggregate }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(img: Image(systemName: "shield.lefthalf.filled"), col: p.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hi-Fi Guard").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                    Text("Keeps Bluetooth headphones in full quality").font(.system(size: 12)).foregroundStyle(p.ink3)
                }
                Spacer()
                GradientToggle(isOn: Binding(get: { g.enabled }, set: { c.setHiFiGuard($0) }))
            }
            Text("When AirPods' own mic is used, Bluetooth falls to call quality for everything. Soundmap keeps the Mac's input on another microphone.")
                .font(.system(size: 12)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Glyph(.mic, size: 15).foregroundStyle(p.teal)
                    Text("The Mac's microphone:").font(.system(size: 12.5)).foregroundStyle(p.ink3)
                    Text((c.shownInputUID ?? c.inputUID).map(c.deviceName) ?? "none").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.ink)
                }
                // an app can pick the headset mic itself, whatever the Mac's input is: say so instead of contradicting the banner
                if let hs = c.headset, !hs.micHolders.isEmpty, hs.micUID != c.inputUID {
                    Text("\(hs.micHolders.map(c.appName).joined(separator: ", ")) picked the \(c.deviceName(hs.outputUID)) mic in its own settings.")
                        .font(.system(size: 11.5)).foregroundStyle(p.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("PREFERRED MICROPHONES").font(SMFont.eyebrow()).tracking(1.2).foregroundStyle(p.ink3)
                FlowChips(items: inputs.map { d in (d.uid, c.deviceName(d.uid), g.preferredMics.firstIndex(of: d.uid).map { $0 + 1 }, d.uid == mic?.uid) }) { uid in
                    var list = g.preferredMics
                    if let i = list.firstIndex(of: uid) { list.remove(at: i) } else { list.append(uid) }
                    c.setPreferredMics(list)
                }
                Text(g.preferredMics.isEmpty ? "None picked: the first microphone that isn't Bluetooth is used." : "Click to add or remove; the numbers are the order.")
                    .font(.system(size: 11.5)).foregroundStyle(p.ink3)
            }
            // only for a Bluetooth headset (a wired or USB headset's mic costs no quality) (L1)
            if let btName = bluetoothHeadsetName {
            Rectangle().fill(p.line).frame(height: 1)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Use the \(btName) mic on purpose").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1).minimumScaleFactor(0.8)
                    Text(g.allowHeadsetMic ? "On until they disconnect. Everything you hear is in call quality meanwhile."
                         : "For a call when no other mic is near. Sound drops to call quality while it's on.")
                        .font(.system(size: 12)).foregroundStyle(g.allowHeadsetMic ? p.amber : p.ink3).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                GradientToggle(isOn: Binding(get: { g.allowHeadsetMic }, set: { c.setAllowHeadsetMic($0) }))
            }
            .opacity(g.enabled ? 1 : 0.5)
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .card(18)
    }
}

/// Wrapping chips (mic choices).
struct FlowChips: View {
    @Environment(\.palette) var p
    var items: [(id: String, title: String, rank: Int?, current: Bool)]
    var tap: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(items, id: \.id) { it in
                Button { tap(it.id) } label: {
                    HStack(spacing: 5) {
                        if let r = it.rank {
                            Text("\(r)").font(.system(size: 10, weight: .bold)).foregroundStyle(p.isDark ? p.onAccent : .white)
                                .frame(width: 16, height: 16).background(Circle().fill(p.teal))
                        }
                        Text(it.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        if it.current { Circle().fill(p.green).frame(width: 6, height: 6) }
                    }
                    .foregroundStyle(it.rank != nil ? p.ink : p.ink2)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Capsule(style: .circular).fill(it.rank != nil ? p.teal.opacity(p.isDark ? 0.14 : 0.10) : (p.isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.8))))
                    .overlay(Capsule(style: .circular).strokeBorder(it.rank != nil ? p.teal.opacity(0.45) : p.line))
                }.buttonStyle(.plain)
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { y += row + spacing; x = 0; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height); widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}

/// Device EQ + even loudness for one output (also used on the Outputs page).
struct DeviceSoundCard: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var uid: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconTile(img: Image(systemName: "slider.vertical.3"), col: p.violet)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sound of \(c.deviceName(uid))").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                    Text("On top of each app's own EQ").font(.system(size: 12)).foregroundStyle(p.ink3)
                }
                Spacer()
            }
            DeviceSoundControls(c: c, uid: uid, curveHeight: 74)
            Rectangle().fill(p.line).frame(height: 1)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Low-battery alerts").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                    Text("A notification at 20 % and at 10 %, once each.").font(.system(size: 12)).foregroundStyle(p.ink3)
                }
                Spacer()
                GradientToggle(isOn: Binding(get: { c.settings.hiFiGuard.lowBatteryAlerts }, set: { c.settings.hiFiGuard.lowBatteryAlerts = $0 }))
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .card(18)
    }
}

/// Preset chips, the curve, and the loudness switch.
struct DeviceSoundControls: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var uid: String
    var curveHeight: CGFloat = 60
    var body: some View {
        let d = c.settings.device(uid)
        let eq = d.eq ?? DeviceEQ()
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(DeviceEQPreset.allCases.filter { $0 != .custom && ($0 != .airPods2 || c.isHeadphones(uid) || eq.preset == .airPods2) }, id: \.self) { pr in
                    let on = eq.preset == pr
                    Button { c.setDeviceEQ(uid, DeviceEQ(preset: pr)) } label: {
                        Text(pr.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(on ? (p.isDark ? Color.white : p.ink) : p.ink2)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Capsule(style: .circular).fill(on ? p.violet.opacity(p.isDark ? 0.25 : 0.14) : (p.isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.8))))
                            .overlay(Capsule(style: .circular).strokeBorder(on ? p.violet.opacity(0.55) : p.line))
                    }.buttonStyle(.plain)
                }
            }
            EQCurveView(gains: eq.gains, color: p.violet, filled: true, range: 6)
                .overlay(alignment: .topLeading) { Text("+6 dB").font(.system(size: 9.5, weight: .medium)).foregroundStyle(p.ink3).padding(5) }
                .overlay(alignment: .bottomLeading) { Text("−6").font(.system(size: 9.5, weight: .medium)).foregroundStyle(p.ink3).padding(5) }
                .overlay(alignment: .bottomTrailing) { Text("20 Hz … 20 kHz").font(.system(size: 9.5, weight: .medium)).foregroundStyle(p.ink3).padding(5) }
                .frame(height: curveHeight)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Even loudness").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
                    Text("Quiet and loud apps meet in the middle, slowly, without pumping.").font(.system(size: 12)).foregroundStyle(p.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                GradientToggle(isOn: Binding(get: { d.loudness ?? false }, set: { c.setDeviceLoudness(uid, $0) }))
            }
        }
    }
}

// MARK: - Panel: AirPods card

/// Compact headphones card in the menu-bar panel: battery, quality, and a Space switch.
struct AirPodsPanelCard: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var body: some View {
        if let card = c.cardHeadphones {
            let info = card.info
            let uid = card.outputUID
            let hs = c.headset
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 11) {
                    Glyph(.headset, size: 19).foregroundStyle(p.sky)
                        .frame(width: 36, height: 36)
                        .background(RoundedRectangle(cornerRadius: 10).fill(p.sky.opacity(p.isDark ? 0.14 : 0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.sky.opacity(0.3)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(info?.name ?? uid.map(c.deviceName) ?? "Headphones").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                        if let hs { QualityBadge(status: hs, compact: true) }
                        else { Text("Connected").font(.system(size: 11.5)).foregroundStyle(p.ink3) }
                    }
                    Spacer(minLength: 4)
                    if hs != nil {
                        Button { c.updateSpace { $0.enabled.toggle(); $0.compareOff = false } } label: {
                            HStack(spacing: 5) { Glyph(.space, size: 14); Text("Space").font(.system(size: 12.5, weight: .semibold)) }
                                .foregroundStyle(c.settings.space.enabled ? (p.isDark ? Color.white : p.ink) : p.ink2)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Capsule(style: .circular).fill(c.settings.space.enabled
                                    ? AnyShapeStyle(LinearGradient(colors: [p.teal.opacity(p.isDark ? 0.30 : 0.2), p.violet.opacity(p.isDark ? 0.25 : 0.15)], startPoint: .leading, endPoint: .trailing))
                                    : AnyShapeStyle(p.isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.8))))
                                .overlay(Capsule(style: .circular).strokeBorder(c.settings.space.enabled ? p.teal.opacity(0.55) : p.line))
                        }
                        .buttonStyle(.plain)
                        .help("Soundmap Space: surround sound on these headphones")
                    }
                }
                if let info, info.lowest != nil {
                    batteryMini(info).padding(.leading, 47)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .card(14)
            .contentShape(Rectangle())
            .onTapGesture { actions.openStudio(.headphones) }
        }
    }

    func batteryMini(_ i: HeadphoneInfo) -> some View {
        HStack(spacing: 14) {
            part("Left", i.left)
            part("Right", i.right)
            part("Case", i.caseLevel)
            Spacer(minLength: 0)
        }
    }
}

extension AirPodsPanelCard {
    @ViewBuilder func part(_ name: String, _ level: Int?) -> some View {
        if let l = level {
            HStack(spacing: 5) {
                Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(p.ink3).fixedSize()
                BatteryPip(level: l)
                Text("\(l) %").font(.system(size: 11.5, weight: .semibold)).monospacedDigit().fixedSize()
                    .foregroundStyle(l <= 20 ? (l <= 10 ? p.rose : p.amber) : p.ink2)
            }
        }
    }
}

struct BatteryPip: View {
    @Environment(\.palette) var p
    var level: Int
    var body: some View {
        let col = level <= 10 ? p.rose : level <= 20 ? p.amber : p.green
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).strokeBorder(p.ink3.opacity(0.7), lineWidth: 1).frame(width: 17, height: 9)
            RoundedRectangle(cornerRadius: 1).fill(col).frame(width: max(1.5, 13 * CGFloat(level) / 100), height: 5).padding(.leading, 2)
        }
    }
}
