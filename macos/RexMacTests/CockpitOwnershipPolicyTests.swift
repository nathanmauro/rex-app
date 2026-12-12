import Foundation
import RexCore
import RexTerminalKit
import XCTest

@testable import RexMac

/// Records what the cockpit asks of the terminal backend, per block.
private actor SpyTerminalBackend: TerminalBackend {
    struct Open: Equatable {
        let blockId: String
        let intent: TerminalOwnershipIntent
        let initialCapacity: TerminalGrid?
    }

    private(set) var opens: [Open] = []
    private(set) var intents: [(String, TerminalOwnershipIntent)] = []
    private var continuations: [String: AsyncStream<TerminalSessionEvent>.Continuation] = [:]

    func intentLog(for blockId: String) -> [TerminalOwnershipIntent] {
        intents.filter { $0.0 == blockId }.map(\.1)
    }

    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent> {
        opens.append(Open(blockId: blockId, intent: intent, initialCapacity: initialCapacity))
        var captured: AsyncStream<TerminalSessionEvent>.Continuation!
        let stream = AsyncStream<TerminalSessionEvent> { captured = $0 }
        continuations[blockId] = captured
        return stream
    }

    func closeSession(blockId: String) async {
        continuations.removeValue(forKey: blockId)?.finish()
    }

    func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        intents.append((blockId, intent))
    }

    func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {}
    func sendInput(_ data: Data, to blockId: String) async {}
    func requestResync(for blockId: String) async {}
}

@MainActor
final class CockpitOwnershipPolicyTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "dev.nathan.rex.mac.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func bootDemoStore(backend: SpyTerminalBackend) async -> CockpitStore {
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(
            launchArgs: args,
            defaults: makeIsolatedDefaults(),
            terminalBackend: backend
        )
        await store.boot()
        for _ in 0..<50 where store.blocks.count < 3 || store.selectedBlockId == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return store
    }

    /// Lets controller `Task`s reach the backend actor.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(80))
    }

    func testWarmLRUStreamsOpenAsWatchWithNoCapacity() async {
        let backend = SpyTerminalBackend()
        let store = await bootDemoStore(backend: backend)
        store.handleTerminalCapacityChanged(TerminalGrid(cols: 100, rows: 30), for: "none")

        let ids = Array(
            store.blocks.map(\.blockId).filter { $0 != store.selectedBlockId }.prefix(3))
        for id in ids {
            store.selectBlock(id)
        }
        await settle()

        // Every pane except the selected one watches; nobody but the selection claims.
        for id in ids where id != store.selectedBlockId {
            XCTAssertEqual(store.effectiveIntent(for: id), .watch)
        }
        XCTAssertEqual(store.activeTerminalController?.intent, .request)

        let opens = await backend.opens
        for open in opens where open.intent == .watch {
            XCTAssertNil(open.initialCapacity, "A watch stream must not carry a capacity")
        }
        let lastOpen = opens.last
        XCTAssertEqual(lastOpen?.blockId, store.selectedBlockId)
        XCTAssertEqual(lastOpen?.intent, .request)

        // Deselected panes were released, never left claiming.
        let firstLog = await backend.intentLog(for: ids[0])
        XCTAssertEqual(firstLog.last, .watch)
        await store.shutdown()
    }

    func testHiddenWindowReleasesAndReturnRequestsAgain() async {
        let backend = SpyTerminalBackend()
        let store = await bootDemoStore(backend: backend)
        guard let selected = store.selectedBlockId else {
            return XCTFail("Expected a selected block")
        }
        store.selectBlock(selected)

        store.applyWindowHidden()
        await settle()
        XCTAssertFalse(store.isWindowVisible)
        XCTAssertEqual(store.activeTerminalController?.intent, .watch)

        store.setWindowVisible(true)
        await settle()
        XCTAssertEqual(store.activeTerminalController?.intent, .request)

        let log = await backend.intentLog(for: selected)
        XCTAssertEqual(Array(log.suffix(2)), [.watch, .request])
        await store.shutdown()
    }

    func testBriefOcclusionIsDebounced() async {
        let backend = SpyTerminalBackend()
        let store = await bootDemoStore(backend: backend)

        store.setWindowVisible(false)
        try? await Task.sleep(for: .milliseconds(200))
        store.setWindowVisible(true)
        try? await Task.sleep(for: .milliseconds(1_100))

        XCTAssertTrue(store.isWindowVisible)
        XCTAssertEqual(store.activeTerminalController?.intent, .request)
        await store.shutdown()
    }

    func testFitHereTakesAndDeselectDisownsWithoutStickyTake() async {
        let backend = SpyTerminalBackend()
        let store = await bootDemoStore(backend: backend)
        let first = store.blocks[0].blockId
        let second = store.blocks[1].blockId
        store.selectBlock(first)

        store.fitHere(blockId: first)
        store.fitHere(blockId: first)
        await settle()
        XCTAssertEqual(store.activeTerminalController?.intent, .take)
        let takes = await backend.intentLog(for: first).filter { $0 == .take }
        XCTAssertEqual(takes.count, 2, "Fit here must re-send take even when already taking")

        store.selectBlock(second)
        await settle()
        let afterDeselect = await backend.intentLog(for: first).last
        XCTAssertEqual(afterDeselect, .watch, "Deselect disowns; never downgrades in place")

        store.selectBlock(first)
        XCTAssertEqual(store.activeTerminalController?.intent, .request)
        await store.shutdown()
    }

    func testDemoLaunchUsesIsolatedDefaultsDomain() {
        let demo = CockpitStore.resolveDefaults(isDemo: true)
        let live = CockpitStore.resolveDefaults(isDemo: false)
        XCTAssertFalse(demo === live)
        XCTAssertTrue(live === UserDefaults.standard)

        let key = "dev.nathan.rex.mac.tests.isolation.\(UUID().uuidString)"
        demo.set(42, forKey: key)
        XCTAssertNil(UserDefaults.standard.object(forKey: key))
        demo.removeObject(forKey: key)

        // Launch-argument overrides (`-dev.nathan.rex.mac.* value`) still reach the suite: the
        // argument domain is process-wide and searched first by every suite.
        let argumentDomain = UserDefaults.argumentDomain
        let original = demo.volatileDomain(forName: argumentDomain)
        var overridden = original
        overridden[key] = 380
        demo.setVolatileDomain(overridden, forName: argumentDomain)
        XCTAssertEqual(demo.integer(forKey: key), 380)
        demo.setVolatileDomain(original, forName: argumentDomain)
    }

    func testLegacySplitRatioMigratesOnceToLensWidth() {
        let defaults = makeIsolatedDefaults()
        defaults.set(0.5, forKey: "dev.nathan.rex.mac.rightSplitRatio")
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])

        let store = CockpitStore(launchArgs: args, defaults: defaults)

        XCTAssertEqual(store.lensWidth, ((1480 - 262 - 18) * 0.5).rounded())
        XCTAssertNil(defaults.object(forKey: "dev.nathan.rex.mac.rightSplitRatio"))
        XCTAssertEqual(defaults.double(forKey: "dev.nathan.rex.mac.lensWidth"), store.lensWidth)
    }

    func testLensDragUsesCumulativeTranslationFromStart() {
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(launchArgs: args, defaults: makeIsolatedDefaults())

        store.beginLensDrag(effectiveWidth: 480)
        store.updateLensDrag(translation: 400, maxWidth: 840)
        XCTAssertEqual(store.lensWidth, 320, "Clamped at the lens minimum")
        store.updateLensDrag(translation: 100, maxWidth: 840)
        XCTAssertEqual(store.lensWidth, 380, "No dead zone after a clamp")
        store.updateLensDrag(translation: -600, maxWidth: 840)
        XCTAssertEqual(store.lensWidth, 840)
        store.endSplitDrag()

        store.beginSidebarDrag()
        store.updateSidebarDrag(translation: 500)
        XCTAssertEqual(store.sidebarWidth, 380)
        store.updateSidebarDrag(translation: 10)
        XCTAssertEqual(store.sidebarWidth, 272)
        store.endSplitDrag()
        XCTAssertFalse(store.isSplitDragging)
    }

    func testLensModeTransitionsKeepTerminalReservation() {
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(launchArgs: args, defaults: makeIsolatedDefaults())
        store.layoutWindowWidth = 1480
        let dockedTerminal = store.layout.terminalWidth

        store.toggleLensExpanded()
        XCTAssertEqual(store.lensMode, .expanded(wasDocked: true))
        XCTAssertEqual(store.layout.terminalWidth, dockedTerminal)
        XCTAssertTrue(store.isTerminalObscured)
        store.toggleLensExpanded()
        XCTAssertEqual(store.lensMode, .docked)

        store.toggleLensCollapsed()
        XCTAssertEqual(store.lensMode, .collapsed)
        store.toggleLensExpanded()
        XCTAssertEqual(store.lensMode, .expanded(wasDocked: false))
        store.toggleLensExpanded()
        XCTAssertEqual(store.lensMode, .collapsed)

        // A dock squeezed out by a narrow window opens as the overlay instead.
        store.toggleLensCollapsed()
        store.layoutWindowWidth = 760
        XCTAssertTrue(store.layout.isLensAutoHidden)
        store.toggleLensCollapsed()
        XCTAssertEqual(store.lensMode, .expanded(wasDocked: true))
        XCTAssertEqual(store.lensWidth, CockpitLayout.defaultLensWidth)
    }

    func testLiveVisibilityProbePreventsStaleHiddenLatch() async throws {
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(launchArgs: args, defaults: makeIsolatedDefaults())
        store.liveWindowVisibilityProbe = { true }

        store.setWindowVisible(false)
        try await Task.sleep(for: .milliseconds(1200))

        XCTAssertTrue(
            store.isWindowVisible,
            "Live occlusion probe returning true must prevent a stale hidden debounce latch"
        )
    }

    func testWindowSizeLaunchArgParsing() {
        let parsed = CockpitLaunchArgs.parse(arguments: [
            "RexMac", "-rex-demo", "YES", "-rex-window-size", "864x900",
        ])
        XCTAssertEqual(parsed.windowSize, CGSize(width: 864, height: 900))

        let invalid = CockpitLaunchArgs.parse(arguments: [
            "RexMac", "-rex-window-size", "bogus",
        ])
        XCTAssertNil(invalid.windowSize)
    }

    func testUnownedWebViewMountsImmediatelyWhileOffWindow() {
        let hostA = LensWebHostView(frame: NSRect(x: 0, y: 0, width: 480, height: 800))
        let hostB = LensWebHostView(frame: NSRect(x: 0, y: 0, width: 480, height: 800))
        let webView = FocusGatedWKWebView(frame: .zero)

        // Fresh unowned webview mounts immediately even before hostA joins a window.
        hostA.mount(webView)
        XCTAssertTrue(webView.superview === hostA)

        // An off-window competing host must NOT steal an already-mounted webview.
        hostB.mount(webView)
        XCTAssertTrue(webView.superview === hostA)
    }
}
