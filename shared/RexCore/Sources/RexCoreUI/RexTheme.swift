import RexCore
import SwiftUI

#if canImport(UIKit)
    import UIKit
#endif
#if canImport(AppKit)
    import AppKit
#endif

public struct RexRGB: Equatable, Hashable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(hex: UInt32) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
    }

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", r, g, b)
    }

    public func hexString(opacity: Double) -> String {
        let clamped = max(0.0, min(1.0, opacity))
        let alpha = UInt8((clamped * 255.0).rounded())
        return String(format: "#%02X%02X%02X%02X", r, g, b, alpha)
    }

    public var color: Color {
        Color(
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0
        )
    }

    public func color(opacity: Double) -> Color {
        color.opacity(opacity)
    }

    #if canImport(UIKit)
        public var uiColor: UIColor {
            UIColor(
                red: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    #endif

    #if canImport(AppKit)
        public var nsColor: NSColor {
            NSColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    #endif
}

private struct RexThemeSpec: Equatable, Sendable {
    let id: RexThemeID
    let isLight: Bool

    let bg: RexRGB
    let bgPanel: RexRGB
    let bgElevated: RexRGB
    let bgHover: RexRGB
    let bgInput: RexRGB
    let border: RexRGB
    let borderStrong: RexRGB

    let text: RexRGB
    let textDim: RexRGB
    let textStrong: RexRGB

    let accent: RexRGB
    let accentTintAlpha: Double
    let primary: RexRGB
    let primaryText: RexRGB

    let statusIdle: RexRGB
    let statusWorking: RexRGB
    let statusWorkingTintAlpha: Double
    let statusBlocked: RexRGB
    let statusBlockedTintAlpha: Double
    let statusError: RexRGB
    let statusErrorTintAlpha: Double
    let statusDone: RexRGB
    let statusDoneTintAlpha: Double

    let scrim: RexRGB
    let scrimAlpha: Double

    let termBg: RexRGB
    let termFg: RexRGB
    let termCursor: RexRGB
    let termSelection: RexRGB
    let termFind: RexRGB
    let termFindCurrent: RexRGB

    let ansi16: [RexRGB]

    func agentRGB(for agent: AgentKind) -> RexRGB {
        if isLight {
            switch agent {
            case .claude: RexRGB(hex: 0xA8501F)
            case .codex: RexRGB(hex: 0x3F3F47)
            case .agy: RexRGB(hex: 0x5B42B0)
            case .shell: RexRGB(hex: 0x5F5B56)
            }
        } else {
            switch agent {
            case .claude: RexRGB(hex: 0xD9926F)
            case .codex: RexRGB(hex: 0xC8C8D0)
            case .agy: RexRGB(hex: 0xA894E6)
            case .shell: RexRGB(hex: 0x7E8291)
            }
        }
    }

    func agentTintAlpha(for agent: AgentKind) -> Double {
        if isLight {
            switch agent {
            case .claude: 0.12
            case .codex: 0.10
            case .agy: 0.12
            case .shell: 0.10
            }
        } else {
            switch agent {
            case .claude: 0.16
            case .codex: 0.13
            case .agy: 0.15
            case .shell: 0.14
            }
        }
    }
}

public struct RexTheme: Equatable, Sendable {
    public let id: RexThemeID
    public let isLight: Bool

    public let bg: Color
    public let bgPanel: Color
    public let bgElevated: Color
    public let bgHover: Color
    public let bgInput: Color
    public let border: Color
    public let borderStrong: Color

    public let text: Color
    public let textDim: Color
    public let textStrong: Color

    public let accent: Color
    public let accentTint: Color
    public let primary: Color
    public let primaryText: Color

    public let statusIdle: Color
    public let statusWorking: Color
    public let statusWorkingTint: Color
    public let statusBlocked: Color
    public let statusBlockedTint: Color
    public let statusError: Color
    public let statusErrorTint: Color
    public let statusDone: Color
    public let statusDoneTint: Color

    public let scrim: Color

    public let termBgRGB: RexRGB
    public let termFgRGB: RexRGB
    public let termCursorRGB: RexRGB
    public let termSelectionRGB: RexRGB
    public let termCursor: Color
    public let termSelection: Color
    public let termFind: Color
    public let termFindCurrent: Color

    public let ansi16: [RexRGB]

    private let spec: RexThemeSpec

    private init(spec: RexThemeSpec) {
        self.spec = spec
        self.id = spec.id
        self.isLight = spec.isLight

        self.bg = spec.bg.color
        self.bgPanel = spec.bgPanel.color
        self.bgElevated = spec.bgElevated.color
        self.bgHover = spec.bgHover.color
        self.bgInput = spec.bgInput.color
        self.border = spec.border.color
        self.borderStrong = spec.borderStrong.color

        self.text = spec.text.color
        self.textDim = spec.textDim.color
        self.textStrong = spec.textStrong.color

        self.accent = spec.accent.color
        self.accentTint = spec.accent.color(opacity: spec.accentTintAlpha)
        self.primary = spec.primary.color
        self.primaryText = spec.primaryText.color

        self.statusIdle = spec.statusIdle.color
        self.statusWorking = spec.statusWorking.color
        self.statusWorkingTint = spec.statusWorking.color(opacity: spec.statusWorkingTintAlpha)
        self.statusBlocked = spec.statusBlocked.color
        self.statusBlockedTint = spec.statusBlocked.color(opacity: spec.statusBlockedTintAlpha)
        self.statusError = spec.statusError.color
        self.statusErrorTint = spec.statusError.color(opacity: spec.statusErrorTintAlpha)
        self.statusDone = spec.statusDone.color
        self.statusDoneTint = spec.statusDone.color(opacity: spec.statusDoneTintAlpha)

        self.scrim = spec.scrim.color(opacity: spec.scrimAlpha)

        self.termBgRGB = spec.termBg
        self.termFgRGB = spec.termFg
        self.termCursorRGB = spec.termCursor
        self.termSelectionRGB = spec.termSelection
        self.termCursor = spec.termCursor.color
        self.termSelection = spec.termSelection.color
        self.termFind = spec.termFind.color
        self.termFindCurrent = spec.termFindCurrent.color
        self.ansi16 = spec.ansi16
    }

    public var termBg: Color { termBgRGB.color }
    public var termFg: Color { termFgRGB.color }

    public var swatchColors: [Color] {
        [bg, bgPanel, accent, statusWorking, statusBlocked, statusDone]
    }

    /// Single source of truth for CSS custom properties injected into the macOS `WKWebView`
    /// lens shell (§3.5). Every value is a validated `#RRGGBB` or `#RRGGBBAA` hex string derived
    /// from the exact same `RexRGB` spec backing SwiftUI colors.
    public var cssVariables: [String: String] {
        var vars: [String: String] = [
            "--rex-bg": spec.bg.hexString,
            "--rex-bg-panel": spec.bgPanel.hexString,
            "--rex-bg-elevated": spec.bgElevated.hexString,
            "--rex-bg-hover": spec.bgHover.hexString,
            "--rex-bg-input": spec.bgInput.hexString,
            "--rex-border": spec.border.hexString,
            "--rex-border-strong": spec.borderStrong.hexString,
            "--rex-text": spec.text.hexString,
            "--rex-text-dim": spec.textDim.hexString,
            "--rex-text-strong": spec.textStrong.hexString,
            "--rex-accent": spec.accent.hexString,
            "--rex-accent-tint": spec.accent.hexString(opacity: spec.accentTintAlpha),
            "--rex-primary": spec.primary.hexString,
            "--rex-primary-text": spec.primaryText.hexString,
            "--rex-status-idle": spec.statusIdle.hexString,
            "--rex-status-working": spec.statusWorking.hexString,
            "--rex-status-working-tint": spec.statusWorking.hexString(
                opacity: spec.statusWorkingTintAlpha
            ),
            "--rex-status-blocked": spec.statusBlocked.hexString,
            "--rex-status-blocked-tint": spec.statusBlocked.hexString(
                opacity: spec.statusBlockedTintAlpha
            ),
            "--rex-status-error": spec.statusError.hexString,
            "--rex-status-error-tint": spec.statusError.hexString(
                opacity: spec.statusErrorTintAlpha
            ),
            "--rex-status-done": spec.statusDone.hexString,
            "--rex-status-done-tint": spec.statusDone.hexString(
                opacity: spec.statusDoneTintAlpha
            ),
            "--rex-scrim": spec.scrim.hexString(opacity: spec.scrimAlpha),
            "--rex-term-bg": spec.termBg.hexString,
            "--rex-term-fg": spec.termFg.hexString,
            "--rex-term-cursor": spec.termCursor.hexString,
            "--rex-term-selection": spec.termSelection.hexString,
            "--rex-term-find": spec.termFind.hexString,
            "--rex-term-find-current": spec.termFindCurrent.hexString,
        ]

        for agent in AgentKind.allCases {
            let rgb = spec.agentRGB(for: agent)
            let alpha = spec.agentTintAlpha(for: agent)
            vars["--rex-agent-\(agent.rawValue)"] = rgb.hexString
            vars["--rex-agent-\(agent.rawValue)-tint"] = rgb.hexString(opacity: alpha)
        }

        for (index, rgb) in ansi16.enumerated() {
            vars["--rex-ansi-\(index)"] = rgb.hexString
        }

        return vars
    }

    public static func isValidCSSHex(_ value: String) -> Bool {
        value.range(of: #"^#[0-9A-Fa-f]{6}(?:[0-9A-Fa-f]{2})?$"#, options: .regularExpression)
            != nil
    }

    public func statusColor(for state: BlockState) -> Color {
        switch state {
        case .blocked: statusBlocked
        case .error: statusError
        case .working: statusWorking
        case .done: statusDone
        case .idle: statusIdle
        }
    }

    public func statusTint(for state: BlockState) -> Color {
        switch state {
        case .blocked: statusBlockedTint
        case .error: statusErrorTint
        case .working: statusWorkingTint
        case .done: statusDoneTint
        case .idle: bgElevated
        }
    }

    public func agentColor(for agent: AgentKind) -> Color {
        spec.agentRGB(for: agent).color
    }

    public func agentTint(for agent: AgentKind) -> Color {
        spec.agentRGB(for: agent).color(opacity: spec.agentTintAlpha(for: agent))
    }

    public static func resolve(_ id: RexThemeID) -> RexTheme {
        switch id {
        case .charcoal: charcoal
        case .oled: oled
        case .tokyoNight: tokyoNight
        case .light: light
        }
    }

    public static let charcoalAnsi: [RexRGB] = [
        RexRGB(hex: 0x1F1F23), RexRGB(hex: 0xE5534B), RexRGB(hex: 0x9BBF7F), RexRGB(hex: 0xD6B25E),
        RexRGB(hex: 0x5B9DFF), RexRGB(hex: 0xB89BF2), RexRGB(hex: 0x63C5CE), RexRGB(hex: 0xD4D4D8),
        RexRGB(hex: 0x6A6A75), RexRGB(hex: 0xF0857A), RexRGB(hex: 0xB2D497), RexRGB(hex: 0xE6C87A),
        RexRGB(hex: 0x85B7FF), RexRGB(hex: 0xCEB8F8), RexRGB(hex: 0x89DCE3), RexRGB(hex: 0xF4F4F5),
    ]

    public static let tokyoNightAnsi: [RexRGB] = [
        RexRGB(hex: 0x15161E), RexRGB(hex: 0xF7768E), RexRGB(hex: 0x9ECE6A), RexRGB(hex: 0xE0AF68),
        RexRGB(hex: 0x7AA2F7), RexRGB(hex: 0xBB9AF7), RexRGB(hex: 0x7DCFFF), RexRGB(hex: 0xA9B1D6),
        RexRGB(hex: 0x565F89), RexRGB(hex: 0xFF899D), RexRGB(hex: 0xB9F27C), RexRGB(hex: 0xF2C97D),
        RexRGB(hex: 0x8DB0FF), RexRGB(hex: 0xCAAEFB), RexRGB(hex: 0xA4DAFF), RexRGB(hex: 0xE2E8FF),
    ]

    public static let lightAnsi: [RexRGB] = [
        RexRGB(hex: 0x242424), RexRGB(hex: 0xB3261E), RexRGB(hex: 0x22743A), RexRGB(hex: 0x8A5300),
        RexRGB(hex: 0x0B6E8A), RexRGB(hex: 0x6F42C1), RexRGB(hex: 0x0F6F74), RexRGB(hex: 0x5F5B56),
        RexRGB(hex: 0x4E4B47), RexRGB(hex: 0xC92D24), RexRGB(hex: 0x277D3F), RexRGB(hex: 0x9F6100),
        RexRGB(hex: 0x1A7391), RexRGB(hex: 0x7F52D1), RexRGB(hex: 0x13767E), RexRGB(hex: 0x111111),
    ]

    public static let charcoal = RexTheme(
        spec: RexThemeSpec(
            id: .charcoal,
            isLight: false,
            bg: RexRGB(hex: 0x0F0F11),
            bgPanel: RexRGB(hex: 0x17171A),
            bgElevated: RexRGB(hex: 0x1F1F23),
            bgHover: RexRGB(hex: 0x29292E),
            bgInput: RexRGB(hex: 0x141416),
            border: RexRGB(hex: 0x29292E),
            borderStrong: RexRGB(hex: 0x3A3A41),
            text: RexRGB(hex: 0xD4D4D8),
            textDim: RexRGB(hex: 0x93939C),
            textStrong: RexRGB(hex: 0xF4F4F5),
            accent: RexRGB(hex: 0x5B9DFF),
            accentTintAlpha: 0.14,
            primary: RexRGB(hex: 0x4A8DF0),
            primaryText: RexRGB(hex: 0x071222),
            statusIdle: RexRGB(hex: 0x6A6A75),
            statusWorking: RexRGB(hex: 0xD6B25E),
            statusWorkingTintAlpha: 0.14,
            statusBlocked: RexRGB(hex: 0xF0857A),
            statusBlockedTintAlpha: 0.14,
            statusError: RexRGB(hex: 0xE5534B),
            statusErrorTintAlpha: 0.16,
            statusDone: RexRGB(hex: 0x9BBF7F),
            statusDoneTintAlpha: 0.14,
            scrim: RexRGB(hex: 0x000000),
            scrimAlpha: 0.60,
            termBg: RexRGB(hex: 0x17171A),
            termFg: RexRGB(hex: 0xD4D4D8),
            termCursor: RexRGB(hex: 0xD4D4D8),
            termSelection: RexRGB(hex: 0x3A3A41),
            termFind: RexRGB(hex: 0x5C4C1C),
            termFindCurrent: RexRGB(hex: 0xD6B25E),
            ansi16: charcoalAnsi
        )
    )

    public static let oled = RexTheme(
        spec: RexThemeSpec(
            id: .oled,
            isLight: false,
            bg: RexRGB(hex: 0x000000),
            bgPanel: RexRGB(hex: 0x000000),
            bgElevated: RexRGB(hex: 0x0A0A0C),
            bgHover: RexRGB(hex: 0x161619),
            bgInput: RexRGB(hex: 0x050507),
            border: RexRGB(hex: 0x242736),
            borderStrong: RexRGB(hex: 0x4A5172),
            text: RexRGB(hex: 0xD8DDF2),
            textDim: RexRGB(hex: 0x9BA3C7),
            textStrong: RexRGB(hex: 0xF4F6FF),
            accent: RexRGB(hex: 0x7AA2F7),
            accentTintAlpha: 0.14,
            primary: RexRGB(hex: 0x7AA2F7),
            primaryText: RexRGB(hex: 0x070B14),
            statusIdle: RexRGB(hex: 0x697196),
            statusWorking: RexRGB(hex: 0xE0AF68),
            statusWorkingTintAlpha: 0.14,
            statusBlocked: RexRGB(hex: 0xFC7A92),
            statusBlockedTintAlpha: 0.14,
            statusError: RexRGB(hex: 0xF7596E),
            statusErrorTintAlpha: 0.16,
            statusDone: RexRGB(hex: 0x9ECE6A),
            statusDoneTintAlpha: 0.14,
            scrim: RexRGB(hex: 0x000000),
            scrimAlpha: 0.72,
            termBg: RexRGB(hex: 0x000000),
            termFg: RexRGB(hex: 0xD8DDF2),
            termCursor: RexRGB(hex: 0xC0CAF5),
            termSelection: RexRGB(hex: 0x2D3650),
            termFind: RexRGB(hex: 0x5C4C1C),
            termFindCurrent: RexRGB(hex: 0xE0AF68),
            ansi16: charcoalAnsi
        )
    )

    public static let tokyoNight = RexTheme(
        spec: RexThemeSpec(
            id: .tokyoNight,
            isLight: false,
            bg: RexRGB(hex: 0x1A1B26),
            bgPanel: RexRGB(hex: 0x1A1B26),
            bgElevated: RexRGB(hex: 0x24283B),
            bgHover: RexRGB(hex: 0x292E42),
            bgInput: RexRGB(hex: 0x161722),
            border: RexRGB(hex: 0x414868),
            borderStrong: RexRGB(hex: 0x565F89),
            text: RexRGB(hex: 0xC0CAF5),
            textDim: RexRGB(hex: 0xA9B1D6),
            textStrong: RexRGB(hex: 0xE2E8FF),
            accent: RexRGB(hex: 0x7AA2F7),
            accentTintAlpha: 0.13,
            primary: RexRGB(hex: 0x7AA2F7),
            primaryText: RexRGB(hex: 0x1A1B26),
            statusIdle: RexRGB(hex: 0x697196),
            statusWorking: RexRGB(hex: 0xE0AF68),
            statusWorkingTintAlpha: 0.14,
            statusBlocked: RexRGB(hex: 0xFC7A92),
            statusBlockedTintAlpha: 0.14,
            statusError: RexRGB(hex: 0xF7768E),
            statusErrorTintAlpha: 0.16,
            statusDone: RexRGB(hex: 0x9ECE6A),
            statusDoneTintAlpha: 0.14,
            scrim: RexRGB(hex: 0x1A1B26),
            scrimAlpha: 0.55,
            termBg: RexRGB(hex: 0x1A1B26),
            termFg: RexRGB(hex: 0xC0CAF5),
            termCursor: RexRGB(hex: 0xC0CAF5),
            termSelection: RexRGB(hex: 0x2D3650),
            termFind: RexRGB(hex: 0x4E4420),
            termFindCurrent: RexRGB(hex: 0xE0AF68),
            ansi16: tokyoNightAnsi
        )
    )

    public static let light = RexTheme(
        spec: RexThemeSpec(
            id: .light,
            isLight: true,
            bg: RexRGB(hex: 0xF2F2F0),
            bgPanel: RexRGB(hex: 0xFAFAF9),
            bgElevated: RexRGB(hex: 0xEFEFED),
            bgHover: RexRGB(hex: 0xE6E6E3),
            bgInput: RexRGB(hex: 0xFFFFFF),
            border: RexRGB(hex: 0xDCDCD8),
            borderStrong: RexRGB(hex: 0xC4C4BF),
            text: RexRGB(hex: 0x242424),
            textDim: RexRGB(hex: 0x5F5B56),
            textStrong: RexRGB(hex: 0x111111),
            accent: RexRGB(hex: 0x1D63DC),
            accentTintAlpha: 0.10,
            primary: RexRGB(hex: 0x1D63DC),
            primaryText: RexRGB(hex: 0xFAFAF9),
            statusIdle: RexRGB(hex: 0x5F5B56),
            statusWorking: RexRGB(hex: 0x8A5300),
            statusWorkingTintAlpha: 0.12,
            statusBlocked: RexRGB(hex: 0xB3261E),
            statusBlockedTintAlpha: 0.12,
            statusError: RexRGB(hex: 0x9E1C1C),
            statusErrorTintAlpha: 0.13,
            statusDone: RexRGB(hex: 0x22743A),
            statusDoneTintAlpha: 0.12,
            scrim: RexRGB(hex: 0x141414),
            scrimAlpha: 0.35,
            termBg: RexRGB(hex: 0xFAFAF9),
            termFg: RexRGB(hex: 0x242424),
            termCursor: RexRGB(hex: 0x242424),
            termSelection: RexRGB(hex: 0xDEDAD3),
            termFind: RexRGB(hex: 0xF2DF9B),
            termFindCurrent: RexRGB(hex: 0x8A5300),
            ansi16: lightAnsi
        )
    )
}

public enum RexMetrics {
    public static let space1: CGFloat = 4
    public static let space2: CGFloat = 8
    public static let space3: CGFloat = 12
    public static let space4: CGFloat = 16
    public static let space5: CGFloat = 20
    public static let space6: CGFloat = 24

    public static let radiusSm: CGFloat = 6
    public static let radiusMd: CGFloat = 8
    public static let radiusLg: CGFloat = 12
    public static let radiusXl: CGFloat = 16
    public static let radiusPill: CGFloat = 999

    public static let headerHeight: CGFloat = 52
    public static let touchTargetMin: CGFloat = 44
    public static let promptRowHeight: CGFloat = 48
    public static let inlinePromptBarHeight: CGFloat = 52
    public static let terminalRightGutter: CGFloat = 44
    public static let agentMarkSize: CGFloat = 28
    public static let statusDotSize: CGFloat = 8
    public static let hairline: CGFloat = 1
    public static let sidebarWidth: CGFloat = 380

    public static let durFast: Double = 0.12
    public static let durBase: Double = 0.18
    public static let durBreathe: Double = 2.0
}

extension Color {
    public init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, opacity: opacity)
    }
}

private struct RexThemeKey: EnvironmentKey {
    static let defaultValue: RexTheme = .charcoal
}

extension EnvironmentValues {
    public var rexTheme: RexTheme {
        get { self[RexThemeKey.self] }
        set { self[RexThemeKey.self] = newValue }
    }
}
