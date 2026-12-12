import CoreGraphics
import Foundation

/// How a modifier on the key bar is held: off, for the next key only, or until tapped again.
enum ModifierHold: Equatable {
    case off
    case once
    case locked

    var isActive: Bool { self != .off }

    /// A tap arms the modifier for one key; a tap while armed or locked releases it.
    var afterTap: ModifierHold { self == .off ? .once : .off }

    /// A long press locks the modifier; a long press while locked releases it.
    var afterLongPress: ModifierHold { self == .locked ? .off : .locked }

    /// A one-shot modifier is spent by the key it modified; a locked one stays.
    var afterKey: ModifierHold { self == .once ? .off : self }
}

/// What one press resolves to: an allowlisted named key, or raw VT bytes for everything else.
enum KeyStroke: Equatable {
    case named(NamedKey)
    case raw(String)
}

/// Every key the bar can show. Ctrl, Alt and the d-pad are controls, not strokes of their own.
enum BarKey: String, CaseIterable, Identifiable {
    case esc
    case ctrl
    case alt
    case tab
    case shiftTab
    case dpad
    case enter
    case backspace
    case delete
    case up
    case down
    case left
    case right
    case home
    case end
    case pageUp
    case pageDown
    case ctrlC
    case ctrlD
    case ctrlZ
    case ctrlL
    case ctrlR
    case ctrlO

    var id: String { rawValue }

    var label: String {
        switch self {
        case .esc: "esc"
        case .ctrl: "ctrl"
        case .alt: "alt"
        case .tab: "tab"
        case .shiftTab: "⇧tab"
        case .dpad: "arrows"
        case .enter: "↵"
        case .backspace: "⌫"
        case .delete: "del"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .home: "home"
        case .end: "end"
        case .pageUp: "pgup"
        case .pageDown: "pgdn"
        case .ctrlC: "^C"
        case .ctrlD: "^D"
        case .ctrlZ: "^Z"
        case .ctrlL: "^L"
        case .ctrlR: "^R"
        case .ctrlO: "^O"
        }
    }

    var spoken: String {
        switch self {
        case .esc: "Escape"
        case .ctrl: "Control"
        case .alt: "Alt"
        case .tab: "Tab"
        case .shiftTab: "Shift Tab"
        case .dpad: "Arrow pad"
        case .enter: "Enter"
        case .backspace: "Backspace"
        case .delete: "Delete"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .ctrlC: "Control C"
        case .ctrlD: "Control D"
        case .ctrlZ: "Control Z"
        case .ctrlL: "Control L"
        case .ctrlR: "Control R"
        case .ctrlO: "Control O"
        }
    }
}

/// The key bar's show/hide switch, shared by the detail view, the terminal toolbar and the
/// voice capsule inset.
enum KeyBarPrefs {
    static let shownKey = "rex.keyBarShown"
}

enum KeyBarModel {
    /// Six keys to a page, the first page matching the official Herdr phone bar.
    static let pages: [[BarKey]] = [
        [.esc, .ctrl, .alt, .tab, .shiftTab, .dpad],
        [.ctrlC, .ctrlD, .ctrlZ, .ctrlL, .ctrlR, .ctrlO],
        [.home, .end, .pageUp, .pageDown, .backspace, .delete],
    ]

    private static let esc = "\u{1B}"

    /// The stroke a bar key sends with the held modifiers, or nil for the controls that send
    /// nothing themselves. Keys with no modifier stay on the named-key path the bridge verifies.
    static func encode(_ key: BarKey, ctrl: Bool, alt: Bool) -> KeyStroke? {
        switch key {
        case .ctrl, .alt, .dpad: nil

        case .esc: altPrefixed(.escape, alt: alt)
        case .tab: altPrefixed(.tab, alt: alt)
        case .shiftTab: altPrefixed(.shiftTab, alt: alt)
        case .backspace: altPrefixed(.backspace, alt: alt)
        // Alt+Enter is the newline chord in Claude Code.
        case .enter: altPrefixed(.enter, alt: alt)

        case .up: modifiedCsi(plain: .up, body: "1", final: "A", ctrl: ctrl, alt: alt)
        case .down: modifiedCsi(plain: .down, body: "1", final: "B", ctrl: ctrl, alt: alt)
        case .right: modifiedCsi(plain: .right, body: "1", final: "C", ctrl: ctrl, alt: alt)
        case .left: modifiedCsi(plain: .left, body: "1", final: "D", ctrl: ctrl, alt: alt)
        case .home: modifiedCsi(plain: .home, body: "1", final: "H", ctrl: ctrl, alt: alt)
        case .end: modifiedCsi(plain: .end, body: "1", final: "F", ctrl: ctrl, alt: alt)
        case .pageUp: modifiedCsi(plain: .pageup, body: "5", final: "~", ctrl: ctrl, alt: alt)
        case .pageDown: modifiedCsi(plain: .pagedown, body: "6", final: "~", ctrl: ctrl, alt: alt)
        case .delete: modifiedCsi(plain: nil, body: "3", final: "~", ctrl: ctrl, alt: alt)

        case .ctrlC: ctrlLetter("c", named: .ctrlC, alt: alt)
        case .ctrlD: ctrlLetter("d", named: .ctrlD, alt: alt)
        case .ctrlZ: ctrlLetter("z", named: .ctrlZ, alt: alt)
        case .ctrlL: ctrlLetter("l", named: .ctrlL, alt: alt)
        case .ctrlR: ctrlLetter("r", named: .ctrlR, alt: alt)
        case .ctrlO: ctrlLetter("o", named: nil, alt: alt)
        }
    }

    /// A character typed on the soft keyboard while Ctrl or Alt is held: Ctrl folds it to its
    /// control byte, Alt prefixes escape. Nil when no modifier applies and it belongs to the draft.
    static func encodeTyped(_ ch: Character, ctrl: Bool, alt: Bool) -> KeyStroke? {
        guard ctrl || alt else { return nil }

        guard ctrl else { return .raw("\(esc)\(ch)") }

        guard let byte = controlByte(for: ch) else { return nil }

        if alt {
            return .raw("\(esc)\(byte)")
        }

        if let named = namedCtrl(for: ch) {
            return .named(named)
        }

        return .raw(String(byte))
    }

    /// The arrow a drag on the d-pad points at, or nil inside the dead zone. The larger axis wins,
    /// so a slightly diagonal thumb still gives one clean direction. Screen y grows downward.
    static func dpadDirection(dx: CGFloat, dy: CGFloat, deadZone: CGFloat) -> BarKey? {
        if abs(dx) < deadZone && abs(dy) < deadZone {
            return nil
        }

        if abs(dx) >= abs(dy) {
            return dx > 0 ? .right : .left
        }

        return dy > 0 ? .down : .up
    }

    /// "Ctrl", "Alt" or "Ctrl+Alt" while a modifier waits for its key; nil when none does.
    static func heldLabel(ctrl: ModifierHold, alt: ModifierHold) -> String? {
        var held: [String] = []

        if ctrl.isActive {
            held.append("Ctrl")
        }

        if alt.isActive {
            held.append("Alt")
        }

        return held.isEmpty ? nil : held.joined(separator: "+")
    }

    /// The one character a text change added, or nil if the change was anything else.
    static func singleInsertion(from old: String, to new: String) -> Character? {
        guard new.count == old.count + 1 else { return nil }

        let prefix = new.commonPrefix(with: old)
        let inserted = new[new.index(new.startIndex, offsetBy: prefix.count)]
        let rest = new.dropFirst(prefix.count + 1)

        return old.dropFirst(prefix.count) == rest ? inserted : nil
    }

    // MARK: - Encoding pieces

    /// xterm's modifier parameter: 1 + alt (2) + ctrl (4). Shift is its own key on the bar.
    private static func modifierParam(ctrl: Bool, alt: Bool) -> Int {
        1 + (alt ? 2 : 0) + (ctrl ? 4 : 0)
    }

    /// A cursor key (`CSI 1;m X`) or an editing key (`CSI n;m ~`) carrying a modifier.
    private static func modifiedCsi(
        plain: NamedKey?,
        body: String,
        final: Character,
        ctrl: Bool,
        alt: Bool
    ) -> KeyStroke {
        if !ctrl && !alt {
            if let plain {
                return .named(plain)
            }

            return .raw("\(esc)[\(body)\(final)")
        }

        return .raw("\(esc)[\(body);\(modifierParam(ctrl: ctrl, alt: alt))\(final)")
    }

    private static func ctrlLetter(_ letter: Character, named: NamedKey?, alt: Bool) -> KeyStroke {
        let byte = controlByte(for: letter) ?? letter

        if alt {
            return .raw("\(esc)\(byte)")
        }

        if let named {
            return .named(named)
        }

        return .raw(String(byte))
    }

    /// Alt is the escape prefix the shell and the agents read as Meta.
    private static func altPrefixed(_ named: NamedKey, alt: Bool) -> KeyStroke {
        alt ? .raw(esc + named.rawEscapeSequence) : .named(named)
    }

    /// Characters Ctrl turns into a control byte: letters plus `@ [ \ ] ^ _`; `/` and `-` are `_`.
    private static func controlByte(for ch: Character) -> Character? {
        let folded: String =
            switch ch {
            case "/", "-": "_"
            case " ": "@"
            default: ch.uppercased()
            }

        // Uppercasing can grow a character ("ß" to "SS"); only a single ASCII one has a byte.
        guard folded.count == 1, let ascii = folded.first?.asciiValue else { return nil }

        guard (0x40...0x5F).contains(ascii) else { return nil }

        return Character(UnicodeScalar(ascii & 0x1F))
    }

    private static func namedCtrl(for ch: Character) -> NamedKey? {
        switch ch.lowercased() {
        case "c": .ctrlC
        case "d": .ctrlD
        case "z": .ctrlZ
        case "l": .ctrlL
        case "a": .ctrlA
        case "e": .ctrlE
        case "u": .ctrlU
        case "w": .ctrlW
        case "r": .ctrlR
        default: nil
        }
    }
}
