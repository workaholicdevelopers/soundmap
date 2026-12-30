import SoundmapCore
import SwiftUI
import UniformTypeIdentifiers

/// Screen 3 — Desk Map: the real screens, where each app plays, drag to route, sound follows window.
struct DeskMapPage: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    /// Small windows: the side panel ("where each app plays" + "what just happened") opens over the map.
    @State var sideOpen = false
    var body: some View {
        GeometryReader { g in
            let wide = g.size.width >= 900
            HStack(spacing: 18) {
                DeskMapCanvas(c: c, sideToggle: wide ? nil : Binding(get: { sideOpen }, set: { v in withAnimation(.easeOut(duration: 0.2)) { sideOpen = v } }))
                if wide { DeskMapSide(c: c).frame(width: g.size.width >= 1080 ? 340 : 290) }
            }
            .padding(20)
            .overlay(alignment: .trailing) {
                if !wide && sideOpen {
                    DeskMapSide(c: c, onClose: { withAnimation(.easeOut(duration: 0.2)) { sideOpen = false } })
                        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(p.bg))
                        .frame(width: min(320, g.size.width - 80))
                        .shadow(color: .black.opacity(p.isDark ? 0.55 : 0.18), radius: 30, x: -6, y: 10)
                        .padding(.vertical, 20).padding(.trailing, 20)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
    }
}

struct DeskMapCanvas: View {
    @Environment(\.palette) var p
    @Environment(\.liveAnimations) var liveAnimations
    var c: SoundmapController
    /// Set on small windows: a History button in the header opens the side panel over the map.
    var sideToggle: Binding<Bool>? = nil
    @State private var hoverTarget: String?

    struct Placed { var display: DisplayInfo; var rect: CGRect }
    struct Chip { var uid: String; var name: String; var kind: DeviceKind; var center: CGPoint; var labelWidth: CGFloat = 140 }

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let orbRows = floatingOrbRows(width: size.width)
            let mapRect = Self.mapRect(size: size, chipRows: chipRows(width: size.width), orbRows: orbRows)
            let placed = layout(in: mapRect)
            let chips = chipLayout(size: size, placed: placed, orbRows: orbRows)
            let orbs = orbLayout(placed: placed, chips: chips, mapWidth: size.width)
            ZStack(alignment: .topLeading) {
                // backdrop
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LinearGradient(colors: p.isDark ? [Color(hex: 0x0C101A, alpha: 0.8), Color(hex: 0x080A10, alpha: 0.92)] : [Color.white.opacity(0.75), Color(hex: 0xEEF2F8, alpha: 0.85)], startPoint: .top, endPoint: .bottom))
                RadialGradient(colors: [p.sky.opacity(p.isDark ? 0.12 : 0.10), .clear], center: .top, startRadius: 0, endRadius: size.width * 0.6)
                GridBackdrop().clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                // lines app -> device chip. Live: Core Animation moves the dashes in the window server, so the
                // app spends no CPU per frame (a SwiftUI TimelineView redrawing this canvas cost ~8 % CPU).
                // Offscreen renders (screenshots) can't capture CA layers and draw the same lines statically.
                let lines = orbs.flatMap { o in o.targets.map { FlowLine(from: o.center, to: $0, color: NSColor(o.color).withAlphaComponent(0.75)) } }
                Group {
                    if liveAnimations {
                        FlowLines(lines: lines)
                    } else {
                        Canvas { ctx, _ in
                            for l in lines { ctx.stroke(Path(l.path), with: .color(Color(nsColor: l.color)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 5])) }
                        }
                    }
                }
                .allowsHitTesting(false)

                ForEach(placed, id: \.display.id) { pl in screen(pl, orbs: orbs, above: captionAbove(pl, placed)) }
                ForEach(chips, id: \.uid) { ch in chip(ch) }
                ForEach(orbs, id: \.bundleID) { o in orb(o) }

                // header
                HStack {
                    Text("Desk Map").font(.system(size: 22, weight: .bold)).tracking(-0.4).foregroundStyle(p.ink)
                    Spacer()
                    if let sideToggle {
                        Button { sideToggle.wrappedValue.toggle() } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath").font(.system(size: 12.5, weight: .semibold))
                                Text("History").font(.system(size: 13.5, weight: .medium))
                            }
                            .foregroundStyle(sideToggle.wrappedValue ? p.teal : p.ink2)
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(Capsule(style: .circular).fill(sideToggle.wrappedValue ? p.teal.opacity(0.14) : (p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9))))
                            .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(sideToggle.wrappedValue ? p.teal.opacity(0.5) : p.line))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Where each app plays, and what just happened")
                        .padding(.trailing, 8)
                    }
                    HStack(spacing: 10) {
                        Text("Sound follows window").font(.system(size: 13.5)).foregroundStyle(p.ink2)
                        GradientToggle(isOn: Binding(get: { c.settings.followWindow }, set: { c.setFollowWindow($0) }))
                    }
                    .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
                    .background(Capsule(style: .circular).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
                    .overlay(Capsule(style: .circular).inset(by: 0.5).stroke(p.line))
                }
                .padding(.horizontal, 24).padding(.top, 20)

                // legend
                ViewThatFits(in: .horizontal) {
                    legend(full: true)
                    legend(full: false)
                    legend(full: false, short: true)
                }
                .frame(width: size.width - 48, alignment: .leading)
                .font(.system(size: 11.5)).foregroundStyle(p.ink3)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(.bottom, 18)
            }
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(p.line2))
            // One drop zone for the whole map; the point decides the target. (Per-view drop zones were attached
            // after .position, which makes each view as big as the map, so every drop went to the last chip.)
            .onDrop(of: [.utf8PlainText, .plainText], delegate: DeskDropDelegate(
                map: dropMap(chips: chips, placed: placed), hover: $hoverTarget,
                perform: { bundleID, target in
                    switch target {
                    case .chip(let uid): c.setOutputs(bundleID, [uid])
                    case .screen(let id): c.moveApp(bundleID, toDisplay: id)
                    }
                }))
        }
    }

    func dropMap(chips: [Chip], placed: [Placed]) -> DeskDropMap {
        DeskDropMap(chips: chips.map { ch in (ch.uid, CGRect(x: ch.center.x - chipHalfWidth(ch), y: ch.center.y - 17, width: chipHalfWidth(ch) * 2, height: 34)) },
                    screens: placed.map { ($0.display.id, $0.rect) })
    }

    func legend(full: Bool, short: Bool = false) -> some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) { RoundedRectangle(cornerRadius: 3).strokeBorder(p.teal, lineWidth: 2).frame(width: 12, height: 12); Text("playing now") }
            HStack(spacing: 6) {
                Path { $0.move(to: CGPoint(x: 0, y: 4)); $0.addLine(to: CGPoint(x: 20, y: 4)) }
                    .stroke(p.sky, style: StrokeStyle(lineWidth: 2, dash: [3, 4])).frame(width: 20, height: 8)
                Text(short ? "sound goes to" : "sound to a speaker or headset")
            }
            if !short { Text("drag an app to move its sound") }
            if full { Text("layout from macOS Display settings") }
        }
        .lineLimit(1)
        .fixedSize()
    }

    // MARK: layout

    /// Real arrangement from macOS, opened up a little so every screen gets a caption and room around it.
    func layout(in r: CGRect) -> [Placed] {
        let ds = c.displays
        guard let u = Rect.union(ds.map(\.frame)), u.width > 0, u.height > 0 else { return [] }
        let gapX: CGFloat = 56, gapY: CGFloat = 70
        func overlapsX(_ a: Rect, _ b: Rect) -> Bool { a.x < b.x + b.width - 1 && b.x < a.x + a.width - 1 }
        func overlapsY(_ a: Rect, _ b: Rect) -> Bool { a.y < b.y + b.height - 1 && b.y < a.y + a.height - 1 }
        // how many screens sit fully left of / above each screen (each adds one gap)
        let colsBefore = ds.map { d in CGFloat(ds.filter { $0.frame.x + $0.frame.width <= d.frame.x + 1 && overlapsY($0.frame, d.frame) || $0.frame.x + $0.frame.width <= d.frame.x + 1 && ds.count <= 2 }.count) }
        let rowsBefore = ds.map { d in CGFloat(ds.filter { $0.frame.y + $0.frame.height <= d.frame.y + 1 && overlapsX($0.frame, d.frame) }.count) }
        let maxCols = ds.indices.map { i in colsBefore[i] }.max() ?? 0
        let maxRows = ds.indices.map { i in rowsBefore[i] }.max() ?? 0
        let scale = min((r.width - gapX * maxCols) / u.width, (r.height - gapY * maxRows) / u.height)
        var rects = ds.indices.map { i -> CGRect in
            let d = ds[i]
            return CGRect(x: (d.frame.x - u.x) * scale + gapX * colsBefore[i], y: (d.frame.y - u.y) * scale + gapY * rowsBefore[i],
                          width: d.frame.width * scale, height: d.frame.height * scale)
        }
        let bb = rects.reduce(CGRect.null) { $0.union($1) }
        let dx = r.midX - bb.midX, dy = r.midY - bb.midY
        rects = rects.map { $0.offsetBy(dx: dx, dy: dy) }
        return ds.indices.map { Placed(display: ds[$0], rect: rects[$0]) }
    }

    /// The screens' area: below the header, above the chips (every chip row), the screens' captions
    /// (name + "Display 1 · main", up to 40 pt under a screen) and the band of orbs for apps without a window
    /// (`orbRows` rows), 70 pt at the right for a speaker box.
    static func mapRect(size: CGSize, chipRows: Int, orbRows: Int = 0) -> CGRect {
        let bottom: CGFloat = 150 + CGFloat(max(0, chipRows - 1)) * 52 + (orbRows > 0 ? CGFloat(orbRows) * floatRowHeight + 7 : 0)
        return CGRect(x: 28, y: 84, width: size.width - 56 - 70, height: max(80, size.height - 84 - bottom))
    }

    // Apps with no window on a screen (afplay, a music app in the background) float in a band of their own between
    // the screens' captions and the output chips, sorted by the chip they play on, wrapping into more rows.
    static let floatStep: CGFloat = 56, floatRowHeight: CGFloat = 60

    func isFloating(_ a: AppRow) -> Bool {
        let firstScreen = a.outputs.compactMap { uid in c.screenAudio.first { $0.value == uid }?.key }.first
        if let h = c.windowDisplays[a.bundleID] ?? firstScreen, c.displays.contains(where: { $0.id == h }) { return false }
        let screenUIDs = Set(c.screenAudio.values)
        let chipUIDs = Set(c.outputRows.map(\.uid)).subtracting(screenUIDs)
        return a.outputs.contains { chipUIDs.contains($0) }
    }

    func floatPerRow(width: CGFloat) -> Int { max(1, Int((width - 56 - 68) / Self.floatStep) + 1) }

    func floatingOrbRows(width: CGFloat) -> Int {
        let n = c.playingApps.filter(isFloating).count
        return n == 0 ? 0 : Int((Double(n) / Double(floatPerRow(width: width))).rounded(.up))
    }

    func chipRows(width: CGFloat) -> Int {
        let screenUIDs = Set(c.screenAudio.values)
        let n = c.outputRows.filter { !screenUIDs.contains($0.uid) }.count
        guard n > 0 else { return 0 }
        let perRow = max(1, min(n, Int((width - 56) / 160)))
        return Int((Double(n) / Double(perRow)).rounded(.up))
    }

    func chipLayout(size: CGSize, placed: [Placed], orbRows: Int = 0) -> [Chip] {
        let screenUIDs = Set(c.screenAudio.values)
        let others = c.outputRows.filter { !screenUIDs.contains($0.uid) }
        let bottom = (placed.map { $0.rect.maxY }.max() ?? size.height * 0.6) + 132 + (orbRows > 0 ? 16 + CGFloat(orbRows - 1) * Self.floatRowHeight : 0)
        // every chip stays inside the card: fit the spacing to the width, wrap to a second row, shorten long names
        let usable = size.width - 56
        let perRow = max(1, min(others.count, Int(usable / 160)))
        let rows = Int((Double(others.count) / Double(perRow)).rounded(.up))
        let spacing = min(200, usable / CGFloat(perRow))
        let labelWidth = max(60, spacing - 34 - 8 - 14)
        let rowGap: CGFloat = 52
        let firstY = min(size.height - 80 - CGFloat(rows - 1) * rowGap, bottom)
        return others.enumerated().map { i, o in
            let row = i / perRow, col = i % perRow
            let inRow = row == rows - 1 ? others.count - row * perRow : perRow
            let startX = size.width / 2 - CGFloat(inRow - 1) * spacing / 2
            return Chip(uid: o.uid, name: o.name, kind: o.kind, center: CGPoint(x: startX + CGFloat(col) * spacing, y: firstY + CGFloat(row) * rowGap),
                        labelWidth: labelWidth)
        }
    }

    struct Orb { var bundleID: String; var pids: [Int32]; var center: CGPoint; var color: Color; var targets: [CGPoint]; var level: Float; var muted: Bool; var size: CGFloat = 40 }

    func orbLayout(placed: [Placed], chips: [Chip], mapWidth: CGFloat) -> [Orb] {
        // group apps by where they are drawn: the screen holding their window, else their screen output, else their chip
        var groups: [String: [AppRow]] = [:]
        var order: [String] = []
        for a in c.playingApps {
            let firstScreen = a.outputs.compactMap { uid in c.screenAudio.first { $0.value == uid }?.key }.first
            let key: String
            if let h = c.windowDisplays[a.bundleID] ?? firstScreen, placed.contains(where: { $0.display.id == h }) { key = "d\(h)" }
            else if let ch = chips.first(where: { a.outputs.contains($0.uid) }) { key = "c\(ch.uid)" }
            else { continue }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(a)
        }
        var out: [Orb] = []
        var spots: [(app: AppRow, center: CGPoint, step: CGFloat, home: UInt32?)] = []
        // apps on a screen: in a row across the middle of that screen
        for key in order where key.hasPrefix("d") {
            let rows = groups[key]!, n = rows.count
            guard let h = UInt32(key.dropFirst()), let pl = placed.first(where: { $0.display.id == h }) else { continue }
            let step = min(62, (pl.rect.width - 20) / CGFloat(max(1, n)))
            for (i, a) in rows.enumerated() {
                var center = CGPoint(x: pl.rect.midX + (CGFloat(i) - CGFloat(n - 1) / 2) * step, y: pl.rect.midY)
                center.x = min(max(center.x, 28 + 34), mapWidth - 28 - 34)   // keep the orb and its glow inside the card
                spots.append((a, center, step, h))
            }
        }
        // apps without a window: the band under the captions, sorted by their chip, wrapping into rows
        let floating = order.filter { $0.hasPrefix("c") }.flatMap { key in
            groups[key]!.map { a in (a, chips.first { "c\($0.uid)" == key }!.center.x) }
        }.sorted { $0.1 < $1.1 }
        if !floating.isEmpty {
            let perRow = floatPerRow(width: mapWidth)
            let bandTop = (placed.map { $0.rect.maxY }.max() ?? 0) + 48
            for start in stride(from: 0, to: floating.count, by: perRow) {
                let row = Array(floating[start..<min(floating.count, start + perRow)])
                let half = CGFloat(row.count - 1) * Self.floatStep / 2
                let ideal = row.map(\.1).reduce(0, +) / CGFloat(row.count)
                let lo = 28 + 34 + half, hi = mapWidth - 28 - 34 - half
                let cx = lo <= hi ? min(max(ideal, lo), hi) : mapWidth / 2
                let y = bandTop + Self.floatRowHeight / 2 + CGFloat(start / perRow) * Self.floatRowHeight
                for (i, f) in row.enumerated() {
                    spots.append((f.0, CGPoint(x: cx - half + CGFloat(i) * Self.floatStep, y: y), Self.floatStep - 8, nil))
                }
            }
        }
        for (a, center, step, homeID) in spots {
            var targets: [CGPoint] = []
            for uid in a.outputs {
                if let d = c.screenAudio.first(where: { $0.value == uid })?.key, let pl = placed.first(where: { $0.display.id == d }) {
                    if d == homeID {
                        if screenHasSpeakers(d) { targets.append(CGPoint(x: pl.rect.maxX + 16, y: pl.rect.midY)) }
                    } else {
                        targets.append(CGPoint(x: pl.rect.midX, y: pl.rect.midY))
                    }
                } else if let ch = chips.first(where: { $0.uid == uid }) {
                    // also the chip it sits above: every orb shows where its sound goes
                    targets.append(CGPoint(x: ch.center.x - chipHalfWidth(ch) + 17, y: ch.center.y - 17))
                }
            }
            out.append(Orb(bundleID: a.bundleID, pids: a.pids, center: center, color: IconCache.shared.glow(a.bundleID, pids: a.pids),
                           targets: targets, level: 0, muted: a.muted, size: max(22, min(40, step - 12))))
        }
        return out
    }

    func chipHalfWidth(_ ch: Chip) -> CGFloat { (34 + 8 + min(ch.labelWidth, CGFloat(ch.name.count) * 7)) / 2 }

    /// Speakers plugged into the screen (the user named its sound "… speakers").
    func screenHasSpeakers(_ id: UInt32) -> Bool {
        guard let uid = c.screenAudio[id], let n = c.settings.device(uid).friendlyName?.lowercased() else { return false }
        return n.contains("speaker")
    }

    func captionAbove(_ pl: Placed, _ all: [Placed]) -> Bool {
        all.contains { o in o.display.id != pl.display.id && o.rect.minY >= pl.rect.maxY - 2 && o.rect.minX < pl.rect.maxX && pl.rect.minX < o.rect.maxX }
    }

    // MARK: pieces

    func screen(_ pl: Placed, orbs: [Orb], above captionAbove: Bool) -> some View {
        let d = pl.display
        let uid = c.screenAudio[d.id]
        let hot = uid.map { u in c.playingApps.contains { $0.outputs.contains(u) && !$0.muted } } ?? false
        let hasSpeakers = screenHasSpeakers(d.id)
        let noSound = uid == nil && d.supportsAudio
        let glowColor = orbs.first { o in pl.rect.contains(o.center) }?.color ?? p.sky
        let dropping = hoverTarget == "d\(d.id)"
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: p.screenFill, startPoint: .topLeading, endPoint: .bottomTrailing))
            RoundedRectangle(cornerRadius: 6).fill(RadialGradient(colors: [glowColor.opacity(hot ? 0.2 : 0.06), .clear], center: .center, startRadius: 0, endRadius: pl.rect.width * 0.5))
                .padding(6)
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(hot || dropping ? p.teal.opacity(0.8) : noSound ? p.amber.opacity(0.7) : p.screenBezel, lineWidth: 2)
            if d.isMain {
                Text("MAIN").font(.system(size: 9.5, weight: .bold)).tracking(1.4).foregroundStyle(p.ink3).padding(.leading, 12).padding(.top, 10)
            }
            if d.rotation != 0 {
                HStack(spacing: 3) { Image(systemName: "rotate.right"); Text("\(Int(d.rotation))°") }
                    .font(.system(size: 9.5, weight: .semibold)).foregroundStyle(p.ink3)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 10).padding(.top, 9)
            }
            if noSound {
                HStack(spacing: 4) { Glyph(.warn, size: 11); Text("no sound") }.font(.system(size: 10.5, weight: .semibold)).foregroundStyle(p.amber)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(8)
            }
        }
        .frame(width: pl.rect.width, height: pl.rect.height)
        .shadow(color: hot ? p.teal.opacity(p.isDark ? 0.45 : 0.3) : .black.opacity(p.isDark ? 0.6 : 0.12), radius: hot ? 26 : 18, y: hot ? 0 : 12)
        .overlay(alignment: captionAbove ? .top : .bottom) {
            VStack(spacing: 1) {
                Text(c.screenName(d)).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.ink2)
                Text(caption(d, hasSpeakers: hasSpeakers, uid: uid)).font(.system(size: 11)).foregroundStyle(p.ink3)
            }
            .fixedSize()
            .offset(y: captionAbove ? -40 : 40)
        }
        .overlay(alignment: .trailing) {
            if hasSpeakers { SpeakerBox().offset(x: 44) }
        }
        .position(x: pl.rect.midX, y: pl.rect.midY)
    }

    func caption(_ d: DisplayInfo, hasSpeakers: Bool, uid: String?) -> String {
        var parts = c.screenName(d) == d.name ? [] : [d.name]
        if d.isMain { parts.append("main") }
        if d.rotation == 180 { parts = ["mounted upside down"] }
        if let uid, let dev = c.outputDevices.first(where: { $0.uid == uid }), dev.outputChannels >= 6 { parts.append(dev.outputChannels == 6 ? "5.1" : "\(dev.outputChannels) ch") }
        if hasSpeakers, let uid { parts.append("+ \(c.deviceName(uid).lowercased())") }
        return parts.joined(separator: " · ")
    }

    func chip(_ ch: Chip) -> some View {
        let color = p.color(for: ch.kind)
        let dropping = hoverTarget == ch.uid
        return HStack(spacing: 8) {
            Glyph(ch.kind == .usb || ch.kind == .bluetooth ? .headset : Glyph.device(ch.kind), size: 18).foregroundStyle(color)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(dropping ? 0.9 : 0.45), lineWidth: dropping ? 2 : 1))
            Text(ch.name).font(.system(size: 12)).foregroundStyle(p.ink2).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: ch.labelWidth, alignment: .leading)
                .help(ch.name)
        }
        .fixedSize()
        .position(ch.center)
    }

    func orb(_ o: Orb) -> some View {
        ZStack {
            if !o.muted { OrbRings(c: c, bundleID: o.bundleID, color: o.color, size: o.size) }
            LiveAppIcon(c, bundleID: o.bundleID, pids: o.pids, size: o.size, muted: o.muted)
        }
        .frame(width: o.size * 1.5, height: o.size * 1.5)
        .contentShape(Rectangle())
        // before .position: a positioned view fills the whole map, so dragging anywhere picked up this orb
        .draggable(o.bundleID) {
            AppIconView(bundleID: o.bundleID, pids: o.pids, size: 34).themed()
        }
        .position(o.center)
    }
}

/// The rings around a playing app's orb; reads the level itself so the map around it doesn't redraw.
/// Live, the rings are Core Animation layers (no app CPU per frame); offscreen renders draw one still frame.
struct OrbRings: View {
    @Environment(\.liveAnimations) var liveAnimations
    @Environment(\.metersLive) var metersLive
    var c: SoundmapController
    var bundleID: String
    var color: Color
    var size: CGFloat
    var body: some View {
        let level = metersLive ? c.levels.level(bundleID) : 0
        let strength = 0.4 + 0.6 * min(1, Double(level) * 2 + 0.3)
        if liveAnimations {
            PulseRings(color: NSColor(color), size: size, strength: level <= 0.001 ? 0 : strength)
                .frame(width: size * 2.2, height: size * 2.2)
        } else {
            ZStack {
                ForEach(0..<3, id: \.self) { k in
                    let ph = 0.15 + Double(k) / 3
                    RoundedRectangle(cornerRadius: size * (0.4 + 0.6 * ph), style: .continuous)
                        .strokeBorder(color, lineWidth: 2)
                        .frame(width: size * 1.2 + size * ph, height: size * 1.2 + size * ph)
                        .opacity(0.7 * (1 - ph) * strength)
                }
            }
        }
    }
}

struct SpeakerBox: View {
    @Environment(\.palette) var p
    var body: some View {
        VStack(spacing: 6) {
            Circle().fill(RadialGradient(colors: [Color(hex: 0x55607A), Color(hex: 0x1A2030)], center: .center, startRadius: 0, endRadius: 6)).frame(width: 10, height: 10)
            Circle().fill(RadialGradient(colors: [Color(hex: 0x55607A), Color(hex: 0x1A2030)], center: .center, startRadius: 0, endRadius: 10)).frame(width: 18, height: 18)
        }
        .padding(.vertical, 7).frame(width: 30)
        .background(RoundedRectangle(cornerRadius: 9).fill(LinearGradient(colors: p.isDark ? [Color(hex: 0x2B3347), Color(hex: 0x141A27)] : [Color(hex: 0x475569), Color(hex: 0x1E293B)], startPoint: .top, endPoint: .bottom)))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(hex: 0x3A4460)))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 6)
    }
}

struct GridBackdrop: View {
    @Environment(\.palette) var p
    var body: some View {
        Canvas { ctx, size in
            var path = Path()
            stride(from: 0.0, through: size.width, by: 32).forEach { x in path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height)) }
            stride(from: 0.0, through: size.height, by: 32).forEach { y in path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: size.width, y: y)) }
            ctx.stroke(path, with: .color(p.isDark ? Color.white.opacity(0.035) : Color(hex: 0x0F172A, alpha: 0.045)), lineWidth: 1)
        }
        .mask(RadialGradient(colors: [.black, .black, .clear], center: UnitPoint(x: 0.5, y: 0.45), startRadius: 0, endRadius: 520))
    }
}

struct DeskMapSide: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    /// Set when the panel floats over the map (small windows): shows a close button and a solid backing.
    var onClose: (() -> Void)? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Eyebrow("Where each app plays")
                Spacer()
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(p.ink2)
                            .frame(width: 26, height: 26).background(Circle().fill(p.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                    }
                    .buttonStyle(.plain).help("Close")
                }
            }
            .padding(.top, 4).padding(.bottom, 12)
            let rows = c.playingApps
            if rows.isEmpty { Text("Nothing is playing right now.").font(.system(size: 13)).foregroundStyle(p.ink3).padding(.bottom, 8) }
            ForEach(rows.prefix(5)) { r in
                HStack(spacing: 12) {
                    AppIconView(bundleID: r.bundleID, pids: r.pids, size: 26).frame(width: 34, height: 34)
                    let parts = r.name.components(separatedBy: " · ")
                    HStack(spacing: 4) {
                        Text(parts.first ?? r.name).font(.system(size: 13.5)).foregroundStyle(p.ink).lineLimit(1)
                        if parts.count > 1 { Text(parts.dropFirst().joined(separator: " · ")).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(p.ink3).lineLimit(1) }
                    }
                    .fixedSize()
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(r.outputs.map(c.deviceName).joined(separator: " + ")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.ink).lineLimit(1)
                        Text(ruleText(r)).font(.system(size: 12)).foregroundStyle(p.ink2).lineLimit(1)
                    }
                    Button { c.setPinned(r.bundleID, !r.pinned) } label: {
                        Image(systemName: r.pinned ? "pin.fill" : "pin").font(.system(size: 11)).foregroundStyle(r.pinned ? p.teal : p.ink3)
                    }.buttonStyle(.plain).help(r.pinned ? "Pinned: never follows its window" : "Pin to this output")
                }
                .padding(12)
                .card(14)
                .padding(.bottom, 8)
                .draggable(r.bundleID)
            }
            Eyebrow("What just happened").padding(.top, 14).padding(.bottom, 4)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if c.history.isEmpty { Text("Changes to where your sound plays appear here.").font(.system(size: 12.5)).foregroundStyle(p.ink3).padding(.vertical, 10) }
                    ForEach(Array(c.history.prefix(50).enumerated()), id: \.element.id) { i, e in
                        HStack(alignment: .top, spacing: 10) {
                            Text(e.date, format: .dateTime.hour().minute())
                                .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(p.ink3).lineLimit(1).fixedSize()
                                .frame(minWidth: 42, alignment: .leading)
                            richText(e.text, ink: p.ink, ink2: p.ink2).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                            if let n = e.count, n > 1 {
                                Spacer(minLength: 0)
                                Text("×\(n)").font(.system(size: 11.5, weight: .bold)).monospacedDigit().foregroundStyle(p.amber)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Capsule().fill(p.amber.opacity(0.14)))
                                    .help("\(n) times in the last hour; the time shown is the latest")
                            }
                        }
                        .padding(.vertical, 10)
                        .overlay(alignment: .bottom) {
                            if i < min(49, c.history.count - 1) { DashedLine().stroke(p.line, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).frame(height: 1) }
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(maxHeight: .infinity, alignment: .top)
        .glass(22)
    }
    func ruleText(_ r: AppRow) -> String {
        var s: String
        switch r.reason {
        case .followsWindow: s = "follows its window"
        case .pinned: s = "pinned"
        case .chosen: s = c.settings.followWindow ? "follows its window" : "chosen by you"
        case .fallback: s = "backup output"
        case .main: s = c.settings.followWindow && !r.pinned ? "follows its window" : "main output"
        }
        if r.pinned && r.reason != .pinned { s = "pinned" }
        if r.isCallApp && c.settings.duckingEnabled { s += " · ducks music" }
        return s
    }
}

struct DashedLine: Shape {
    func path(in r: CGRect) -> Path { Path { $0.move(to: CGPoint(x: 0, y: r.midY)); $0.addLine(to: CGPoint(x: r.width, y: r.midY)) } }
}

/// Where a drop on the Desk Map lands: an output chip, or a screen (its sound).
enum DeskDropTarget: Equatable {
    case chip(String), screen(UInt32)
    var hoverKey: String { switch self { case .chip(let u): return u; case .screen(let d): return "d\(d)" } }
}

/// Maps a point on the map to the chip or screen under it. Chips win (they are drawn on top); a little slack around
/// a chip makes it easy to hit, never as much as half the gap to the next chip.
struct DeskDropMap {
    var chips: [(uid: String, rect: CGRect)]
    var screens: [(id: UInt32, rect: CGRect)]
    func target(at p: CGPoint) -> DeskDropTarget? {
        if let c = chips.first(where: { $0.rect.insetBy(dx: -8, dy: -10).contains(p) }) { return .chip(c.uid) }
        if let s = screens.first(where: { $0.rect.contains(p) }) { return .screen(s.id) }
        return nil
    }
}

struct DeskDropDelegate: DropDelegate {
    var map: DeskDropMap
    @Binding var hover: String?
    var perform: (String, DeskDropTarget) -> Void
    /// When the last drop on the map finished: updates that still arrive for that same drag are ignored
    @MainActor static var droppedAt = Date.distantPast
    func dropEntered(info: DropInfo) { Self.droppedAt = .distantPast }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if Date().timeIntervalSince(Self.droppedAt) < 1 {
            Log.info("desk map: update after the drop ignored")
            hover = nil
            return DropProposal(operation: .forbidden)
        }
        hover = map.target(at: info.location)?.hoverKey
        return DropProposal(operation: map.target(at: info.location) == nil ? .forbidden : .move)
    }
    func dropExited(info: DropInfo) { Log.info("desk map: drag left the map"); clearHover() }
    /// Round 3: after a refused drop the screen kept its teal outline: a late dropUpdated set the hover again after
    /// the drop. Clear it now and once more when the drag session is over.
    private func clearHover() {
        hover = nil
        let h = $hover
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { h.wrappedValue = nil }
    }
    func performDrop(info: DropInfo) -> Bool {
        Log.info("desk map: drop on \(map.target(at: info.location)?.hoverKey ?? "nothing")")
        Self.droppedAt = Date()
        clearHover()
        guard let target = map.target(at: info.location),
              let provider = info.itemProviders(for: [.utf8PlainText, .plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let b = obj as? String else { return }
            DispatchQueue.main.async { perform(b, target) }
        }
        return true
    }
}
