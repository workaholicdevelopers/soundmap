# Contributing to Soundmap

Thank you for helping make per-app audio work well on more Macs. Soundmap is a Swift app from [Workaholic Developers](https://workaholicdevelopers.com/).

## Report a problem

Open an [issue](https://github.com/workaholicdevelopers/soundmap/issues) with the app version, macOS version, output type, what you expected, and the shortest steps that reproduce the problem. For intermittent audio, include the duration and whether a player started or disappeared. Replace device names with labels like “USB headset” and “Display A”.

Keep settings, serial numbers, hardware identifiers, pairing details, recordings and logs off public issues. If you found a security problem, use the [private reporting instructions](SECURITY.md).

## Work on the code

Use full Xcode with Swift 6 and install XcodeGen, for example with `brew install xcodegen`. From a clean checkout run

```sh
./scripts/build.sh
./scripts/test.sh
./scripts/test.sh -only-testing:SoundmapTests/ShortHelperTests
```

Run `xcodegen generate` to open the project in Xcode. Edit [project.yml](project.yml) when changing targets. The generated Xcode project stays local.

| Folder | Responsibility |
| --- | --- |
| [Mac/App](Mac/App) | Menu bar app, windows, hotkeys, permissions and guardian |
| [Mac/UI](Mac/UI) | SwiftUI panels and Studio |
| [SoundmapCore/Sources](SoundmapCore/Sources) | Audio, routing, settings, devices, diagnostics and protocol code |
| [Helper](Helper) | Optional privileged repair service |
| [Tests/SoundmapTests](Tests/SoundmapTests) | Standalone tests with fake devices, engines and settings |
| [docs](docs) | Static, local product overview. Open `docs/index.html` in a browser. |

## Test carefully

- Cover bugs with a failing test, then verify the fix. Include which tests you ran in the pull request.
- Use [synthetic fixtures](Tests/Fixtures) for examples and offscreen previews. Run screenshot generation only in a disposable checkout. The optional icon test writes to the source asset catalog.
- Keep the test bundle unhosted. The scripts explicitly turn off live probes and settings imports. Test real routing, recovery and service repairs on a dedicated test Mac or VM with virtual outputs.
- Use a local ad-hoc build for compilation and tests. Debug builds enable local testing commands. Do not distribute them.
- The signed app, guardian and optional privileged helper rely on signature checks. The public [identity configuration](SoundmapCore/Sources/SoundmapCore/Doctor/HelperXPC.swift) intentionally has an unconfigured team. A distributor needs their own identifiers and signing configuration across the app, helper and launch service. Keep these changes local. Never disable the identity checks.
- Keep the iPhone remote disabled for this version. Its protocol tests use simulated peers.

Before submitting, review `git diff --cached`, run `git diff --cached --check` and scan staged changes for secrets. Keep builds, signing files and local data out of commits. Contributions use the [MIT license](LICENSE).
