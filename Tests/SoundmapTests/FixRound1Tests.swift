import AudioToolbox
import CoreAudio
@testable import SoundmapCore
import XCTest

/// v2 fix round 1: mic mute and meter follow the mic apps really use (H1), the mixdown level of
/// apps on multichannel outputs (H3), "use the headset mic on purpose" (M3), Bluetooth speakers (M5), "Switch back"
/// with no other mic (L3). Fakes only, made-up names and addresses.
@MainActor
final class FixRound1Tests: XCTestCase {
    let usb = "AppleUSBAudioEngine:DEMO:USB Headset:DEMO0001:1"
    let desk = "22220234-0000-0000-0F20-010380341D78"
    let podsOut = "02-00-00-AA-BB-02:output"
    let podsIn = "02-00-00-AA-BB-02:input"

    struct Rig { var c: SoundmapController; var audio: FakeAudioSystem; var battery: FakeHeadphoneBattery }

    func rig(inputOnPods: Bool = true, extra: [AudioDevice] = [], battery: [HeadphoneInfo]? = nil,
             configure: (inout SoundmapSettings) -> Void = { _ in }) throws -> Rig {
        let fx = try DeskFixture.load(fixtureURL("demo-desk"))
        let audio = fx.makeAudioSystem()
        audio.deviceList += [
            AudioDevice(id: 90, uid: podsOut, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 2, hasHardwareVolume: true),
            AudioDevice(id: 91, uid: podsIn, name: "Studio AirPods", manufacturer: "Apple Inc.", transport: .bluetooth, outputChannels: 0, inputChannels: 1, sampleRate: 24_000),
        ] + extra
        audio.defaultOutput = podsOut
        audio.defaultInput = inputOnPods ? podsIn : usb
        let b = FakeHeadphoneBattery(battery ?? [HeadphoneInfo(name: "Studio AirPods", address: "02:00:00:aa:bb:02", productID: 0x200F, left: 90, right: 90, minorType: "Headphones")])
        let c = SoundmapController(audio: audio, displays: fx.makeDisplays(), processInfo: fx.makeProcessInfo(), windows: FakeWindowList(),
                                   engine: FakeEngine(), store: nil, repair: FakeRepairService())
        c.battery = b
        var s = c.settings
        fx.applyNames(to: &s)
        configure(&s)
        c.settings = s
        c.start(live: false)
        return Rig(c: c, audio: audio, battery: b)
    }

    // MARK: H1 — mute and meter follow the mic apps use

    func testMuteMutesTheMicAppsUseAfterTheGuardMovedTheInput() throws {
        // the AirPods mic was picked on the Microphone page once (the tester's repro), then the guard moved the input
        let r = try rig { $0.inputDeviceUID = "02-00-00-AA-BB-02:input" }
        XCTAssertEqual(r.audio.defaultInput, usb, "the guard moved the input to DEMO")
        XCTAssertEqual(r.c.inputUID, usb, "Soundmap's mic is the one apps use, not the saved pick")
        XCTAssertEqual(r.c.settings.inputDeviceUID, usb, "the saved pick follows the guard")
        r.c.setMicMuted(true)
        XCTAssertEqual(r.audio.inputMutes[usb], true, "the live input is muted")
        XCTAssertNotEqual(r.audio.inputMutes[podsIn], true, "not the unused AirPods mic")
        XCTAssertTrue(r.c.micMuted)
    }

    func testMuteCarriesOverWhenTheInputMovesAndUnmuteClearsBoth() throws {
        let r = try rig(inputOnPods: false)
        r.c.setMicMuted(true)
        XCTAssertEqual(r.audio.inputMutes[usb], true)
        // another app (or the person in System Settings) makes BlackHole the default input while muted
        r.audio.defaultInput = "BlackHole2ch_UID"
        r.c.refresh()
        XCTAssertEqual(r.audio.inputMutes["BlackHole2ch_UID"], true, "the new input is muted too: the badge stays true")
        r.c.setMicMuted(false)
        XCTAssertEqual(r.audio.inputMutes["BlackHole2ch_UID"], false)
        XCTAssertEqual(r.audio.inputMutes[usb], false, "every mic this mute muted is unmuted again")
    }

    func testAMicWithNoMuteSwitchIsNeverShownAsMuted() throws {
        // VM finding: the Mac's own mic in the VM (and some USB mics) has neither a mute switch nor an input volume
        let r = try rig(inputOnPods: false)
        r.audio.unmutableInputs = [usb]
        r.c.setMicMuted(true)
        XCTAssertFalse(r.c.micMuted, "no false \"Mic muted\" badge")
        XCTAssertTrue(r.c.history.contains { $0.text.contains("is **not** muted") })
        // muted on a mic that has a switch, then the input moves to one without: the badge goes off and says why
        r.audio.unmutableInputs = []
        r.audio.defaultInput = "BlackHole2ch_UID"; r.c.refresh()
        r.c.setMicMuted(true)
        XCTAssertTrue(r.c.micMuted)
        r.audio.unmutableInputs = [usb]
        r.audio.defaultInput = usb; r.c.refresh()
        XCTAssertFalse(r.c.micMuted)
        XCTAssertEqual(r.audio.inputMutes["BlackHole2ch_UID"], false, "and the other mic is not left muted behind")
    }

    func testLevelMeterNeverOpensABluetoothHeadsetMic() throws {
        let r = try rig { $0.hiFiGuard.allowHeadsetMic = true }   // the AirPods mic stays the input on purpose
        XCTAssertEqual(r.audio.defaultInput, podsIn)
        r.c.startMicMeter()
        XCTAssertNil(r.c.meteredInputUID, "Soundmap itself never opens the AirPods mic")
        XCTAssertNotNil(r.c.micMeterNote)
        r.c.setInputDevice(usb)
        XCTAssertEqual(r.c.meteredInputUID, usb, "a wired mic is metered")
        XCTAssertNil(r.c.micMeterNote)
        r.c.stopMicMeter()
        XCTAssertNil(r.c.meteredInputUID)
    }

    func testPickingTheHeadsetMicOnTheMicrophonePageIsOnPurpose() throws {
        let r = try rig()
        XCTAssertEqual(r.audio.defaultInput, usb)
        r.c.setInputDevice(podsIn)
        r.c.refresh()
        XCTAssertEqual(r.audio.defaultInput, podsIn, "the guard does not undo a pick made on purpose")
        XCTAssertTrue(r.c.settings.hiFiGuard.allowHeadsetMic)
        XCTAssertTrue(r.c.history.contains { $0.text.contains("leaves it on until the headphones disconnect") })
    }

    // MARK: M3 — on purpose lasts until the headset disconnects

    func testOnPurposeSurvivesAShortOutputMoveAndEndsOnDisconnect() throws {
        let r = try rig()
        r.c.setAllowHeadsetMic(true)
        XCTAssertEqual(r.audio.defaultInput, podsIn)
        // sound goes to the desk speakers for a moment (a scene, a click), then back to the AirPods: the call keeps its mic
        r.audio.defaultOutput = desk; r.c.refresh()
        XCTAssertTrue(r.c.settings.hiFiGuard.allowHeadsetMic, "a move of the output is not a disconnect")
        r.audio.defaultOutput = podsOut; r.c.refresh()
        XCTAssertEqual(r.audio.defaultInput, podsIn, "the guard leaves the call's mic alone")
        XCTAssertTrue(r.c.settings.hiFiGuard.allowHeadsetMic)
        // the AirPods really disconnect
        r.audio.unplug(podsOut); r.audio.unplug(podsIn); r.c.refresh()
        XCTAssertFalse(r.c.settings.hiFiGuard.allowHeadsetMic)
    }

    // MARK: L3 — "Switch back to hi-fi" with no other mic

    func testSwitchBackWithNoOtherMicSaysSoInsteadOfClaimingIt() throws {
        let r = try rig(inputOnPods: true)
        // no other microphone at all: only the AirPods mic is an input
        r.audio.deviceList = r.audio.deviceList.filter { !$0.isInput || $0.uid == podsIn }
        r.audio.processList.append(AudioProcess(id: 700, pid: 4242, bundleID: "us.zoom.xos", isRunningOutput: false, isRunningInput: true, inputDeviceIDs: [91]))
        r.c.refresh()
        XCTAssertNil(r.c.hiFiReplacementMic)
        XCTAssertEqual(r.c.headset?.callMode, true)
        r.c.switchBackToHiFi()
        XCTAssertNil(r.c.hiFiSwitchBackAt, "nothing was switched")
        XCTAssertFalse(r.c.history.contains { $0.text.contains("You switched") })
        XCTAssertTrue(r.c.history.contains { $0.text.contains("no other microphone") })
    }

    // MARK: M5 — Bluetooth speakers never get binaural

    func testBluetoothSpeakersAreNotHeadphones() {
        func bt(_ name: String) -> AudioDevice { AudioDevice(id: 1, uid: "02-00-00-AA-BB-03:output", name: name, transport: .bluetooth, outputChannels: 2) }
        for speaker in ["JBL Flip 6", "UE BOOM 3", "WONDERBOOM 4", "Bose SoundLink Flex", "Beats Pill", "Sonos Roam", "Marshall Emberton II", "Kitchen"] {
            XCTAssertFalse(bt(speaker).looksLikeHeadphones, "\(speaker) is not headphones")
        }
        for phones in ["Studio AirPods", "Beats Studio Pro", "WH-1000XM5", "Jabra Elite 10"] {
            XCTAssertTrue(bt(phones).looksLikeHeadphones, "\(phones) are headphones")
        }
        // the Bluetooth class wins over the name, both ways
        XCTAssertTrue(bt("Kitchen").looksLikeHeadphones(bluetoothMinorType: "Headphones"))
        XCTAssertTrue(bt("Kitchen").looksLikeHeadphones(bluetoothMinorType: "Headset"))
        XCTAssertFalse(bt("Party Buds").looksLikeHeadphones(bluetoothMinorType: "Loudspeaker"))
        XCTAssertFalse(bt("Studio AirPods").looksLikeHeadphones(bluetoothMinorType: "Portable Audio"))
        XCTAssertFalse(AudioDevice.headphones(bluetoothMinorType: "Keyboard") ?? false)
    }

    func testSpeakerClassFromMacOSKeepsSpaceOffAndTheOverrideWins() throws {
        let speakerOut = "02-00-00-AA-BB-04:output"
        let speaker = AudioDevice(id: 95, uid: speakerOut, name: "Party Buds", transport: .bluetooth, outputChannels: 2)
        let r = try rig(extra: [speaker], battery: [
            HeadphoneInfo(name: "Studio AirPods", address: "02:00:00:aa:bb:02", productID: 0x200F, left: 90, right: 90, minorType: "Headphones"),
            HeadphoneInfo(name: "Party Buds", address: "02:00:00:aa:bb:04", main: 70, minorType: "Loudspeaker"),
        ]) { $0.space.enabled = true }
        r.c.readBattery()
        XCTAssertEqual(r.c.bluetoothClasses["02:00:00:aa:bb:04"], "Loudspeaker")
        XCTAssertFalse(r.c.isHeadphones(speakerOut), "macOS says loudspeaker: no binaural, whatever the name says")
        XCTAssertEqual(r.c.router.outputMode("com.apple.Music", speakerOut), .stereo)
        XCTAssertFalse(r.c.headphones.contains { $0.name == "Party Buds" }, "a speaker is not shown on the AirPods card")
        XCTAssertEqual(r.c.router.outputMode("com.apple.Music", podsOut), .binaural)
        // the person's word wins: "this is headphones" / "this is a speaker"
        r.c.setDeviceHeadphones(speakerOut, true)
        XCTAssertEqual(r.c.router.outputMode("com.apple.Music", speakerOut), .binaural)
        r.c.setDeviceHeadphones(podsOut, false)
        XCTAssertEqual(r.c.router.outputMode("com.apple.Music", podsOut), .stereo)
    }

    // MARK: H3 — the mixdown level of apps on multichannel outputs

    func testMixdownCompensationRestoresTheLevelOnMultichannelOutputs() {
        XCTAssertEqual(AppRoute.mixdownCompensation(deviceChannels: 2), 1)
        XCTAssertEqual(AppRoute.mixdownCompensation(deviceChannels: 6), 3, "6-channel TV: the tap hands over 1/3")
        XCTAssertEqual(AppRoute.mixdownCompensation(deviceChannels: 16), 8)
        XCTAssertEqual(AppRoute.mixdownCompensation(deviceChannels: 1), 1)
        // the processor brings a tap at 2/N back to the app's own level (±0.5 dB), for 2, 6 and 16 channels
        for n in [2, 6, 16] {
            let p = RouteProcessor(outputs: 1, sampleRate: 48_000)
            p.setInputTrim(AppRoute.mixdownCompensation(deviceChannels: n), immediately: true)
            let k = 2 / Float(max(2, n))
            let block = 512
            let inL = UnsafeMutablePointer<Float>.allocate(capacity: block), out = UnsafeMutablePointer<Float>.allocate(capacity: block * 2)
            defer { inL.deallocate(); out.deallocate() }
            let bufs = AudioBufferList.allocate(maximumBuffers: 1); defer { free(bufs.unsafeMutablePointer) }
            var e = 0.0, ref = 0.0
            for b in 0..<200 {
                for f in 0..<block { inL[f] = Float(0.25 * sin(2 * .pi * 440 * Double(b * block + f) / 48_000)) * k }
                bufs[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(block * 8), mData: out)
                p.processInput(inL: inL, inR: inL, stride: 1, frames: block)
                p.writeOutput(0, buffers: bufs, layout: OutputLayout(buffers: [(0, 2)]), frames: block)
                p.endCycle(frames: block)
                if b >= 20 { for f in 0..<block { e += Double(out[2 * f] * out[2 * f]); let s = 0.25 * sin(2 * .pi * 440 * Double(b * block + f) / 48_000); ref += s * s } }
            }
            XCTAssertEqual(10 * log10(e / ref), 0, accuracy: 0.5, "\(n) channels: the route plays at the app's own level")
        }
    }

    // MARK: v2 fix round 2 — mono apps on multichannel devices (H3-mono)

    /// Folds `seconds` of a 440 Hz tone at −12 dBFS placed on the given device channels; returns RMS dB of left, right.
    func foldLevels(_ fold: ChannelFold, channels: Int, on: [Int: Float]) -> (Double, Double) {
        let n = 512, sr = 48_000.0
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: n * channels), l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { buf.deallocate(); l.deallocate(); r.deallocate() }
        var st = ChannelFold.State()
        var el = 0.0, er = 0.0, cnt = 0
        for b in 0..<200 {
            for f in 0..<n {
                let v = Float(0.25 * sin(2 * .pi * 440 * Double(b * n + f) / sr))
                for c in 0..<channels { buf[f * channels + c] = (on[c] ?? 0) * v }
            }
            fold.fold(buf, channels: channels, frames: n, sampleRate: sr, state: &st, outL: l, outR: r)
            if b >= 100 { for f in 0..<n { el += Double(l[f] * l[f]); er += Double(r[f] * r[f]) }; cnt += n }
        }
        return (10 * log10(max(el / Double(cnt), 1e-24)), 10 * log10(max(er / Double(cnt), 1e-24)))
    }

    func testFoldGivesMonoAndStereoAppsTheirOwnLevelOnMultichannelDevices() {
        let ref = 10 * log10(0.25 * 0.25 / 2)   // −15.05 dBFS: the tone on one channel of a stereo device
        let hdmi51: [UInt32] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                                kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        for (labels, n) in [(hdmi51, 6), (hdmi51 + Array(repeating: kAudioChannelLabel_Unknown, count: 10), 16), ([UInt32](), 16), ([UInt32](), 6)] {
            let fold = ChannelFold(labels: labels, channels: n)
            // a mono app: macOS puts it on the centre (channel 3) of a 5.1-labelled device (VM: BlackHole 6ch and 16ch)
            let mono = foldLevels(fold, channels: n, on: [2: 1])
            let stereo = foldLevels(fold, channels: n, on: [0: 1, 1: 1])
            let tag = "\(n) ch, \(labels.isEmpty ? "no labels" : "5.1 labels")"
            XCTAssertEqual(stereo.0, ref, accuracy: 0.5, "stereo app, \(tag)"); XCTAssertEqual(stereo.1, ref, accuracy: 0.5)
            if !labels.isEmpty {
                XCTAssertEqual(mono.0, ref, accuracy: 0.5, "mono app on the centre, \(tag)"); XCTAssertEqual(mono.1, ref, accuracy: 0.5)
            }
        }
        // real 5.1: the centre goes in at 0.707 next to sound on the front pair; LFE is left out; surrounds at 0.707
        let fold = ChannelFold(labels: hdmi51, channels: 6)
        let film = foldLevels(fold, channels: 6, on: [0: 1, 2: 1])
        XCTAssertEqual(film.0, 20 * log10(1.7071) + ref, accuracy: 0.3)
        let lfe = foldLevels(fold, channels: 6, on: [3: 1])
        XCTAssertLessThan(lfe.0, -200)
        let ls = foldLevels(fold, channels: 6, on: [4: 1])
        XCTAssertEqual(ls.0, ref - 3, accuracy: 0.3); XCTAssertLessThan(ls.1, -200)
    }

    /// Fix round v2-3 (N2): real 5.1 dialogue must not swell when the score drops away. A film: dialogue on the centre
    /// with music on L/R, then dialogue alone with the music 25 dB down, then with L/R digitally silent; the dialogue's
    /// level in the fold must stay put (it used to rise by 3 dB as soon as L/R were 20 dB under the centre).
    func testFoldDoesNotSwellFilmDialogueWhenTheMusicStops() {
        let hdmi51: [UInt32] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
                                kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let fold = ChannelFold(labels: hdmi51, channels: 6)
        let n = 512, sr = 48_000.0, ch = 6
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: n * ch), l = UnsafeMutablePointer<Float>.allocate(capacity: n), r = UnsafeMutablePointer<Float>.allocate(capacity: n)
        defer { buf.deallocate(); l.deallocate(); r.deallocate() }
        var st = ChannelFold.State()
        var b = 0
        /// dialogue level (1 kHz on the centre) in the left output over `seconds`, the last half measured
        func phase(music: Float, seconds: Double) -> Double {
            let blocks = Int(seconds * sr) / n
            var e = 0.0, cnt = 0
            for k in 0..<blocks {
                for f in 0..<n {
                    let t = Double(b * n + f) / sr
                    let dialogue = Float(0.1 * sin(2 * .pi * 1000 * t)), score = Float(0.1 * sin(2 * .pi * 300 * t)) * music
                    buf[f * ch] = score; buf[f * ch + 1] = score; buf[f * ch + 2] = dialogue
                    buf[f * ch + 3] = 0; buf[f * ch + 4] = 0; buf[f * ch + 5] = 0
                }
                fold.fold(buf, channels: ch, frames: n, sampleRate: sr, state: &st, outL: l, outR: r)
                b += 1
                if k >= blocks / 2 {
                    // the dialogue's share: correlate with the 1 kHz reference
                    var re = 0.0, im = 0.0
                    for f in 0..<n { let t = Double((b - 1) * n + f) / sr; re += Double(l[f]) * sin(2 * .pi * 1000 * t); im += Double(l[f]) * cos(2 * .pi * 1000 * t) }
                    e += (re * re + im * im) / Double(n * n) * 2; cnt += 1
                }
            }
            return 10 * log10(e / Double(cnt))
        }
        let withMusic = phase(music: 1, seconds: 2)
        let musicDown = phase(music: 0.056, seconds: 2)     // −25 dB
        let musicGone = phase(music: 0, seconds: 2)
        XCTAssertEqual(musicDown, withMusic, accuracy: 0.3, "dialogue level with the music 25 dB down")
        XCTAssertEqual(musicGone, withMusic, accuracy: 0.3, "dialogue level with L/R digitally silent")
        // a mono app (nothing but the centre from the start) keeps its full level, and so does a film's centre once
        // everything else has been silent for the 30-s hold
        var mono = ChannelFold.State()
        let one = UnsafeMutablePointer<Float>.allocate(capacity: n * ch); defer { one.deallocate() }
        one.initialize(repeating: 0, count: n * ch)
        for f in 0..<n { one[f * ch + 2] = 0.1 }
        for _ in 0..<100 { fold.fold(one, channels: ch, frames: n, sampleRate: sr, state: &mono, outL: l, outR: r) }
        XCTAssertEqual(mono.centre, 1, accuracy: 0.01)
        for _ in 0..<Int(31 * sr) / n { fold.fold(one, channels: ch, frames: n, sampleRate: sr, state: &st, outL: l, outR: r) }
        XCTAssertEqual(st.centre, 1, accuracy: 0.01)
    }
}
