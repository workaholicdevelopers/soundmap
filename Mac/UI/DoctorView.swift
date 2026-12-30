import SoundmapCore
import SwiftUI

/// Screen 4 — Sound Doctor.
struct DoctorPage: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController

    var body: some View {
        let r = c.doctor
        GeometryReader { g in
            // small windows (Studio at 940 wide leaves ~716 for the page): a slimmer left side, one column of checks
            let narrow = g.size.width < 1000
            let leftWidth: CGFloat = narrow ? 290 : 400
            HStack(spacing: 0) {
                left(r, narrow: narrow).frame(width: leftWidth)
                    .background(RadialGradient(colors: [(r.ok ? p.green : p.amber).opacity(p.isDark ? 0.10 : 0.12), .clear], center: UnitPoint(x: 0.5, y: 0.3), startRadius: 0, endRadius: 300))
                    .overlay(alignment: .trailing) { Rectangle().fill(p.line).frame(width: 1) }
                ScrollView(showsIndicators: false) {
                    right(r, columns: g.size.width - leftWidth - (narrow ? 48 : 64) >= 560 ? 2 : 1, narrow: narrow)
                        .padding(.horizontal, narrow ? 24 : 32).padding(.vertical, 30)
                }
            }
        }
    }

    func left(_ r: DoctorReport, narrow: Bool = false) -> some View {
        VStack(spacing: 0) {
            Text("SOUND DOCTOR").font(.system(size: 13, weight: .semibold)).tracking(2).foregroundStyle(p.ink3)
            Gauge(have: r.screensWithSound, total: r.screensExpected, ok: r.ok, issues: r.issues.count)
                .frame(width: narrow ? 190 : 240, height: narrow ? 190 : 240).padding(.top, 16)
            Text(c.soundServiceWaiting ? "Waiting for the sound service" : r.headline).font(.system(size: narrow ? 22 : 26, weight: .bold)).tracking(-0.5).foregroundStyle(p.ink).multilineTextAlignment(.center).padding(.top, 26)
            Text(c.soundServiceWaiting ? "Soundmap looks again by itself as soon as it answers. What is shown here is from before it stopped."
                 : r.ok && !r.notes.isEmpty ? "Restarting the sound service did not bring it back, so Soundmap will not offer that again. The note on the right says what to check."
                 : r.ok ? "Every screen and speaker is where it should be. Soundmap checks again every minute and whenever something is plugged in."
                 : r.needsRepair ? "Everything else is healthy. Repair restarts the Mac's sound service: all sound stops for a few seconds. Soundmap never does this on its own."
                 : "Nothing needs a repair; the notes on the right explain what to change.")
                .font(.system(size: narrow ? 13.5 : 15)).foregroundStyle(p.ink2).multilineTextAlignment(.center).lineSpacing(3).padding(.top, 8).padding(.horizontal, narrow ? 0 : 10)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if r.needsRepair {
                    RepairButton(c: c)
                }
                Button("Check again") { c.checkAgain() }.buttonStyle(GlassButtonStyle()).disabled(c.soundServiceWaiting)
            }.padding(.top, 24)
            if r.needsRepair, let why = c.repairBlockedText, !c.soundServiceWaiting {
                Text(why).font(.system(size: 12.5)).foregroundStyle(p.amber).multilineTextAlignment(.center).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let res = c.lastRepairResult {
                Text(res).font(.system(size: 12.5)).foregroundStyle(p.ink3).multilineTextAlignment(.center).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if c.helperOutdated {
                // a helper left behind by an older Soundmap: never used, replaced with one press (part 2, 4)
                VStack(spacing: 8) {
                    // (with a repair waiting, the reason is already under the Repair button)
                    if !c.doctor.needsRepair, !c.helperUpdateStuck {
                        Text("The repair helper is from an older version of Soundmap. It is not used.")
                            .font(.system(size: 12.5)).foregroundStyle(p.amber).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    }
                    Button(c.replacingHelper ? "Updating…" : (c.helperUpdateStuck ? "Try again" : "Update helper")) { c.replaceHelper() }
                        .buttonStyle(GlassButtonStyle(compact: true)).disabled(c.replacingHelper)
                }.padding(.bottom, 10)
            }
            HStack(spacing: 8) {
                Circle().fill(c.repair.isReady && !c.helperOutdated ? p.green : p.ink3).frame(width: 7, height: 7)
                Text(c.helperOutdated ? (c.helperUpdateStuck ? "Repair helper: waiting for macOS" : "Repair helper needs an update") : c.repair.statusText).font(.system(size: 12)).foregroundStyle(p.ink3)
                if !c.repair.isReady { Button("Install") { actions.installHelper() }.buttonStyle(GlassButtonStyle(compact: true)) }
            }
        }
        .padding(.horizontal, narrow ? 24 : 36).padding(.vertical, narrow ? 30 : 40)
    }

    @ViewBuilder
    func right(_ r: DoctorReport, columns: Int = 2, narrow: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            if c.soundServiceWaiting { WaitingBanner() }
            // fix round 3 (B2): the settings file could not be read at this start
            SettingsFileBanner(c: c)
            ForEach(r.issues) { i in IssueCard(c: c, issue: i) }
            // fix round 3 (B6 / E3): apps Soundmap is leaving alone for a while. A note, never a Repair button.
            ForEach(c.setAsideApps()) { a in SetAsideCard(app: a) }
            ForEach(r.notes) { n in NoteCard(note: n) }
            if r.issues.isEmpty && r.notes.isEmpty && !c.soundServiceWaiting && c.setAsideApps().isEmpty {
                let head = HStack(spacing: 14) {
                    ZStack { Circle().fill(p.green.opacity(0.15)); Glyph(.check, size: 20).foregroundStyle(p.green) }.frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("All clear").font(.system(size: 21, weight: .bold)).foregroundStyle(p.ink)
                        Text("Checked at \(PlainTime.clock(r.date)).").font(.system(size: 14)).foregroundStyle(p.ink2)
                    }
                    Spacer(minLength: 0)
                }
                head.padding(22).card(18, highlighted: true, tint: p.green)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                // (while the sound service is not answering, its check says so instead of "Running since …, no errors")
                ForEach(r.checksShown(soundServiceWaiting: c.soundServiceWaiting)) { ck in
                    HStack(alignment: .top, spacing: 12) {
                        if ck.ok {
                            ZStack { Circle().fill(p.green.opacity(0.15)); Text("✓").font(.system(size: 13, weight: .bold)).foregroundStyle(p.green) }.frame(width: 24, height: 24)
                        } else {
                            ZStack { Circle().fill(p.sky.opacity(0.15)); Image(systemName: "hourglass").font(.system(size: 11, weight: .bold)).foregroundStyle(p.sky) }.frame(width: 24, height: 24)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ck.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(p.ink).fixedSize(horizontal: false, vertical: true)
                            Text(ck.detail).font(.system(size: 13.5)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14).frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading).card(14)
                }
            }
        }
    }

}

/// "Repair now": by hand only (fix round 24 Dec). Off while a repair runs, while the helper's limit says wait
/// (10 minutes between restarts, 3 in 24 hours) and while the sound service is not answering.
struct RepairButton: View {
    var c: SoundmapController
    var body: some View {
        Button(c.repairing ? "Repairing…" : "Repair now") { c.repairNow() }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(c.repairing || c.repairBlockedText != nil)
            .opacity(c.repairBlockedText != nil && !c.repairing ? 0.45 : 1)
            .help(c.repairBlockedText ?? SoundDoctor.repairExplained)
            .onAppear { c.refreshRepairAllowance() }
    }
}

/// The one calm line while the Mac's sound service is not answering (fix round 24 Dec, E1).
public struct WaitingBanner: View {
    @Environment(\.palette) var p
    var compact = false
    public init(compact: Bool = false) { self.compact = compact }
    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "hourglass").font(.system(size: compact ? 15 : 18, weight: .semibold)).foregroundStyle(p.sky)
                .frame(width: compact ? 22 : 28)
            Text(SoundmapController.waitingText).font(.system(size: compact ? 12.5 : 14.5, weight: .medium)).foregroundStyle(p.ink)
                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(compact ? 12 : 18)
        .card(compact ? 14 : 18, highlighted: true, tint: p.sky)
    }
}

/// An app Soundmap is leaving alone for a while: what happened, until when, and what the person hears meanwhile.
/// A note: there is nothing to repair and no button.
struct SetAsideCard: View {
    @Environment(\.palette) var p
    var app: SetAsideApp
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "pause.circle").font(.system(size: 13, weight: .semibold))
                Text("LEFT ALONE FOR NOW").font(.system(size: 11.5, weight: .bold)).tracking(1.2)
            }.foregroundStyle(p.sky)
            Text("\(app.name) plays by itself for a while").font(.system(size: 21, weight: .bold)).tracking(-0.2).foregroundStyle(p.ink).padding(.top, 8)
            Text(app.status.line(app: app.name) ?? "").font(.system(size: 14.5)).foregroundStyle(p.ink2).lineSpacing(3).padding(.top, 8)
                .frame(maxWidth: 600, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            Text("\(RouteStatus.meanwhile(app: app.name)) Other apps are not affected, and Soundmap takes \(app.name) back by itself.")
                .font(.system(size: 12.5)).foregroundStyle(p.ink3).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
        }
        .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .card(18, highlighted: true, tint: p.sky)
    }
}

/// Fix round 3 (B2): the one line when Soundmap could not read its settings at this start, with the file's name and
/// a way to see it. Shown in the panel and in Sound Doctor until the person has seen it.
public struct SettingsFileBanner: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var compact = false
    @State private var seen = false
    public init(c: SoundmapController, compact: Bool = false) { self.c = c; self.compact = compact }
    public var body: some View {
        if let store = c.store, let line = store.settingsLine, !seen, !store.settingsLineSeen {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.badge.clock").font(.system(size: compact ? 15 : 18, weight: .semibold)).foregroundStyle(p.amber)
                    .frame(width: compact ? 22 : 28)
                VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                    Text(line).font(.system(size: compact ? 12.5 : 14.5, weight: .medium)).foregroundStyle(p.ink)
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Show the file") { NSWorkspace.shared.open(store.folder) }.buttonStyle(GlassButtonStyle(compact: true))
                        Button("OK") { store.settingsLineSeen = true; seen = true }.buttonStyle(GlassButtonStyle(compact: true))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(compact ? 12 : 18)
            .card(compact ? 14 : 18, highlighted: true, tint: p.amber)
        }
    }
}

/// A screen Soundmap cannot repair (a restart was tried and did not help): a calm note, no button.
struct NoteCard: View {
    @Environment(\.palette) var p
    var note: DoctorNote
    /// "24 DEC, 19:28", or "DEC 24, 7:28 PM" on a Mac set to am/pm (fix round 3, B6: the person's own format, and
    /// never a 12-hour time without am/pm)
    static func when(_ d: Date) -> String { PlainTime.dated(d).uppercased() }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "info.circle").font(.system(size: 13, weight: .semibold))
                Text("NOTE · RESTART TRIED \(Self.when(note.date))")
                    .font(.system(size: 11.5, weight: .bold)).tracking(1.2)
            }.foregroundStyle(p.ink3)
            Text(note.title).font(.system(size: 21, weight: .bold)).tracking(-0.2).foregroundStyle(p.ink).padding(.top, 8)
            Text(note.detail).font(.system(size: 14.5)).foregroundStyle(p.ink2).lineSpacing(3).padding(.top, 8).frame(maxWidth: 600, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text("Soundmap will not restart the sound service for this screen again. When its sound comes back, this note goes away by itself.")
                .font(.system(size: 12.5)).foregroundStyle(p.ink3).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
        }
        .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .card(18)
    }
}

struct IssueCard: View {
    @Environment(\.palette) var p
    var c: SoundmapController
    var issue: DoctorIssue
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Glyph(.warn, size: 14)
                // fix round 3 (B6): this read "FOUND 05:41" at a quarter to six in the evening
                Text("FOUND \(PlainTime.stamp(issue.foundAt).uppercased())").font(.system(size: 11.5, weight: .bold)).tracking(1.2)
            }.foregroundStyle(p.amber)
            Text(issue.title).font(.system(size: 21, weight: .bold)).tracking(-0.2).foregroundStyle(p.ink).padding(.top, 8)
            Text(issue.detail).font(.system(size: 14.5)).foregroundStyle(p.ink2).lineSpacing(3).padding(.top, 8).frame(maxWidth: 600, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if !issue.compare.isEmpty {
                HStack(spacing: 12) {
                    ForEach(issue.compare, id: \.self) { cmp in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cmp.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(p.ink)
                            (Text("Picture ✓   Sound ").foregroundColor(p.ink2) + (cmp.sound ? Text("✓").foregroundColor(p.ink2) : Text("✕ missing").foregroundColor(p.rose)))
                                .font(.system(size: 12.5))
                            if let s = cmp.serial { Text("Serial \(s)").font(.system(size: 12.5)).foregroundStyle(p.ink2) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(p.isDark ? Color.black.opacity(0.25) : Color.white.opacity(0.8)))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(cmp.sound ? p.line : p.rose.opacity(0.45)))
                    }
                }.padding(.top, 16)
            }
            if issue.repairable {
                RepairButton(c: c).padding(.top, 18)
                Text(SoundDoctor.repairExplained).font(.system(size: 12.5)).foregroundStyle(p.ink3).padding(.top, 8)
                if let why = c.repairBlockedText {
                    Text(why).font(.system(size: 12.5)).foregroundStyle(p.amber).padding(.top, 4).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(22)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(LinearGradient(colors: [p.amber.opacity(p.isDark ? 0.14 : 0.12), p.rose.opacity(p.isDark ? 0.06 : 0.05)], startPoint: .topLeading, endPoint: .bottomTrailing)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(p.amber.opacity(0.45)))
    }
}

/// The "3/4 screens have sound" ring.
struct Gauge: View {
    @Environment(\.palette) var p
    var have: Int
    var total: Int
    var ok: Bool
    /// No screen should carry sound (a laptop alone, a Mac mini on plain speakers): "0/0" means nothing, so the
    /// ring shows the outputs instead, a tick when all is well or the number of things to look at.
    var issues = 0
    var body: some View {
        let frac = total == 0 ? (ok ? 1 : 0.25) : Double(have) / Double(total)
        ZStack {
            Circle().stroke(p.isDark ? Color.white.opacity(0.08) : Color(hex: 0x0F172A, alpha: 0.07), lineWidth: 20)
            Circle().trim(from: 0, to: max(0.02, frac * 0.999))
                .stroke(AngularGradient(colors: ok ? [p.teal, p.green, p.teal] : [p.amber, p.rose, p.amber], center: .center), style: StrokeStyle(lineWidth: 20, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: (ok ? p.green : p.amber).opacity(0.35), radius: 12)
            VStack(spacing: 6) {
                if total == 0 {
                    if ok {
                        Image(systemName: "checkmark").font(.system(size: 50, weight: .bold)).foregroundStyle(p.ink)
                        Text("outputs working").font(.system(size: 13)).foregroundStyle(p.ink2)
                    } else {
                        Text("\(issues)").font(.system(size: 56, weight: .bold)).tracking(-1.5).foregroundStyle(p.ink)
                        Text(issues == 1 ? "thing to look at" : "things to look at").font(.system(size: 13)).foregroundStyle(p.ink2)
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text("\(have)").font(.system(size: 56, weight: .bold)).tracking(-1.5).foregroundStyle(p.ink)
                        Text("/\(total)").font(.system(size: 28, weight: .bold)).foregroundStyle(p.ink3)
                    }
                    Text(total == 1 ? "screen has sound" : "screens have sound").font(.system(size: 13)).foregroundStyle(p.ink2)
                }
            }
        }
        .padding(10)
    }
}
