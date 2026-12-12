import XCTest

/// The question card and the message box, driven by real taps against a real bridge and a real
/// two-question picker.
///
/// 2026-12-11, Nathan: "the custom reply line at the bottom should just be in the message agent
/// line" and "I need a way to exit out of it if I don't have the key thing visible". Opt-in: the
/// test skips unless `REX_PROMPT_BLOCK` names a throwaway agent that is showing a picker with at
/// least two questions.
///
///     hc run --bg --rm --no-parent --no-notify --name claude-test-do-not-answer \
///       --cwd <scratch> claude --model haiku 'Ask me two questions with AskUserQuestion'
///     TEST_RUNNER_REX_PROMPT_BLOCK=herdr:<address> \
///       xcodebuild test -project ios/RexApp.xcodeproj -scheme RexAppUITests \
///         -only-testing:RexAppUITests/LivePromptReplyUITests \
///         -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
///         -collect-test-diagnostics never
///
/// `REX_BRIDGE_URL` defaults to the local bridge.
@MainActor
final class LivePromptReplyUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testTheMessageBoxAnswersAndDismissCancels() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let blockId = environment["REX_PROMPT_BLOCK"], !blockId.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_REX_PROMPT_BLOCK to a throwaway agent showing a picker")
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "-rex-bridge-url", environment["REX_BRIDGE_URL"] ?? "http://127.0.0.1:7460",
            "-rex-route", "session",
            "-rex-block-id", blockId,
            "-rex-tab", "stream",
        ]
        app.launch()

        let dismiss = app.buttons["prompt-dismiss"].firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 20), "The question card never showed")
        expectText("0 of 2 answered", in: app, "The first question")

        // The message box is the reply line: its placeholder says so and Send answers.
        let draft = app.textFields["composer-draft"].firstMatch
        XCTAssertEqual(draft.placeholderValue, "Type your own answer…")
        draft.tap()
        draft.typeText("teal")
        app.buttons["Send message"].firstMatch.tap()
        expectText("1 of 2 answered", in: app, "A typed reply to the first question")

        // Escape without the key bar: the picker goes away and the card with it.
        dismiss.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: dismiss)
        waitForExpectations(timeout: 10)
    }

    private func expectText(_ text: String, in app: XCUIApplication, _ what: String) {
        let showing = NSPredicate(format: "label CONTAINS %@", text)
        let match = app.staticTexts.matching(showing).firstMatch

        if !match.waitForExistence(timeout: 15) {
            print("REX_UI_TREE\n\(app.debugDescription)")
            XCTFail("\(what): the card never showed \(text)")
        }
    }
}
