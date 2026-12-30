import SoundmapCore
import SwiftUI

// MARK: - Space page (SPEC v2 V2–V5)

struct SpacePage: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    @State private var trackingSheet = false

    var s: SpaceSettings { c.settings.space }

    var body: some View {
        GeometryReader { g in page(narrow: g.size.width < 900) }
            .sheet(isPresented: $trackingSheet) { HeadTrackingSheet(c: c) { trackingSheet = false }.themed() }
    }

    func page(narrow: Bool) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                PageHeader("Soundmap Space", subtitle: "Surround sound for every app, made for your headphones.") {
                    HStack(spacing: 14) {
                        if s.enabled {
                            Segmented(items: ["Space", "Stereo"], selection: Binding(get: { s.compareOff ? 1 : 0 }, set: { v in c.updateSpace { $0.compareOff = v == 1 } }))
                                .help("Compare with plain stereo for a moment (nothing else changes)")
                        }
                        HStack(spacing: 10) {
                            Text(s.enabled ? "On" : "Off").font(.system(size: 13, weight: .semibold)).foregroundStyle(s.enabled ? p.ink : p.ink3)
                            GradientToggle(isOn: Binding(get: { s.enabled }, set: { v in c.updateSpace { $0.enabled = v; if !v { $0.compareOff = false } } }))
                        }
                    }
                }
                if c.headset?.callMode == true { HiFiBanner(c: c) }
                if narrow {
                    fieldCard
                    HStack(alignment: .top, spacing: 22) { controlsA; controlsB }
                        .padding(18).card(20).opacity(s.enabled ? 1 : 0.55)
                    EarProfileCard(c: c)
                    HeadTrackingCard(c: c) { trackingSheet = true }
                } else {
                    HStack(alignment: .top, spacing: 16) {
                        fieldCard.frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 14) { controlsA; controlsB }
                            .padding(18).frame(width: 360, height: 420, alignment: .top).card(20).opacity(s.enabled ? 1 : 0.55)
                    }
                    HStack(alignment: .top, spacing: 16) {
                        EarProfileCard(c: c).frame(maxWidth: .infinity)
                        HeadTrackingCard(c: c) { trackingSheet = true }.frame(maxWidth: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                appsSection
            }
            .padding(.horizontal, 28).padding(.vertical, 22)
        }
    }

    // the listener's head in the sound field
    var fieldCard: some View {
        let apps = c.spaceApps
        let main = c.mainOutputUID.flatMap { u in c.headphoneOutputs.first { $0.uid == u } }
        let hp = c.headset.flatMap { hs in c.headphoneOutputs.first { $0.uid == hs.outputUID } } ?? main ?? c.headphoneOutputs.first
        let live = s.enabled && !s.compareOff
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Eyebrow(live ? "Playing in Space" : s.enabled ? "Plain stereo (comparing)" : "Space is off")
                    if live && !apps.isEmpty {
                        Text(apps.map(\.name).prefix(3).joined(separator: ", ") + (apps.count > 3 ? " +\(apps.count - 3)" : ""))
                            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(p.ink2).lineLimit(1)
                    }
                }
                Spacer()
                if live && !apps.isEmpty {
                    HStack(spacing: -6) {
                        ForEach(apps.prefix(5)) { a in LiveAppIcon(c, bundleID: a.bundleID, pids: a.pids, size: 26, muted: a.muted) }
                    }
                }
            }
            .padding(.horizontal, 18).padding(.top, 16)
            ZStack {
                SoundFieldView(layout: s.layout, width: s.width, strength: s.strength, room: s.room, yaw: c.headTracking.yaw,
                               active: live, tracking: c.headTracking.source != .none)
                    .opacity(s.enabled ? 1 : 0.4)
                if !s.enabled {
                    VStack(spacing: 10) {
                        Button { c.updateSpace { $0.enabled = true } } label: {
                            HStack(spacing: 8) { Glyph(.space, size: 16); Text("Turn on Soundmap Space") }
                        }.buttonStyle(PrimaryButtonStyle())
                        Text("Every app on your headphones plays as if from speakers around you.")
                            .font(.system(size: 12.5)).foregroundStyle(p.ink2)
                    }
                    .padding(.horizontal, 22).padding(.vertical, 16)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(p.isDark ? Color(hex: 0x0E131D, alpha: 0.88) : Color.white.opacity(0.92))
                        .shadow(color: p.shadow.opacity(0.5), radius: 20, y: 10))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(p.line2))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 6)
            HStack(spacing: 8) {
                if let hp {
                    Pill { Glyph(.headset, size: 13).foregroundStyle(p.sky); Text(c.deviceName(hp.uid)) }
                    if let hs = c.headset, hs.outputUID == hp.uid { QualityBadge(status: hs, compact: true) }
                } else {
                    Pill { Glyph(.headset, size: 13).foregroundStyle(p.ink3); Text("Connect headphones to hear Space") }
                }
                Spacer()
                if c.headTracking.source != .none {
                    Pill {
                        StatusDot(c.headTracking.source == .camera && !c.headTracking.faceSeen ? p.amber : p.green)
                        Text(c.headTracking.source == .camera ? (c.headTracking.faceSeen ? "Following your head" : "Looking for your face") : "Head tracking by headphones")
                    }
                    if c.headTracking.source == .camera {
                        Button("Re-centre") { actions.recentreHead() }.buttonStyle(GlassButtonStyle(compact: true))
                    }
                } else if c.settings.space.headTracking, let short = c.headTracking.problemShort {
                    Pill { StatusDot(p.amber); Text(short) }
                }
            }
            .padding(.horizontal, 14).padding(.bottom, 14)
        }
        .frame(height: 420)
        .glass(20, shadow: false)
    }

    var controlsA: some View {
        VStack(alignment: .leading, spacing: 14) {
            control("Strength", value: "\(Safe.int((s.strength * 100).rounded()))%") {
                GradientSlider(value: Binding(get: { s.strength }, set: { v in c.updateSpace { $0.strength = v } }), thumb: 16)
            }
            control("Width", value: s.width < 0.8 ? "Narrow" : s.width > 1.2 ? "Wide" : "Natural") {
                GradientSlider(value: Binding(get: { s.width / 1.5 }, set: { v in c.updateSpace { $0.width = v * 1.5 } }), thumb: 16)
            }
            VStack(alignment: .leading, spacing: 8) {
                label("Speakers around you", value: s.layout == .surround714 ? "12 virtual" : "6 virtual")
                Segmented(items: ["5.1", "7.1.4 with height"], selection: Binding(get: { s.layout == .surround51 ? 0 : 1 }, set: { v in c.updateSpace { $0.layout = v == 0 ? .surround51 : .surround714 } }))
            }
        }
    }

    var controlsB: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                label("Room", value: nil)
                HStack(spacing: 8) {
                    ForEach(RoomPreset.allCases, id: \.self) { r in RoomTile(room: r, on: s.room == r) { c.updateSpace { $0.room = r } } }
                }
            }
            Rectangle().fill(p.line).frame(height: 1)
            VStack(alignment: .leading, spacing: 8) {
                label("On speakers", value: nil)
                HStack(spacing: 10) {
                    Segmented(items: ["Bypass", "Wide"], selection: Binding(get: { s.speakers == .wide ? 1 : 0 }, set: { v in c.updateSpace { $0.speakers = v == 1 ? .wide : .bypass } }))
                    Text(s.speakers == .wide ? "A gentle wider stereo" : "Untouched stereo").font(.system(size: 12)).foregroundStyle(p.ink3)
                }
                Text("Space itself only plays on headphones.").font(.system(size: 12)).foregroundStyle(p.ink3)
            }
        }
    }

    func label(_ t: String, value: String?) -> some View {
        HStack {
            Text(t).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink)
            Spacer()
            if let value { Text(value).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(p.ink3) }
        }
    }
    func control<V: View>(_ t: String, value: String, @ViewBuilder _ v: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 8) { label(t, value: value); v() }
    }

    // per-app choice, as tiles
    var appsSection: some View {
        let rows = c.playingApps
        return VStack(alignment: .leading, spacing: 10) {
            Eyebrow("Apps", trailing: "Space follows each app to its headphones")
            if rows.isEmpty {
                Text("Apps show up here when they play.").font(.system(size: 13)).foregroundStyle(p.ink3)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 10)], spacing: 10) {
                    ForEach(rows) { a in SpaceAppTile(c: c, row: a) }
                }
            }
        }
    }
}

struct RoomTile: View {
    @Environment(\.palette) var p
    var room: RoomPreset
    var on: Bool
    var action: () -> Void
    var symbol: String {
        switch room { case .off: return "circle.slash"; case .studio: return "waveform"; case .livingRoom: return "sofa"; case .cinema: return "film" }
    }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                Text(room.label).font(.system(size: 11.5, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(on ? (p.isDark ? Color.white : p.ink) : p.ink2)
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(on ? AnyShapeStyle(LinearGradient(colors: [p.violet.opacity(p.isDark ? 0.28 : 0.16), p.sky.opacity(p.isDark ? 0.16 : 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                      : AnyShapeStyle(p.isDark ? Color.white.opacity(0.04) : Color.white.opacity(0.7))))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(on ? p.violet.opacity(0.55) : p.line))
        }
        .buttonStyle(.plain)
    }
}

struct SpaceAppTile: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var row: AppRow
    var body: some View {
        let app = c.settings.app(row.bundleID)
        let on = app.space.map { $0 == .on } ?? c.settings.space.enabled
        let modes = row.outputs.map { c.router.outputMode(row.bundleID, $0) }
        // the label always agrees with the switch: on but not rendering says why (L1)
        let state: (String, Color) = modes.contains(.binaural) ? ("in Space", p.teal)
            : modes.contains(.surround51) ? ("5.1 upmix", p.violet)
            : modes.contains(.wide) ? ("Wide", p.sky)
            : on ? (!row.playing ? "on · waits for sound" : "on · not on headphones", p.ink3)
            : ("plain stereo", p.ink3)
        HStack(spacing: 10) {
            LiveAppIcon(c, bundleID: row.bundleID, pids: row.pids, size: 34, muted: row.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(state.1).frame(width: 6, height: 6)
                    Text(state.0 + (app.room.map { " · \($0.label)" } ?? "")).font(.system(size: 11.5)).foregroundStyle(p.ink3)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            Menu {
                Picker("Room", selection: Binding(get: { app.room }, set: { c.setAppRoom(row.bundleID, $0) })) {
                    Text("Room: as everywhere").tag(RoomPreset?.none)
                    ForEach(RoomPreset.allCases, id: \.self) { Text($0.label).tag(RoomPreset?.some($0)) }
                }
            } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .semibold)).foregroundStyle(p.ink3)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            GradientToggle(isOn: Binding(get: { on }, set: { v in c.setAppSpace(row.bundleID, v == c.settings.space.enabled ? nil : (v ? .on : .off)) }))
                .scaleEffect(0.85)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .card(14, highlighted: modes.contains(.binaural))
    }
}

// MARK: - The sound field picture

/// Top view: the listener's head in the middle, the virtual speakers around it (heights on an inner ring), the room
/// as a faint outline. The head turns with head tracking; the speakers stay put, as they would in a real room.
struct SoundFieldView: View {
    @Environment(\.palette) var p
    var layout: BedLayout
    var width: Double
    var strength: Double
    var room: RoomPreset
    var yaw: Double
    var active: Bool
    var tracking: Bool

    struct Spot { var name: String; var az: Double; var height: Bool; var kind: Int }   // kind 0 front, 1 surround, 2 height, 3 LFE

    var spots: [Spot] {
        let w = 30 * max(0.4, width)
        var s = [Spot(name: "L", az: -w, height: false, kind: 0), Spot(name: "C", az: 0, height: false, kind: 0), Spot(name: "R", az: w, height: false, kind: 0),
                 Spot(name: layout == .surround51 ? "Ls" : "Lss", az: layout == .surround51 ? -110 : -95, height: false, kind: 1),
                 Spot(name: layout == .surround51 ? "Rs" : "Rss", az: layout == .surround51 ? 110 : 95, height: false, kind: 1)]
        if layout == .surround714 {
            s += [Spot(name: "Lrs", az: -150, height: false, kind: 1), Spot(name: "Rrs", az: 150, height: false, kind: 1),
                  Spot(name: "Ltf", az: -45, height: true, kind: 2), Spot(name: "Rtf", az: 45, height: true, kind: 2),
                  Spot(name: "Ltr", az: -135, height: true, kind: 2), Spot(name: "Rtr", az: 135, height: true, kind: 2)]
        }
        return s
    }

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2 + 4
            let R = min(size.width * 0.36, size.height * 0.38)
            let glowA = active ? 0.35 + 0.65 * strength : 0.18
            // floor rings
            for (i, f) in [1.0, 0.72, 0.44].enumerated() {
                let rr = R * f
                ctx.stroke(Path(ellipseIn: CGRect(x: cx - rr, y: cy - rr, width: rr * 2, height: rr * 2)),
                           with: .color(p.ink.opacity(p.isDark ? 0.07 - Double(i) * 0.015 : 0.08 - Double(i) * 0.015)), lineWidth: 1)
            }
            // the room
            if room != .off {
                let k: Double = room == .studio ? 1.12 : room == .livingRoom ? 1.28 : 1.42
                let rw = min(size.width - 40, R * 2 * k * 1.3), rh = min(size.height - 4, R * 2 * k + 40)
                let rect = CGRect(x: cx - rw / 2, y: cy - rh / 2, width: rw, height: rh)
                ctx.stroke(Path(roundedRect: rect, cornerRadius: room == .cinema ? 10 : 22), with: .color(p.violet.opacity(active ? 0.45 : 0.2)),
                           style: StrokeStyle(lineWidth: 1.2, dash: [5, 5]))
                ctx.draw(Text(room.label.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(1.2).foregroundColor(p.violet.opacity(0.8)),
                         at: CGPoint(x: rect.maxX - 12, y: rect.minY + 12), anchor: .topTrailing)
            }
            // sound reaching the head
            if active {
                for s in spots where s.kind != 3 {
                    let a = (s.az - 90) * .pi / 180
                    let r = s.height ? R * 0.58 : R
                    let pt = CGPoint(x: cx + cos(a) * r, y: cy + sin(a) * r)
                    var path = Path(); path.move(to: pt); path.addLine(to: CGPoint(x: cx, y: cy))
                    ctx.stroke(path, with: .linearGradient(Gradient(colors: [color(s).opacity(0.35 * glowA), color(s).opacity(0)]), startPoint: pt, endPoint: CGPoint(x: cx, y: cy)), lineWidth: s.height ? 1 : 1.6)
                    for j in 1...2 {
                        let d = 0.30 * Double(j)
                        let q = CGPoint(x: pt.x + (cx - pt.x) * d, y: pt.y + (cy - pt.y) * d)
                        var arc = Path()
                        arc.addArc(center: pt, radius: hypot(q.x - pt.x, q.y - pt.y), startAngle: .radians(atan2(cy - pt.y, cx - pt.x) - 0.35),
                                   endAngle: .radians(atan2(cy - pt.y, cx - pt.x) + 0.35), clockwise: false)
                        ctx.stroke(arc, with: .color(color(s).opacity((0.45 - 0.15 * Double(j)) * glowA)), lineWidth: 1.4)
                    }
                }
            }
            // head glow
            let hg = R * 0.5
            ctx.fill(Path(ellipseIn: CGRect(x: cx - hg, y: cy - hg, width: hg * 2, height: hg * 2)),
                     with: .radialGradient(Gradient(colors: [p.teal.opacity(active ? 0.28 : 0.10), .clear]), center: CGPoint(x: cx, y: cy), startRadius: 0, endRadius: hg))
            // speakers
            for s in spots {
                let a = (s.az - 90) * .pi / 180
                let r = s.height ? R * 0.58 : R
                let pt = CGPoint(x: cx + cos(a) * r, y: cy + sin(a) * r)
                let d: CGFloat = s.height ? 15 : 22
                let col = color(s)
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - d, y: pt.y - d, width: d * 2, height: d * 2)),
                         with: .radialGradient(Gradient(colors: [col.opacity(0.45 * glowA), .clear]), center: pt, startRadius: 0, endRadius: d))
                let b: CGFloat = s.height ? 6 : 8
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - b, y: pt.y - b, width: b * 2, height: b * 2)),
                         with: .linearGradient(Gradient(colors: [col.opacity(active ? 1 : 0.45), col.opacity(active ? 0.7 : 0.3)]), startPoint: CGPoint(x: pt.x, y: pt.y - b), endPoint: CGPoint(x: pt.x, y: pt.y + b)))
                ctx.stroke(Path(ellipseIn: CGRect(x: pt.x - b, y: pt.y - b, width: b * 2, height: b * 2)), with: .color(.white.opacity(p.isDark ? 0.35 : 0.8)), lineWidth: 1)
                let lp = CGPoint(x: cx + cos(a) * (r + (s.height ? -20 : 22)), y: cy + sin(a) * (r + (s.height ? -20 : 22)))
                ctx.draw(Text(s.name).font(.system(size: s.height ? 9.5 : 10.5, weight: .semibold)).foregroundColor(s.height ? p.violet : p.ink2), at: lp)
            }
            // LFE: a soft pulse under the listener
            ctx.draw(Text("LFE").font(.system(size: 9, weight: .bold)).tracking(1).foregroundColor(p.ink3), at: CGPoint(x: cx, y: cy + max(R * 0.30, 54)))
            // the head (turns with head tracking)
            var head = ctx
            head.translateBy(x: cx, y: cy)
            head.rotate(by: .degrees(yaw))
            let hw: CGFloat = 26, hh: CGFloat = 31
            let ears = [CGRect(x: -hw - 5, y: -7, width: 9, height: 16), CGRect(x: hw - 4, y: -7, width: 9, height: 16)]
            for e in ears { head.fill(Path(roundedRect: e, cornerRadius: 4.5), with: .color(p.isDark ? Color(hex: 0x8B95A8) : Color(hex: 0xAAB4C4))) }
            let skull = Path(ellipseIn: CGRect(x: -hw, y: -hh, width: hw * 2, height: hh * 2))
            head.fill(skull, with: .linearGradient(Gradient(colors: p.isDark ? [Color(hex: 0xE8EDF5), Color(hex: 0x9AA5B8)] : [.white, Color(hex: 0xCBD3E1)]),
                                                  startPoint: CGPoint(x: 0, y: -hh), endPoint: CGPoint(x: 0, y: hh)))
            head.stroke(skull, with: .color(p.isDark ? .white.opacity(0.4) : Color(hex: 0x94A3B8)), lineWidth: 1)
            var nose = Path(); nose.move(to: CGPoint(x: -6, y: -hh + 2)); nose.addLine(to: CGPoint(x: 0, y: -hh - 8)); nose.addLine(to: CGPoint(x: 6, y: -hh + 2)); nose.closeSubpath()
            head.fill(nose, with: .color(p.isDark ? Color(hex: 0xD5DCE7) : Color(hex: 0xE2E8F0)))
            head.stroke(nose, with: .color(p.isDark ? .white.opacity(0.4) : Color(hex: 0x94A3B8)), lineWidth: 1)
            // headphone band
            var band = Path(); band.addArc(center: .zero, radius: hw + 1, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
            head.stroke(band, with: .color(p.sky.opacity(0.0)), lineWidth: 0)
            for e in ears { head.fill(Path(roundedRect: e.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 5), with: .color(p.sky.opacity(active ? 0.9 : 0.4))) }
            if tracking {
                var arrow = Path(); arrow.addArc(center: .zero, radius: hh + 16, startAngle: .degrees(-120), endAngle: .degrees(-60), clockwise: false)
                head.stroke(arrow, with: .color(p.green.opacity(0.8)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
    }

    func color(_ s: Spot) -> Color { s.kind == 0 ? p.teal : s.kind == 1 ? p.sky : p.violet }
}

// MARK: - Ear profile + head tracking cards

struct EarProfileCard: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var body: some View {
        let used = c.spatial.personalizedHRTF
        let mode = c.settings.space.earProfile
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                iconTile(Image(systemName: "ear"), p.violet)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Personal ear profile").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                    HStack(spacing: 6) {
                        StatusDot(used == true ? p.green : p.ink3)
                        Text(used == true ? "In use: your iPhone ear scan" : used == false ? "Not in use: standard ears" : "Shown when Space is playing")
                            .font(.system(size: 12)).foregroundStyle(p.ink2)
                    }
                }
                Spacer()
                Segmented(items: EarProfileMode.allCases.map(\.label), selection: Binding(
                    get: { EarProfileMode.allCases.firstIndex(of: mode) ?? 0 },
                    set: { i in c.updateSpace { $0.earProfile = EarProfileMode.allCases[i] } }))
            }
            Text(used == true ? "macOS shapes Space for your own ears."
                 : "Make one on iPhone (Face ID camera): Settings › your AirPods › Personalized Spatial Audio. It reaches this Mac through iCloud on the same Apple Account. macOS decides whether to use it; Soundmap only shows what it says.")
                .font(.system(size: 12)).foregroundStyle(p.ink3).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .card(18)
    }
}

struct HeadTrackingCard: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var openSheet: () -> Void
    var body: some View {
        let h = c.headTracking
        let s = c.settings.space
        let status: (String, Color) = {
            if !s.headTracking { return ("Off", p.ink3) }
            switch h.source {
            case .headphones: return ("By the headphones' motion sensors", p.green)
            case .camera: return h.faceSeen ? ("Camera on · following your head", p.green) : ("Camera on · no face seen", p.amber)
            case .none:
                if let short = h.problemShort { return (short, p.amber) }
                return c.headphoneMotion ? ("Waiting for Space to play", p.ink3)
                : s.cameraAllowed ? ("Starts when Space plays", p.ink3) : ("Needs the camera (these headphones have no motion sensors)", p.amber)
            }
        }()
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                iconTile(Image(systemName: h.source == .camera ? "web.camera.fill" : "rotate.3d"), p.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Head tracking").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                    HStack(spacing: 6) { StatusDot(status.1); Text(status.0).font(.system(size: 12)).foregroundStyle(p.ink2).lineLimit(1) }
                }
                Spacer()
                GradientToggle(isOn: Binding(get: { s.headTracking }, set: { v in c.updateSpace { $0.headTracking = v }; if v && !c.headphoneMotion && !s.cameraAllowed { openSheet() } }))
            }
            Text("Turn your head and the sound stays where it is, like real speakers.")
                .font(.system(size: 12)).foregroundStyle(p.ink3).fixedSize(horizontal: false, vertical: true)
            if let problem = h.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(p.amber).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Camera and privacy…", action: openSheet).buttonStyle(GlassButtonStyle(compact: true))
                if h.source == .camera { Button("Re-centre") { actions.recentreHead() }.buttonStyle(GlassButtonStyle(compact: true)) }
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .card(18, highlighted: h.source != .none)
    }
}

func iconTile(_ img: Image, _ col: Color) -> some View {
    IconTile(img: img, col: col)
}
struct IconTile: View {
    @Environment(\.palette) var p
    var img: Image
    var col: Color
    var body: some View {
        img.font(.system(size: 16, weight: .semibold)).foregroundStyle(col)
            .frame(width: 38, height: 38)
            .background(RoundedRectangle(cornerRadius: 11).fill(col.opacity(p.isDark ? 0.14 : 0.10)))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(col.opacity(0.3)))
    }
}

/// Head tracking: what it uses, the camera opt-in in plain words, re-centre.
struct HeadTrackingSheet: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var done: () -> Void
    var body: some View {
        let s = c.settings.space
        let h = c.headTracking
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 18) {
                ZStack {
                    Circle().fill(RadialGradient(colors: [p.teal.opacity(0.25), .clear], center: .center, startRadius: 0, endRadius: 70))
                    // wide enough for the 7.1.4 side labels (Lss / Rss), which were cut off at 196
                    SoundFieldView(layout: s.layout, width: 1, strength: 1, room: .off, yaw: h.source == .none ? 18 : h.yaw, active: true, tracking: true)
                        .frame(width: 236, height: 200)
                }
                .frame(width: 236, height: 200)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Head tracking").font(.system(size: 20, weight: .bold)).foregroundStyle(p.ink)
                    Text("Turn your head and Space stays put: the singer stays in front of your screen, not in front of your nose.")
                        .font(.system(size: 13)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Pill { StatusDot(c.headphoneMotion ? p.green : p.ink3); Text(c.headphoneMotion ? "Headphones with motion sensors: used first" : "These headphones have no motion sensors") }
                    }.padding(.top, 4)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Use the Mac's camera").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink)
                        Text("Only when head tracking is on, Space is playing and the headphones can't track by themselves.")
                            .font(.system(size: 12)).foregroundStyle(p.ink3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    GradientToggle(isOn: Binding(get: { s.cameraAllowed }, set: { v in c.updateSpace { $0.cameraAllowed = v; if v { $0.headTracking = true } } }))
                }
                VStack(alignment: .leading, spacing: 7) {
                    promise("video", "The green camera light is on whenever it runs; macOS shows it in the menu bar too.")
                    promise("lock.shield", "Frames are read on this Mac to find which way your face points, then thrown away. Nothing is saved or sent.")
                    promise("pause.circle", "No face for a second: the sound glides back to the front and waits. Space off: the camera stops.")
                    promise("scope", "Looked at another screen for 6 seconds? That becomes the front. Re-centre any time.")
                }
            }
            .padding(14)
            .card(14)
            HStack {
                if h.source == .camera {
                    Pill { StatusDot(h.faceSeen ? p.green : p.amber); Text(h.faceSeen ? String(format: "Face seen · turned %+.0f°", h.yaw) : "Camera on · no face seen") }
                    Button("Re-centre") { actions.recentreHead() }.buttonStyle(GlassButtonStyle(compact: true))
                }
                if let short = h.problemShort, s.headTracking {
                    Pill { StatusDot(p.amber); Text(short) }
                }
                if h.permissionDenied {
                    Button("Open Camera settings") { actions.openSystemSettings(.camera) }.buttonStyle(GlassButtonStyle(compact: true))
                }
                Spacer()
                Button("Done", action: done).buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(AuroraBackground(intensity: 0.6))
    }
    func promise(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(p.teal).frame(width: 18)
            Text(text).font(.system(size: 12.5)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }
}
