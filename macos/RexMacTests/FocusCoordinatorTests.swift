import AppKit
import XCTest

@testable import RexMac

@MainActor
final class FocusCoordinatorTests: XCTestCase {
    func testNoTokenWithoutUserEvent() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { now },
            currentEventProvider: { nil }
        )

        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertFalse(coordinator.consumeToken(target: .webView))
        XCTAssertFalse(coordinator.canAcceptWebViewFocus())
    }

    func testRejectsNonGestureEvent() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { now },
            currentEventProvider: {
                FocusEventSnapshot(isUserGesture: false, ageSeconds: 0.01)
            }
        )

        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertFalse(coordinator.canAcceptWebViewFocus())
    }

    func testRejectsStaleGestureEventPastTTL() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { now },
            currentEventProvider: {
                FocusEventSnapshot(
                    isUserGesture: true,
                    isMouseDown: true,
                    ageSeconds: 0.300,
                    eventNumber: 9
                )
            }
        )

        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertFalse(coordinator.hasValidPendingToken(for: .webView))
    }

    func testTokenIsSingleUse() {
        let env = TestFocusEnv(
            now: Date(timeIntervalSinceReferenceDate: 1_000),
            currentEvent: FocusEventSnapshot(
                isUserGesture: true,
                isMouseDown: true,
                ageSeconds: 0.02,
                eventNumber: 10
            )
        )
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { env.now },
            currentEventProvider: { env.currentEvent }
        )

        let token = coordinator.mintTokenFromCurrentEvent(target: .webView)
        XCTAssertNotNil(token)
        XCTAssertTrue(coordinator.hasValidPendingToken(for: .webView))

        // Drop active event to simulate subsequent async callback checking reuse.
        env.currentEvent = nil

        XCTAssertTrue(coordinator.consumeToken(target: .webView))
        XCTAssertFalse(coordinator.consumeToken(target: .webView), "Token must be single-use")
        XCTAssertFalse(coordinator.canAcceptWebViewFocus())
    }

    func testTokenExpiresAfterTTL() {
        let env = TestFocusEnv(
            now: Date(timeIntervalSinceReferenceDate: 1_000),
            currentEvent: FocusEventSnapshot(
                isUserGesture: true,
                isMouseDown: true,
                ageSeconds: 0.01,
                eventNumber: 11
            )
        )
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { env.now },
            currentEventProvider: { env.currentEvent }
        )

        XCTAssertNotNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        env.currentEvent = nil

        // Advance past 250 ms TTL.
        env.now = env.now.addingTimeInterval(0.251)

        XCTAssertFalse(coordinator.hasValidPendingToken(for: .webView))
        XCTAssertFalse(coordinator.consumeToken(target: .webView))
    }

    func testWebViewRejectsKeyDownEventsWhileTypingInTerminal() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { now },
            currentEventProvider: {
                FocusEventSnapshot(
                    isUserGesture: true,
                    isMouseDown: false,
                    ageSeconds: 0.005,
                    eventNumber: nil
                )
            }
        )

        // Fresh keyDown must NEVER authorize `.webView` (Security M4 / invariant F4).
        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertFalse(coordinator.canAcceptWebViewFocus())

        // Non-webView keyboard-invoked targets (e.g. Quick Jump / Composer) still work.
        XCTAssertNotNil(coordinator.mintTokenFromCurrentEvent(target: .quickJump))
    }

    func testRejectsRemintingOrReauthorizingFromSameEventNumber() {
        let env = TestFocusEnv(
            now: Date(timeIntervalSinceReferenceDate: 1_000),
            currentEvent: FocusEventSnapshot(
                isUserGesture: true,
                isMouseDown: true,
                ageSeconds: 0.01,
                eventNumber: 42
            )
        )
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { env.now },
            currentEventProvider: { env.currentEvent }
        )

        // First mint succeeds and marks eventNumber 42 consumed.
        let first = coordinator.mintTokenFromCurrentEvent(target: .webView)
        XCTAssertNotNil(first)

        // Re-minting with the exact same eventNumber returns nil without wiping the pending token
        // (matching `mouseDown` followed synchronously by `becomeFirstResponder`).
        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertTrue(coordinator.canAcceptWebViewFocus())

        // Subsequent re-authorization while the exact same NSEvent is still current must fail.
        XCTAssertNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertFalse(coordinator.canAcceptWebViewFocus())

        // A distinct mouse-down eventNumber mints cleanly.
        env.currentEvent = FocusEventSnapshot(
            isUserGesture: true,
            isMouseDown: true,
            ageSeconds: 0.01,
            eventNumber: 43
        )
        XCTAssertNotNil(coordinator.mintTokenFromCurrentEvent(target: .webView))
        XCTAssertTrue(coordinator.canAcceptWebViewFocus())
    }

    func testLensCrashGuardCapsAutoRemountsAtTwoPerRevision() {
        var guardState = LensCrashGuard()

        XCTAssertTrue(guardState.recordTermination(revision: 1, blockId: "block:a"))
        XCTAssertFalse(guardState.isFallbackActive)

        XCTAssertTrue(guardState.recordTermination(revision: 1, blockId: "block:a"))
        XCTAssertFalse(guardState.isFallbackActive)

        // 3rd crash on the same revision activates native fallback and stops respawning.
        XCTAssertFalse(guardState.recordTermination(revision: 1, blockId: "block:a"))
        XCTAssertTrue(guardState.isFallbackActive)

        // Switching tab / refreshing (revision bump) clears fallback and allows recovery again.
        XCTAssertTrue(guardState.resetIfPayloadChanged(revision: 2, blockId: "block:a"))
        XCTAssertFalse(guardState.isFallbackActive)
        XCTAssertTrue(guardState.recordTermination(revision: 2, blockId: "block:a"))
    }

    func testLensIntentValidationRejectsStaleBlockOrNonce() {
        let validBody: [String: Any] = [
            "type": "refreshDiff",
            "blockId": "block:a",
            "renderNonce": "nonce-1",
        ]
        XCTAssertEqual(
            LensWebView.Coordinator.validatedIntentBlockId(
                rawBody: validBody,
                renderedBlockId: "block:a",
                renderNonce: "nonce-1",
                currentBlockId: "block:a"
            ),
            "block:a"
        )

        // Evicted tab / block switch mismatch -> rejected.
        XCTAssertNil(
            LensWebView.Coordinator.validatedIntentBlockId(
                rawBody: validBody,
                renderedBlockId: "block:a",
                renderNonce: "nonce-1",
                currentBlockId: "block:b"
            )
        )

        // Stale echoed blockId after new block pushed -> rejected.
        XCTAssertNil(
            LensWebView.Coordinator.validatedIntentBlockId(
                rawBody: validBody,
                renderedBlockId: "block:b",
                renderNonce: "nonce-2",
                currentBlockId: "block:b"
            )
        )

        // Stale nonce for same block -> rejected.
        XCTAssertNil(
            LensWebView.Coordinator.validatedIntentBlockId(
                rawBody: validBody,
                renderedBlockId: "block:a",
                renderNonce: "nonce-2",
                currentBlockId: "block:a"
            )
        )
    }

    func testRequestRejectsForgedTokenAndAcceptsMintedToken() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let coordinator = FocusCoordinator(
            ttl: 0.250,
            clock: { now },
            currentEventProvider: {
                FocusEventSnapshot(isUserGesture: true, ageSeconds: 0.01)
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let homeView = TestFocusableNSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let targetView = TestFocusableNSView(frame: NSRect(x: 100, y: 0, width: 100, height: 100))
        window.contentView?.addSubview(homeView)
        window.contentView?.addSubview(targetView)
        coordinator.registerHomeResponder(homeView)
        _ = window.makeFirstResponder(homeView)

        let forged = FocusToken(target: .composer, issuedAt: now, ttl: 0.250)
        XCTAssertFalse(coordinator.request(targetView, target: .composer, token: forged))
        XCTAssertTrue(window.firstResponder === homeView)

        guard let valid = coordinator.mintTokenFromCurrentEvent(target: .composer) else {
            return XCTFail("Expected minted token from fresh user gesture")
        }
        XCTAssertTrue(coordinator.request(targetView, target: .composer, token: valid))
        XCTAssertTrue(window.firstResponder === targetView)

        // Second use of same token fails.
        XCTAssertFalse(coordinator.request(targetView, target: .composer, token: valid))

        // Returning focus home restores terminal responder and clears pending tokens.
        XCTAssertTrue(coordinator.returnFocusHome(reason: "test-esc"))
        XCTAssertTrue(window.firstResponder === homeView)
        XCTAssertEqual(coordinator.lastHomeReturnReason, "test-esc")
    }
}

@MainActor
private final class TestFocusEnv {
    var now: Date
    var currentEvent: FocusEventSnapshot?

    init(now: Date, currentEvent: FocusEventSnapshot?) {
        self.now = now
        self.currentEvent = currentEvent
    }
}

private final class TestFocusableNSView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
