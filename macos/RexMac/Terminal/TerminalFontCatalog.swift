import AppKit
import Foundation

/// Discovers installed fixed-pitch font families and resolves saved terminal font preferences
/// safely without mutating `UserDefaults` when a configured family is absent.
public enum TerminalFontCatalog {
    public static let defaultFamily = "Menlo"
    public static let defaultPointSize: CGFloat = 14.0
    public static let sfMonoSentinel = "SF Mono (System)"
    public static let jetBrainsMonoNerdFamily = "JetBrainsMono Nerd Font Mono"

    /// Installed fixed-pitch family names with `Menlo`, `SF Mono (System)`, and
    /// `JetBrainsMono Nerd Font Mono` (when installed) pinned at the top.
    public static func availableFamilies(fontManager: NSFontManager = .shared) -> [String] {
        let fontNames = fontManager.availableFontNames(with: .fixedPitchFontMask) ?? []
        var installed = Set<String>()
        for name in fontNames {
            guard !name.hasPrefix("."),
                let family = NSFont(name: name, size: defaultPointSize)?.familyName,
                !family.isEmpty,
                !family.hasPrefix(".")
            else {
                continue
            }
            installed.insert(family)
        }
        return orderedFamilies(fromInstalled: installed)
    }

    static func orderedFamilies(fromInstalled installed: Set<String>) -> [String] {
        var remaining = installed
        var ordered: [String] = []

        ordered.append(defaultFamily)
        remaining.remove(defaultFamily)

        ordered.append(sfMonoSentinel)
        remaining.remove(sfMonoSentinel)

        if remaining.remove(jetBrainsMonoNerdFamily) != nil {
            ordered.append(jetBrainsMonoNerdFamily)
        }

        let sortedRest = remaining.sorted { lhs, rhs in
            lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
        ordered.append(contentsOf: sortedRest)
        return ordered
    }

    /// Resolves `family` -> `Menlo` -> `NSFont.monospacedSystemFont(ofSize:weight:.regular)`.
    /// Always uses the system monospaced API for `sfMonoSentinel` (never `NSFont(name: "SFMono-Regular")`).
    public static func resolveFont(
        family: String,
        size: CGFloat,
        fontManager: NSFontManager = .shared
    ) -> NSFont {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == sfMonoSentinel {
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        if !trimmed.isEmpty,
            let match = lookupInstalledFont(named: trimmed, size: size, fontManager: fontManager)
        {
            return match
        }
        if let menlo = lookupInstalledFont(
            named: defaultFamily, size: size, fontManager: fontManager)
        {
            return menlo
        }
        return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    public static func isAvailable(
        family: String,
        in available: [String]? = nil,
        fontManager: NSFontManager = .shared
    ) -> Bool {
        let trimmed = family.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == sfMonoSentinel {
            return true
        }
        let families = available ?? availableFamilies(fontManager: fontManager)
        if families.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return true
        }
        return lookupInstalledFont(named: trimmed, size: defaultPointSize, fontManager: fontManager)
            != nil
    }

    private static func lookupInstalledFont(
        named name: String,
        size: CGFloat,
        fontManager: NSFontManager
    ) -> NSFont? {
        if let byFamily = fontManager.font(withFamily: name, traits: [], weight: 5, size: size),
            byFamily.familyName?.caseInsensitiveCompare(name) == .orderedSame
        {
            return byFamily
        }
        // Reject `SFMono-Regular` lookup explicitly; `sfMonoSentinel` uses the system mono API.
        guard name.caseInsensitiveCompare("SFMono-Regular") != .orderedSame else {
            return nil
        }
        return NSFont(name: name, size: size)
    }
}
