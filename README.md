[![Soundmap for Mac. Mix your Mac, app by app. Free and open source, created by Workaholic Developers.](docs/images/soundmap-cover.png)](https://workaholicdevelopers.com/)

# Soundmap for Mac

**[Download Soundmap 2.1.0 for Mac](https://github.com/workaholicdevelopers/soundmap/releases/download/v2.1.0/Soundmap-2.1.0-build9.zip)** · [Release notes](https://github.com/workaholicdevelopers/soundmap/releases/tag/v2.1.0) · [Build from source](#build-from-source) · [MIT license](LICENSE)

Send your music to the desk speakers and keep a call in your headphones. Turn down a browser without turning down everything else. Soundmap is a free, open-source menu bar mixer by **[Workaholic Developers](https://workaholicdevelopers.com/)** for Intel and Apple silicon Macs running macOS 14.2 or later.

> [!IMPORTANT]
> Start at low volume, outside a call. A brief sound from a new player can get through mute. If you need silence or privacy, stop playback in the original app. [Read the limits](#known-limits) before relying on Soundmap.

## Get started

1. Download the signed, notarized ZIP above. Unzip it, move **Soundmap.app** to **Applications** and open it. Leave **Open at login** off while you try it.
2. Allow **System Audio Recording** when prompted. Soundmap needs this permission to process app audio on your Mac. You can skip the optional repair helper.
3. Play something. Click the Soundmap pin in the menu bar or press **⌥⌘S**. Move the slider beside an app and select its output.
4. Choose **Open Studio** for the mixer. Try **Desk Map** to drag an app to a display or an output. Save your favorite setup in **Scenes**.

<details>
<summary>Verify the download</summary>

From the folder containing the ZIP, run

```sh
shasum -a 256 Soundmap-2.1.0-build9.zip
```

The expected SHA-256 for version 2.1.0, build 9 is

```text
5428d422490aa3b9ae7141530402660260256a6b21c53d3c48308dac41cb5c7e
```

If the value differs, discard the file and download it again from this repository's release page.

</details>

## In Studio

| To do this | Open |
| --- | --- |
| Adjust a single app, compare its left and right levels, or fine-tune its EQ | **Mixer** |
| Make a sound follow its window or pin it to one output | **Desk Map** |
| Switch between setups for work, meetings and movies | **Scenes** |
| Name two similar monitors, test speakers, or adjust balance and delay | **Outputs** |
| Try spatial playback with headphones | **Space** |
| Check why a monitor has a picture but no sound | **Sound Doctor** |

[![Studio Mixer with an independent fader and output selector for each app. Example data.](docs/images/mixer.png)](docs/images/mixer.png)

## Permissions and removal

Soundmap processes audio locally. It uses the microphone for the input meter and can use camera or headphone motion for optional head tracking. You can skip those features. The iPhone remote is disabled in this version. Saved preferences, including your device names, stay on your Mac.

The optional repair helper lets **Sound Doctor** restart the Mac's sound service when you explicitly request a repair. That can interrupt audio across all apps. Wait until playback and calls have finished.

To stop Soundmap, right-click its menu bar icon and choose **Quit Soundmap**. To remove it and its helper, use **Open Studio → Settings → Privacy → Uninstall Soundmap**. Saved preferences and the repair counter remain.

## Known limits

- **Mute is best-effort.** A very short sound can start before a new player is detected. In a stress test with a new player every four seconds, 4 to 11 of 38 tones were audible in each run.
- Rapid output changes can cause gaps. If the engine pauses to protect the sound service, apps can play at their own volume on the default output. Check **History** for details.
- After a five-minute sound-service freeze, allow up to about ten seconds of silence after the service resumes.
- If the menu looks empty after recording, check **Open Studio → Mixer** for the player.

Build 9 was exercised on macOS 26.6.2 and 27.2 in virtual machines with virtual audio devices. Those tests do not establish behavior on every physical output, over Bluetooth or AirPlay, after sleep, or on older supported systems.

## Build from source

Use a Mac with full Xcode, a Swift 6 toolchain and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Swift packages are local.

```sh
git clone https://github.com/workaholicdevelopers/soundmap.git
cd soundmap
./scripts/build.sh
./scripts/test.sh
```

The build script produces a local ad-hoc signed application at `build/DerivedData/Build/Products/Release/Soundmap.app`. Neither script opens Soundmap. The test script uses a standalone XCTest bundle and skips live-device probes, external settings files and image generation.

The public tree has no distribution signing configuration. The helper and guardian validate signing identities, so use the signed release for normal use. Read [Contributing](CONTRIBUTING.md) before working on those components. The [v2.1.0 tag](https://github.com/workaholicdevelopers/soundmap/tree/v2.1.0) contains the public source for build 9, with synthetic fixtures and local build scripts.

## Join in

[Report an issue](https://github.com/workaholicdevelopers/soundmap/issues) · [Contribute](CONTRIBUTING.md) · [Report a security concern privately](SECURITY.md) · [Credits](THIRD_PARTY_NOTICES.md)

<a href="https://workaholicdevelopers.com/">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/logo-full-dark.png">
    <img src="docs/images/logo-full.png" width="140" alt="Workaholic Developers">
  </picture>
</a>

Created by **[Workaholic Developers](https://workaholicdevelopers.com/)**. Soundmap is free to use, modify and share under the [MIT license](LICENSE).
