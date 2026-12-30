import SoundmapCore
import SwiftUI

/// Small window that shows the 6-digit pairing code for Soundmap Remote.
public struct PairingView: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var pairedName: String?
    /// The code was withdrawn after five wrong codes (fix round 4, F2).
    var tooManyWrongCodes = false
    public init(controller: SoundmapController, pairedName: String? = nil, tooManyWrongCodes: Bool = false) {
        c = controller; self.pairedName = pairedName; self.tooManyWrongCodes = tooManyWrongCodes
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LogoTile(size: 30)
                Text("Pair Soundmap Remote").font(.system(size: 17, weight: .bold)).foregroundStyle(p.ink)
                Spacer()
            }
            .padding(.bottom, 22)

            if let name = pairedName {
                success(name)
            } else if let code = c.remote.pairingCode {
                codeView(code)
            } else {
                expired
            }
        }
        .padding(26)
        .frame(width: 420)
    }

    func codeView(_ code: String) -> some View {
        VStack(spacing: 18) {
            HStack(spacing: 8) {
                ForEach(Array(code.enumerated()), id: \.offset) { i, ch in
                    Text(String(ch))
                        .font(.system(size: 38, weight: .bold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(p.ink)
                        .frame(width: 50, height: 64)
                        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(p.isDark ? Color.white.opacity(0.06) : Color.white.opacity(0.85)))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(LinearGradient(colors: [p.teal, p.sky, p.violet], startPoint: .topLeading, endPoint: .bottomTrailing).opacity(0.55), lineWidth: 1.2))
                        .shadow(color: p.sky.opacity(p.isDark ? 0.25 : 0.12), radius: 10, y: 3)
                    if i == 2 { Spacer().frame(width: 6) }
                }
            }
            Text("On your iPhone, open **Soundmap Remote**, pick this Mac and type the code. The code takes five tries.")
                .font(.system(size: 13.5)).foregroundStyle(p.ink2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let left = max(0, Safe.int((c.remote.pairingExpires ?? ctx.date).timeIntervalSince(ctx.date)))
                let total = 120.0
                VStack(spacing: 7) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule(style: .circular).fill(p.track)
                            Capsule(style: .circular).fill(LinearGradient(colors: [p.teal, p.sky, p.violet], startPoint: .leading, endPoint: .trailing))
                                .frame(width: g.size.width * min(1, Double(left) / total))
                        }
                    }
                    .frame(height: 4)
                    Text("The code works for \(left / 60):\(String(format: "%02d", left % 60)) more")
                        .font(.system(size: 12)).foregroundStyle(p.ink3).monospacedDigit()
                }
            }
            .frame(width: 260)
            if let err = c.remote.lastError {
                Text(err).font(.system(size: 12)).foregroundStyle(p.rose).multilineTextAlignment(.center)
            }
        }
    }

    func success(_ name: String) -> some View {
        VStack(spacing: 14) {
            Glyph(.check, size: 30).foregroundStyle(p.green)
                .frame(width: 66, height: 66)
                .background(Circle().fill(p.green.opacity(0.14)))
                .overlay(Circle().strokeBorder(p.green.opacity(0.45)))
            Text("\(name) is paired").font(.system(size: 18, weight: .bold)).foregroundStyle(p.ink)
            Text("It can now change volumes and outputs whenever it's on the same Wi-Fi as this Mac.")
                .font(.system(size: 13)).foregroundStyle(p.ink2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button("Done") { actions.closePairing() }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction).padding(.top, 4)
        }
    }

    var expired: some View {
        VStack(spacing: 14) {
            if tooManyWrongCodes {
                // fix round 4 (F2): five wrong codes were typed; that code is withdrawn, the person can ask for another
                Text("Five wrong codes were typed").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.ink)
                Text("That code no longer works. If it was not you, somebody else on this Wi-Fi tried to pair. Phones that are already paired keep working.")
                    .font(.system(size: 13)).foregroundStyle(p.ink2).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The code has expired").font(.system(size: 16, weight: .semibold)).foregroundStyle(p.ink)
                Text("Codes work for two minutes, so nobody nearby can pair later.")
                    .font(.system(size: 13)).foregroundStyle(p.ink2).multilineTextAlignment(.center)
            }
            Button("Show a new code") { actions.startPairing() }.buttonStyle(PrimaryButtonStyle())
        }
    }
}
