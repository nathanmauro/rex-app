import Foundation

/// Host URLs a build ships with. They come from the gitignored `ios/Config/Local.xcconfig`
/// through Info.plist build-setting substitution, so a fresh clone ships none and the user enters
/// them in Settings.
enum HostDefaults {
    /// Tailnet bridge URL (`REX_DEFAULT_BRIDGE_URL`); empty when the build has none.
    static let tailnetBridgeURL = infoString("RexDefaultBridgeURL")

    /// Rex Server tsnet URL (`REX_DEFAULT_DIRECT_REX_URL`); empty when the build has none.
    static let directRexURL = infoString("RexDefaultDirectRexURL")

    private static func infoString(_ key: String) -> String {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""

        return value.trimmingCharacters(in: .whitespaces)
    }
}
