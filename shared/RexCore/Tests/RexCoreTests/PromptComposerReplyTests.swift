import XCTest

@testable import RexCore

/// 2026-12-11, Pixel 10 Pro XL, typing into the Android card's own "explain custom reply" line:
/// "there is no voice button to go to that box", "the custom reply line at the bottom should just
/// be in the message agent line", and "I need a way to exit out of it if I don't have the key
/// thing visible". The message box is the reply line, and a question card carries Dismiss.
final class PromptComposerReplyTests: XCTestCase {
    private func option(_ id: String, style: PromptOptionStyle = .default) -> PromptOption {
        PromptOption(
            optionId: id,
            label: id,
            shortLabel: id,
            description: nil,
            isDefault: false,
            style: style,
            requiresConfirm: false,
            confirmLabel: nil,
            inlineVisible: false
        )
    }

    private func prompt(
        _ kind: PromptKind,
        allowCustomText: Bool = true,
        options: [PromptOption]? = nil
    ) -> PromptCard {
        PromptCard(
            promptId: "p1",
            blockId: "herdr:t1",
            kind: kind,
            title: "",
            question: "",
            commandPreview: nil,
            fingerprint: "fp",
            paintedAt: "",
            armDelayMs: 300,
            allowCustomText: allowCustomText,
            options: options ?? [option("a"), option("b")]
        )
    }

    func testMessageBoxAnswersAQuestionThatTakesFreeText() {
        XCTAssertTrue(prompt(.question).takesComposerReply)
    }

    func testMessageBoxStaysAMessageWithoutAFreeTextRow() {
        XCTAssertFalse(prompt(.question, allowCustomText: false).takesComposerReply)
        XCTAssertFalse(prompt(.question, options: []).takesComposerReply)
    }

    func testAPermissionReplyRidesOnTheRefusal() {
        let options = [
            option("yes", style: .primary),
            option("always"),
            option("no", style: .danger),
        ]

        XCTAssertEqual(prompt(.permission, options: options).customReplyOption?.optionId, "no")
    }

    func testAQuestionReplyNamesTheFirstOption() {
        XCTAssertEqual(prompt(.question).customReplyOption?.optionId, "a")
        XCTAssertNil(prompt(.question, options: []).customReplyOption)
    }

    func testThePlaceholderSaysWhatSendWillDo() {
        XCTAssertEqual(prompt(.question).composerReplyHint, "Type your own answer…")
        XCTAssertEqual(
            prompt(.permission).composerReplyHint,
            "Say no and tell the agent what to do…"
        )
    }

    func testOnlyAQuestionCanBeDismissed() {
        XCTAssertTrue(prompt(.question).canDismiss)
        XCTAssertFalse(prompt(.permission).canDismiss)
        XCTAssertFalse(prompt(.auth).canDismiss)
    }
}
