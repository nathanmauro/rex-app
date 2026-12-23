import XCTest

@testable import RexApp

/// 2026-12-10: the Stream tab kept a fixed 236pt under the last turn while the question card
/// above it could stand taller, so the agent's last lines before the question stayed covered.
/// The reserve now follows the card's measured height, as it does on Android.
final class StreamPromptReserveTests: XCTestCase {
    func testStreamClearsATallCard() {
        XCTAssertEqual(StreamTabView.bottomReserve(promptShown: true, cardHeight: 300), 328)
    }

    func testCollapsedCardGivesTheStreamBack() {
        XCTAssertEqual(StreamTabView.bottomReserve(promptShown: true, cardHeight: 44), 72)
    }

    func testFixedRoomCoversTheFrameBeforeTheFirstMeasurement() {
        XCTAssertEqual(StreamTabView.bottomReserve(promptShown: true, cardHeight: 0), 250)
    }

    func testNoCardLeavesOnlyTheUsualGap() {
        XCTAssertEqual(StreamTabView.bottomReserve(promptShown: false, cardHeight: 300), 24)
    }
}
