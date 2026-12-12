import Foundation
import XCTest

@testable import RexMac

@MainActor
final class LensRackStageTabCapTests: XCTestCase {
    private let blockId = "block:test-stage-cap"

    private func makeStore() -> LensStore {
        let suiteName = "dev.nathan.rex.mac.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return LensStore(defaults: defaults)
    }

    private func stageIds(_ store: LensStore) -> [String] {
        store.tabs(for: blockId).compactMap(\.stageAgentId)
    }

    private func openStages(_ range: ClosedRange<Int>, in store: LensStore) {
        for index in range {
            store.openStage(agentId: "agent-\(index)", label: "stage \(index)", for: blockId)
        }
    }

    func testStageTabsAreCappedAndOldestDropped() {
        let store = makeStore()
        let builtinCount = store.tabs(for: blockId).count

        openStages(1...10, in: store)

        XCTAssertEqual(stageIds(store).count, LensStore.maxPinnedStageTabs)
        XCTAssertEqual(stageIds(store), (3...10).map { "agent-\($0)" })
        XCTAssertEqual(store.tabs(for: blockId).count, builtinCount + LensStore.maxPinnedStageTabs)
        XCTAssertEqual(store.activeTab(for: blockId).stageAgentId, "agent-10")
    }

    func testReselectingAStageTabProtectsItFromEviction() {
        let store = makeStore()
        openStages(1...8, in: store)

        let first = store.tabs(for: blockId).first { $0.stageAgentId == "agent-1" }!
        store.selectTab(first, for: blockId)
        openStages(9...9, in: store)

        XCTAssertTrue(stageIds(store).contains("agent-1"))
        XCTAssertFalse(stageIds(store).contains("agent-2"))
        XCTAssertEqual(stageIds(store).count, LensStore.maxPinnedStageTabs)
    }

    func testReopeningAnExistingStageDoesNotEvict() {
        let store = makeStore()
        openStages(1...8, in: store)

        store.openStage(agentId: "agent-3", label: "stage 3 again", for: blockId)

        XCTAssertEqual(stageIds(store), (1...8).map { "agent-\($0)" })
        XCTAssertEqual(store.activeTab(for: blockId).stageAgentId, "agent-3")
    }

    func testClosedStageIsForgottenByTheLRU() {
        let store = makeStore()
        openStages(1...8, in: store)

        let second = store.tabs(for: blockId).first { $0.stageAgentId == "agent-2" }!
        store.closeTab(second, for: blockId)
        openStages(9...9, in: store)

        XCTAssertEqual(stageIds(store), [1, 3, 4, 5, 6, 7, 8, 9].map { "agent-\($0)" })
    }

    func testBuiltinTabsAreNeverEvicted() {
        let store = makeStore()
        let builtins = store.tabs(for: blockId).filter { $0.stageAgentId == nil }

        openStages(1...20, in: store)

        let remainingBuiltins = store.tabs(for: blockId).filter { $0.stageAgentId == nil }
        XCTAssertEqual(remainingBuiltins, builtins)
    }
}
