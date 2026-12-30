import Foundation

/// Fix round 5 (26 Dec 2026): the iPhone remote is switched OFF in this version of Soundmap, and nothing can turn it
/// on. The paired-client path still needs further testing before a future release.
///
/// `available` is a constant that is compiled in. No setting, file, command-line argument, environment variable or
/// test command can change it in the app that ships. While it is false:
///   - the app does not even make a `RemoteServer`; one that is made with `available: false` never listens, never
///     opens a port, never advertises itself on the network, and never shows a pairing code (`start`, `sync` and
///     `startPairing` do nothing);
///   - Settings shows ONE line in place of the switch, the "Pair an iPhone" button and the list of phones
///     (`offLine`); no pairing window can open; onboarding does not mention the remote;
///   - `remoteEnabled` and `pairedPhones` in settings.json are read, kept and written back as they are, and never
///     used: nothing is lost for the version that brings the remote back.
/// The remote's own code and its unit tests stay; the tests make their server with `available: true`.
public enum RemoteFeature {
    /// THE switch.
    public static let available = false

    /// THE RELEASE CHECK. The versions of Soundmap (as in `project.yml`, MARKETING_VERSION) that are released WITH
    /// the iPhone remote. `available` may only be true in a version that is listed here; the unit test
    /// `Round5RemoteOffTests.testTheRemoteCannotShipSwitchedOnByAccident` fails otherwise. So switching the remote
    /// back on takes two deliberate changes in this file, not one.
    public static let versionsReleasedWithTheRemote: [String] = []

    /// What Settings says in place of the remote's switch, button and list.
    public static let offLine = "The iPhone remote is switched off in this version of Soundmap."
}
