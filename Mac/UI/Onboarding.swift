import SoundmapCore
import SwiftUI

/// Permission state shown in onboarding (filled in by the app).
public struct PermissionStatus: Equatable {
    public var audioCapture: Bool?      // nil = not known yet
    public var helper: Bool
    /// nil = remote off or not known yet
    public var localNetwork: Bool?
    public var remoteOn: Bool
    public init(audioCapture: Bool?, helper: Bool, localNetwork: Bool? = nil, remoteOn: Bool = false) {
        self.audioCapture = audioCapture; self.helper = helper
        self.localNetwork = localNetwork; self.remoteOn = remoteOn
    }
}

/// First-run window: one sentence per permission, each with a button to the right System Settings pane.
public struct OnboardingView: View {
    @Environment(\.palette) var p
    @Environment(\.actions) var actions
    var c: SoundmapController
    var status: PermissionStatus
    /// Short screens (768 high and less): tighter spacing so the whole window, button included, sits above the Dock.
    var compact: Bool
    /// Round 5: is the iPhone remote part of this build? (`RemoteFeature.available`)
    var remoteAvailable: Bool
    public init(controller: SoundmapController, status: PermissionStatus, compact: Bool = false, remoteAvailable: Bool = RemoteFeature.available) {
        c = controller; self.status = status; self.compact = compact; self.remoteAvailable = remoteAvailable
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                LogoTile(size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to Soundmap").font(.system(size: 26, weight: .bold)).tracking(-0.5).foregroundStyle(p.ink)
                    Text("Every app, every speaker, at a glance. A few quick permissions and you're set.")
                        .font(.system(size: 14)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, compact ? 14 : 24)

            VStack(spacing: compact ? 8 : 12) {
                step(1, glyph: .speaker, tint: p.teal, title: "System Audio Recording", tag: "needed",
                     text: "Lets Soundmap set each app's volume and speaker. Sound never leaves your Mac and is never saved.",
                     state: status.audioCapture, button: "Open System Settings") { actions.openSystemSettings(.audioCapture) }
                step(2, glyph: .doctor, tint: p.violet, title: "Sound repair helper", tag: "optional",
                     text: "Lets you press Repair in Sound Doctor to restart the Mac's sound service, without typing your password each time. Soundmap never restarts it on its own.",
                     state: status.helper, button: "Install helper") { actions.installHelper() }
                // Fix round 4 (F2): Soundmap is on the network only while a phone is paired or a pairing code is
                // showing, so macOS asks about the Local Network when the person first presses Pair an iPhone.
                // Round 5: not shown at all in a version without the iPhone remote.
                if remoteAvailable {
                step(3, glyph: .link, tint: p.amber, title: "Local Network", tag: "optional",
                     text: "Lets the Soundmap Remote app on your iPhone find this Mac on your Wi-Fi. Only needed for the remote: macOS asks when you pair your first iPhone.",
                     state: status.localNetwork, button: status.localNetwork == false ? "Open System Settings" : "Pair an iPhone") {
                    if status.localNetwork == false { actions.openSystemSettings(.localNetwork) } else { actions.startPairing() }
                }
                }
            }

            HStack(alignment: .top, spacing: 8) {
                Glyph(.mic, size: 13).foregroundStyle(p.ink3).padding(.top, 1)
                Text("macOS may also ask about the **Microphone** when an app plays through a headset or audio interface, because that device has a mic. Soundmap never listens to it, and sound works whichever you choose.")
                    .font(.system(size: 12.5)).foregroundStyle(p.ink3).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, compact ? 10 : 16)
            Text("Anything you skip can be turned on later in Settings. Soundmap still works without the optional ones.")
                .font(.system(size: 12.5)).foregroundStyle(p.ink3).padding(.top, 8)

            HStack {
                CreatorCredit()
                Spacer()
                Button("Start using Soundmap") { actions.finishOnboarding() }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
            .padding(.top, compact ? 12 : 20)
        }
        .padding(compact ? 24 : 32)
        .frame(width: 640)
    }

    func step(_ n: Int, glyph: Glyph.Kind, tint: Color, title: String, tag: String, text: String, state: Bool?, button: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 16) {
            Glyph(glyph, size: 22).foregroundStyle(tint)
                .frame(width: 46, height: 46)
                .background(RoundedRectangle(cornerRadius: 13).fill(tint.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(tint.opacity(0.4)))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(p.ink)
                    Text(tag.uppercased()).font(.system(size: 9.5, weight: .bold)).tracking(1)
                        .foregroundStyle(tag == "needed" ? p.amber : p.ink3)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule(style: .circular).fill((tag == "needed" ? p.amber : p.ink3).opacity(0.14)))
                }
                Text(text).font(.system(size: 13)).foregroundStyle(p.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if state == true {
                HStack(spacing: 6) { Glyph(.check, size: 14); Text("Allowed") }
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(p.green)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule(style: .circular).fill(p.green.opacity(0.13)))
            } else {
                Button(button, action: action).buttonStyle(GlassButtonStyle(compact: true)).fixedSize()
            }
        }
        .padding(compact ? 12 : 16)
        .card(16, highlighted: state == true, tint: p.green)
    }
}
