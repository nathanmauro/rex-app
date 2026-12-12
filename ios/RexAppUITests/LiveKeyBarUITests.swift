import XCTest

/// The key bar, driven by real taps and drags against a real bridge and a terminal that echoes
/// every byte it is sent.
///
/// 2026-12-11, Nathan: "we need keyboard navigation now". Opt-in: the test skips unless
/// `REX_KEYBAR_BLOCK` names a throwaway `cat -v` terminal, which shows `ESC [ Z` as `^[[Z`.
///
///     hc run --bg --rm --no-parent --no-notify --name rex-keyprobe cat -v
///     TEST_RUNNER_REX_KEYBAR_BLOCK=herdr:<address> \
///       xcodebuild test -project ios/RexApp.xcodeproj -scheme RexAppUITests \
///         -only-testing:RexAppUITests/LiveKeyBarUITests \
///         -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
///         -collect-test-diagnostics never
///
/// `REX_BRIDGE_URL` defaults to the local bridge.
@MainActor
final class LiveKeyBarUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testKeysChordsAndTheDpadReachTheTerminal() throws {
        let app = try launchOnProbe(tab: "terminal")

        key("shiftTab", in: app).tap()
        expectEcho("^[[Z", in: app, "Shift+Tab")

        // One-shot Alt is spent by the key it modifies.
        key("alt", in: app).tap()
        XCTAssertEqual(key("alt", in: app).value as? String, "On for the next key")
        key("esc", in: app).tap()
        expectEcho("^[^[", in: app, "Alt+Esc")
        XCTAssertEqual(key("alt", in: app).value as? String, "Off")

        // Ctrl, then push the d-pad up and hold: the chord once, then plain repeats.
        key("ctrl", in: app).tap()
        dragDpad(in: app, dx: 0, dy: -60, hold: 1.0)
        expectEcho("^[[1;5A^[[A^[[A", in: app, "Ctrl+Up then repeats")

        // Sideways on the d-pad is an arrow, not a page turn.
        dragDpad(in: app, dx: -60, dy: 0, hold: 0.1)
        expectEcho("^[[D", in: app, "Left from a sideways drag")
        XCTAssertTrue(key("esc", in: app).isHittable, "A d-pad drag turned the page")

        // A tap opens the arrow pad for exact single presses.
        key("dpad", in: app).tap()
        key("right", in: app).tap()
        expectEcho("^[[C", in: app, "Right from the arrow pad")
        key("tab", in: app).tap()
        XCTAssertFalse(key("right", in: app).exists, "Another key should close the arrow pad")

        // Long press locks Ctrl; it survives a key and a tap releases it.
        key("ctrl", in: app).press(forDuration: 0.8)
        XCTAssertEqual(key("ctrl", in: app).value as? String, "Locked")
        dragDpad(in: app, dx: 60, dy: 0, hold: 0.1)
        expectEcho("^[[1;5C", in: app, "Ctrl+Right while locked")
        XCTAssertEqual(key("ctrl", in: app).value as? String, "Locked")
        key("ctrl", in: app).tap()
        XCTAssertEqual(key("ctrl", in: app).value as? String, "Off")
    }

    func testPagesTurnAndTheBarAlsoRidesTheStreamTab() throws {
        let app = try launchOnProbe(tab: "terminal")

        key("tab", in: app).swipeLeft()
        XCTAssertTrue(key("ctrlL", in: app).waitForExistence(timeout: 5), "Page two did not show")
        key("ctrlL", in: app).tap()
        expectEcho("^L", in: app, "Ctrl+L from page two")

        key("ctrlL", in: app).swipeLeft()
        XCTAssertTrue(key("home", in: app).waitForExistence(timeout: 5), "Page three did not show")
        key("home", in: app).tap()
        expectEcho("^[[H", in: app, "Home from page three")

        // Enter sits outside the pages and is there on every one.
        XCTAssertTrue(key("enter", in: app).isHittable)

        app.buttons["Stream"].firstMatch.tap()
        XCTAssertTrue(key("enter", in: app).waitForExistence(timeout: 5), "No key bar on Stream")
    }

    // MARK: - Helpers

    private func launchOnProbe(tab: String) throws -> XCUIApplication {
        let environment = ProcessInfo.processInfo.environment
        guard let blockId = environment["REX_KEYBAR_BLOCK"], !blockId.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_REX_KEYBAR_BLOCK to a throwaway `cat -v` block")
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "-rex-bridge-url", environment["REX_BRIDGE_URL"] ?? "http://127.0.0.1:7460",
            "-rex-route", "session",
            "-rex-block-id", blockId,
            "-rex-tab", tab,
            // A run that hid the bar must not hide it from the next one.
            "-rex.keyBarShown", "YES",
        ]
        app.launch()

        XCTAssertTrue(key("esc", in: app).waitForExistence(timeout: 20), "The key bar never showed")

        return app
    }

    private func key(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["keybar-\(name)"].firstMatch
    }

    /// Press on the d-pad's centre, drag by the offset and hold there.
    private func dragDpad(in app: XCUIApplication, dx: CGFloat, dy: CGFloat, hold: TimeInterval) {
        let centre = key("dpad", in: app).coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let target = centre.withOffset(CGVector(dx: dx, dy: dy))

        centre.press(
            forDuration: 0.05,
            thenDragTo: target,
            withVelocity: .slow,
            thenHoldForDuration: hold
        )
    }

    /// `cat -v` echoes what it is sent, so the sequence shows up in the terminal view.
    private func expectEcho(_ sequence: String, in app: XCUIApplication, _ what: String) {
        let showing = NSPredicate(format: "label CONTAINS %@", sequence)
        let line = app.staticTexts.matching(showing).firstMatch

        if !line.waitForExistence(timeout: 10) {
            print("REX_UI_TREE\n\(app.debugDescription)")
            XCTFail("\(what): the terminal never showed \(sequence)")
        }
    }
}
