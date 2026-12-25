import Foundation

/// The features that are not final yet, one case each. They are there in beta builds (a version with
/// a suffix, e.g. 2.1.0-b1) and in Debug builds; in a stable build nothing shows or opens them.
/// Taking a case out, and with it the checks that no longer compile, makes the feature final.
enum BetaFeature {
    case dualDeck
    /// The socket `vjdeckctl` talks to (`AgentSocketServer`).
    case agentCLI

    var isEnabled: Bool { Self.areEnabled }

    private static let areEnabled = areEnabled(
        inVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    )

    static func areEnabled(inVersion version: String) -> Bool {
        #if DEBUG
        true
        #else
        !AppUpdater.isStableVersion(version)
        #endif
    }
}
