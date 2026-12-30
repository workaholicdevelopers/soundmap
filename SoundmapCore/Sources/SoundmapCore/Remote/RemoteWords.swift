import Foundation

/// Fix round 4 (26 Dec), F2: what Settings says about the iPhone remote, in plain words (kept here so the words are
/// tested and the same wherever they show).
public enum RemoteWords {
    /// The status row under "Allow the iPhone remote".
    public static func status(running: Bool, port: UInt16, error: String?, phones: Int, codeShowing: Bool, macName: String) -> (title: String, detail: String) {
        if running {
            let name = macName.isEmpty ? "this Mac" : macName
            return ("Ready on port \(port)", codeShowing && phones == 0
                    ? "Shown to iPhones on this Wi-Fi as \"\(name)\" while the pairing code is on screen."
                    : "Shown to iPhones on this Wi-Fi as \"\(name)\".")
        }
        if let error { return ("Not ready yet", error) }
        if phones == 0 && !codeShowing {
            return ("Not on the network", "No iPhone is paired, so Soundmap is not listening and cannot be found on this Wi-Fi. Press Pair an iPhone to pair one.")
        }
        return ("Not ready yet", "Starting…")
    }

    public static let pairDetail = "Shows a 6-digit code on this Mac for two minutes. Pairing can only be started here, never from the iPhone or the network."

    public static let notEncryptedTitle = "The link to the iPhone is not encrypted"
    /// What the owner must know about the token (SPEC R11 says the same).
    public static let notEncryptedDetail = "Each paired iPhone proves itself with a key it got when it was paired. Someone who can read this Wi-Fi's traffic could copy that key and then do what that iPhone can: change volumes, mute, move apps between speakers and pick scenes, a few times a second. They cannot do anything else on this Mac. Use the remote on a Wi-Fi you trust. Remove takes an iPhone's key away at once; pair it again for a new one."
}
