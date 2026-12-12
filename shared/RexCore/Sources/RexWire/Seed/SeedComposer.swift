import Foundation
import RexTerminalKit

/// Composite key distinguishing ANSI (`CSI n h`) and DEC private (`CSI ? n h`) modes.
///
/// Confirmed empirically by P6: rev 37 `terminal.modes` collides on BOTH `4`
/// (ANSI `insert` vs DEC `slow_scroll`) and `12` (ANSI `send_receive_mode` vs DEC `cursor_blinking`).
public struct TerminalModeKey: Hashable, Sendable {
    public let ansi: Bool
    public let number: Int

    public init(ansi: Bool, number: Int) {
        self.ansi = ansi
        self.number = number
    }

    public static func dec(_ number: Int) -> TerminalModeKey {
        TerminalModeKey(ansi: false, number: number)
    }

    public static func ansi(_ number: Int) -> TerminalModeKey {
        TerminalModeKey(ansi: true, number: number)
    }
}

/// Single entry returned by `com.superlogical.terminal.modes`.
public struct TerminalModeEntry: Codable, Equatable, Hashable, Sendable {
    public let name: String?
    public let number: Int
    public let ansi: Bool
    public let set: Bool
    public let isDefault: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case number
        case ansi
        case set
        case isDefault = "default"
    }

    public init(
        name: String? = nil,
        number: Int,
        ansi: Bool = false,
        set: Bool,
        isDefault: Bool? = nil
    ) {
        self.name = name
        self.number = number
        self.ansi = ansi
        self.set = set
        self.isDefault = isDefault
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name)
        self.number = try container.decode(Int.self, forKey: .number)
        // Rev 37 omits `ansi` for DEC private modes and emits `ansi: true` for ANSI modes.
        self.ansi = try container.decodeIfPresent(Bool.self, forKey: .ansi) ?? false
        self.set = try container.decode(Bool.self, forKey: .set)
        self.isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault)
    }

    public var key: TerminalModeKey {
        TerminalModeKey(ansi: ansi, number: number)
    }
}

/// Output payload returned by `com.superlogical.terminal.modes`.
public struct TerminalModesSnapshot: Codable, Equatable, Sendable {
    public let screen: String
    public let modes: [TerminalModeEntry]

    public init(screen: String = "primary", modes: [TerminalModeEntry] = []) {
        self.screen = screen
        self.modes = modes
    }

    public var isAlternateScreen: Bool {
        screen == "alternate"
    }
}

/// Confirmed P5 request arguments for `com.superlogical.terminal.format`.
///
/// NOTE: There is NO `lines` parameter in rev 37 (silently ignored at runtime).
/// Bound payload size via `maxBytes` (clamped ≤ `983_040`) and halve on `too_large`.
public struct TerminalFormatArgs: Encodable, Equatable, Sendable {
    public let format: String
    public let unwrap: Bool
    public let maxBytes: Int
    public let extraCursor: Bool
    public let extraScrollingRegion: Bool
    public let extraStyle: Bool
    public let extraKittyKeyboard: Bool
    public let extraModes: Bool

    enum CodingKeys: String, CodingKey {
        case format
        case unwrap
        case maxBytes = "max_bytes"
        case extraCursor = "extra_cursor"
        case extraScrollingRegion = "extra_scrolling_region"
        case extraStyle = "extra_style"
        case extraKittyKeyboard = "extra_kitty_keyboard"
        case extraModes = "extra_modes"
    }

    public init(
        maxBytes: Int = RexWireModule.defaultFormatMaxBytes,
        unwrap: Bool = true
    ) {
        let clamped = min(RexWireModule.defaultFormatMaxBytes, max(1, maxBytes))
        self.format = "vt"
        self.unwrap = unwrap
        self.maxBytes = clamped
        self.extraCursor = true
        self.extraScrollingRegion = true
        self.extraStyle = true
        self.extraKittyKeyboard = true
        // Leave `extra_modes` false so SeedComposer controls the safe allowlist epilogue.
        self.extraModes = false
    }

    /// Returns the next halved `max_bytes` value on `too_large`, or `nil` once below `minFormatMaxBytes`.
    public static func nextHalvedMaxBytes(
        from current: Int,
        minimum: Int = RexWireModule.minFormatMaxBytes
    ) -> Int? {
        guard current > minimum else { return nil }
        return max(minimum, current / 2)
    }
}

/// Confirmed P5 output payload for `com.superlogical.terminal.format`.
public struct TerminalFormatResult: Codable, Equatable, Sendable {
    public let content: String
    public let id: Int?
    public let total: Int?
    public let eof: Bool?

    public init(content: String, id: Int? = nil, total: Int? = nil, eof: Bool? = nil) {
        self.content = content
        self.id = id
        self.total = total
        self.eof = eof
    }

    /// Rev 37 omits `eof` when output is truncated into a blob; check `id != nil`.
    public var isTruncated: Bool {
        id != nil
    }
}

/// Classification result pairing a VT seed's display `fidelity` with its explicit `wasQuiet` flag.
///
/// Keeping `wasQuiet` orthogonal ensures non-quiet alternate-screen seeds still trigger automatic
/// resync even though their fidelity label is `.approximate(.altScreen)`.
public struct SeedFidelityResult: Equatable, Hashable, Sendable {
    public let fidelity: TerminalFidelity
    public let wasQuiet: Bool

    public init(fidelity: TerminalFidelity, wasQuiet: Bool) {
        self.fidelity = fidelity
        self.wasQuiet = wasQuiet
    }
}

/// Composes VT seed bytes (`[CSI ?1049h if alt] || V || modeEpilogue(M)`) per Mythos §1.4 & P5/P6.
public enum SeedComposer {
    /// Strict ordered allowlist of safe terminal modes keyed by `(ansi, number)`.
    ///
    /// Excluded by design:
    /// - DEC `3` (DECCOLM — would resize columns)
    /// - DEC `4` (DECSCLM — slow scroll; collides with ANSI `4` insert)
    /// - DEC `6` (DECOM — origin mode; both `?6h` and `?6l` home the cursor, clobbering `extra_cursor`)
    /// - DEC `12` / ANSI `12` (cursor blink / SRM collision)
    /// - DEC `2026` (synchronized output — would freeze rendering)
    /// - DEC `47`, `1047`, `1049` (alternate screen — handled structurally via prefix)
    public static let allowlist: [TerminalModeKey] = [
        .dec(1),
        .dec(7),
        .dec(25),
        .dec(1000),
        .dec(1002),
        .dec(1003),
        .dec(1004),
        .dec(1006),
        .dec(2004),
        .ansi(4),
        .ansi(20),
    ]

    public static let allowlistSet: Set<TerminalModeKey> = Set(allowlist)

    /// Modes that are active immediately after a hard terminal reset (`RIS` / `reset(to:)`).
    private static let defaultOnModes: Set<TerminalModeKey> = [
        .dec(7),  // DECAWM autowrap
        .dec(25),  // DECTCEM text cursor enable
    ]

    private static let enterAltScreenBytes: [UInt8] = [
        0x1B, 0x5B, 0x3F, 0x31, 0x30, 0x34, 0x39, 0x68,  // ESC [ ? 1049 h
    ]

    /// Composes `seed = [CSI ?1049h if screen == "alternate"] || V || modeEpilogue(M)`.
    public static func compose(vtContent: String, modes: TerminalModesSnapshot) -> Data {
        compose(vtBytes: Data(vtContent.utf8), modes: modes)
    }

    /// Composes `seed = [CSI ?1049h if screen == "alternate"] || V || modeEpilogue(M)`.
    public static func compose(vtBytes: Data, modes: TerminalModesSnapshot) -> Data {
        let epilogue = modeEpilogue(modes)
        let prefixLen = modes.isAlternateScreen ? enterAltScreenBytes.count : 0

        var out = Data()
        out.reserveCapacity(prefixLen + vtBytes.count + epilogue.count)

        if modes.isAlternateScreen {
            out.append(contentsOf: enterAltScreenBytes)
        }
        out.append(vtBytes)
        out.append(epilogue)
        return out
    }

    /// Builds a deterministic VT mode epilogue containing ONLY allowlisted `(ansi, number)` modes
    /// whose live state differs from the post-reset terminal default.
    ///
    /// Emitting only non-default modes avoids side effects such as `CSI ?6l` (DECOM reset)
    /// homing the cursor placed by `extra_cursor: true`.
    public static func modeEpilogue(_ snapshot: TerminalModesSnapshot) -> Data {
        var byKey: [TerminalModeKey: TerminalModeEntry] = [:]
        byKey.reserveCapacity(snapshot.modes.count)

        for entry in snapshot.modes {
            byKey[entry.key] = entry
        }

        var epilogue = ""
        for key in allowlist {
            guard let entry = byKey[key] else { continue }
            let resetDefault = defaultOnModes.contains(key)
            guard entry.set != resetDefault else { continue }

            let qualifier = key.ansi ? "" : "?"
            let suffix = entry.set ? "h" : "l"
            epilogue.append("\u{1B}[\(qualifier)\(key.number)\(suffix)")
        }

        return Data(epilogue.utf8)
    }

    /// Computes fidelity classification for a VT seed splice (§1.4).
    public static func fidelity(for modes: TerminalModesSnapshot, wasQuiet: Bool)
        -> TerminalFidelity
    {
        if modes.isAlternateScreen {
            // Hidden primary screen is unreachable during alt-screen (confirmed P5).
            return .approximate(.altScreen)
        }
        return wasQuiet ? .exact : .approximate(.busy)
    }

    /// Returns both display `fidelity` and the raw `wasQuiet` flag for a VT seed splice.
    public static func classify(for modes: TerminalModesSnapshot, wasQuiet: Bool)
        -> SeedFidelityResult
    {
        SeedFidelityResult(
            fidelity: fidelity(for: modes, wasQuiet: wasQuiet),
            wasQuiet: wasQuiet
        )
    }
}
