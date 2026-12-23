import XCTest

@testable import RexApp

/// 2026-12-11, Nathan with a screenshot of the official Herdr phone app's key bar (esc ctrl alt
/// tab ⇧tab, a d-pad, three pages): "we need keyboard navigation now". Rex had one row of keys on
/// the Terminal tab only, with no Alt. The bytes here were checked live against `hc keys` on
/// hc 0.1.23 and match the Android model.
final class KeyBarModelTests: XCTestCase {
    private let esc = "\u{1B}"

    func testFirstPageMatchesTheOfficialBar() {
        XCTAssertEqual(KeyBarModel.pages.first, [.esc, .ctrl, .alt, .tab, .shiftTab, .dpad])
    }

    func testEveryPageHoldsSixKeysSoWidthsNeverShift() {
        XCTAssertTrue(KeyBarModel.pages.allSatisfy { $0.count == 6 })
    }

    func testPlainKeysStayOnTheVerifiedNamedPath() {
        XCTAssertEqual(KeyBarModel.encode(.esc, ctrl: false, alt: false), .named(.escape))
        XCTAssertEqual(KeyBarModel.encode(.shiftTab, ctrl: false, alt: false), .named(.shiftTab))
        XCTAssertEqual(KeyBarModel.encode(.up, ctrl: false, alt: false), .named(.up))
        XCTAssertEqual(KeyBarModel.encode(.pageDown, ctrl: false, alt: false), .named(.pagedown))
        XCTAssertEqual(KeyBarModel.encode(.ctrlC, ctrl: false, alt: false), .named(.ctrlC))
    }

    func testControlsSendNothingThemselves() {
        XCTAssertNil(KeyBarModel.encode(.ctrl, ctrl: false, alt: false))
        XCTAssertNil(KeyBarModel.encode(.alt, ctrl: true, alt: false))
        XCTAssertNil(KeyBarModel.encode(.dpad, ctrl: false, alt: true))
    }

    func testModifiersOnArrowsUseTheXtermParameter() {
        XCTAssertEqual(KeyBarModel.encode(.up, ctrl: true, alt: false), .raw("\(esc)[1;5A"))
        XCTAssertEqual(KeyBarModel.encode(.left, ctrl: false, alt: true), .raw("\(esc)[1;3D"))
        XCTAssertEqual(KeyBarModel.encode(.right, ctrl: true, alt: true), .raw("\(esc)[1;7C"))
        XCTAssertEqual(KeyBarModel.encode(.home, ctrl: true, alt: false), .raw("\(esc)[1;5H"))
        XCTAssertEqual(KeyBarModel.encode(.pageUp, ctrl: false, alt: true), .raw("\(esc)[5;3~"))
        XCTAssertEqual(KeyBarModel.encode(.delete, ctrl: false, alt: false), .raw("\(esc)[3~"))
        XCTAssertEqual(KeyBarModel.encode(.delete, ctrl: true, alt: false), .raw("\(esc)[3;5~"))
    }

    func testAltIsTheEscapePrefix() {
        // Alt+Enter is how a newline is typed into Claude Code.
        XCTAssertEqual(KeyBarModel.encode(.enter, ctrl: false, alt: true), .raw("\(esc)\r"))
        XCTAssertEqual(
            KeyBarModel.encode(.backspace, ctrl: false, alt: true),
            .raw("\(esc)\u{7F}")
        )
        XCTAssertEqual(KeyBarModel.encode(.ctrlC, ctrl: false, alt: true), .raw("\(esc)\u{03}"))
        XCTAssertEqual(KeyBarModel.encodeTyped("b", ctrl: false, alt: true), .raw("\(esc)b"))
    }

    func testCtrlOnATypedLetterIsItsControlByte() {
        XCTAssertEqual(KeyBarModel.encodeTyped("r", ctrl: true, alt: false), .named(.ctrlR))
        XCTAssertEqual(KeyBarModel.encodeTyped("o", ctrl: true, alt: false), .raw("\u{0F}"))
        XCTAssertEqual(KeyBarModel.encodeTyped("O", ctrl: true, alt: false), .raw("\u{0F}"))
        XCTAssertEqual(KeyBarModel.encodeTyped("/", ctrl: true, alt: false), .raw("\u{1F}"))
        XCTAssertEqual(KeyBarModel.encodeTyped("x", ctrl: true, alt: true), .raw("\(esc)\u{18}"))
        XCTAssertEqual(KeyBarModel.encode(.ctrlO, ctrl: false, alt: false), .raw("\u{0F}"))
    }

    func testTypedTextWithoutAModifierBelongsToTheDraft() {
        XCTAssertNil(KeyBarModel.encodeTyped("a", ctrl: false, alt: false))
        // Ctrl has no control byte for a digit or for "ß"; they stay text and Ctrl stays armed.
        XCTAssertNil(KeyBarModel.encodeTyped("5", ctrl: true, alt: false))
        XCTAssertNil(KeyBarModel.encodeTyped("ß", ctrl: true, alt: false))
    }

    func testTapArmsOnceLongPressLocksAndOnlyOnceIsSpent() {
        XCTAssertEqual(ModifierHold.off.afterTap, .once)
        XCTAssertEqual(ModifierHold.once.afterTap, .off)
        XCTAssertEqual(ModifierHold.locked.afterTap, .off)

        XCTAssertEqual(ModifierHold.off.afterLongPress, .locked)
        XCTAssertEqual(ModifierHold.once.afterLongPress, .locked)
        XCTAssertEqual(ModifierHold.locked.afterLongPress, .off)

        XCTAssertEqual(ModifierHold.once.afterKey, .off)
        XCTAssertEqual(ModifierHold.locked.afterKey, .locked)
        XCTAssertEqual(ModifierHold.off.afterKey, .off)
    }

    func testDpadPicksTheLargerAxisOutsideTheDeadZone() {
        XCTAssertNil(KeyBarModel.dpadDirection(dx: 6, dy: -9, deadZone: 10))
        XCTAssertEqual(KeyBarModel.dpadDirection(dx: 6, dy: -30, deadZone: 10), .up)
        XCTAssertEqual(KeyBarModel.dpadDirection(dx: -12, dy: 30, deadZone: 10), .down)
        XCTAssertEqual(KeyBarModel.dpadDirection(dx: -40, dy: 30, deadZone: 10), .left)
        XCTAssertEqual(KeyBarModel.dpadDirection(dx: 40, dy: -39, deadZone: 10), .right)
    }

    func testComposerNamesTheModifiersWaitingForAKey() {
        XCTAssertNil(KeyBarModel.heldLabel(ctrl: .off, alt: .off))
        XCTAssertEqual(KeyBarModel.heldLabel(ctrl: .once, alt: .off), "Ctrl")
        XCTAssertEqual(KeyBarModel.heldLabel(ctrl: .off, alt: .locked), "Alt")
        XCTAssertEqual(KeyBarModel.heldLabel(ctrl: .locked, alt: .once), "Ctrl+Alt")
    }

    func testOnlyASingleTypedCharacterCountsAsAChord() {
        XCTAssertEqual(KeyBarModel.singleInsertion(from: "", to: "x"), "x")
        XCTAssertEqual(KeyBarModel.singleInsertion(from: "git", to: "gitx"), "x")
        XCTAssertEqual(KeyBarModel.singleInsertion(from: "gt", to: "git"), "i")
        // A paste, a deletion and an autocorrect swap are not one typed character.
        XCTAssertNil(KeyBarModel.singleInsertion(from: "", to: "ls"))
        XCTAssertNil(KeyBarModel.singleInsertion(from: "git", to: "gi"))
        XCTAssertNil(KeyBarModel.singleInsertion(from: "teh", to: "then"))
    }
}
