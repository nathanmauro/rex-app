import Foundation
import RexCore
import RexTerminalKit
import XCTest

@testable import RexMac

@MainActor
final class CockpitStoreTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "dev.nathan.rex.mac.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    func testLaunchArgParsing() {
        let args = CockpitLaunchArgs.parse(arguments: [
            "RexMac",
            "--demo",
            "-rex-bridge-url", "http://127.0.0.1:9999",
            "-rex-theme", "tokyo-night",
            "-rex-block-id", "block:019af8a0-2002-7000-8000-000000000002",
            "-rex-lens", "changes",
            "-rex-expand", "YES",
            "-rex-sidebar", "closed",
        ])

        XCTAssertTrue(args.isDemo)
        XCTAssertEqual(args.bridgeURL, "http://127.0.0.1:9999")
        XCTAssertEqual(args.theme, .tokyoNight)
        XCTAssertEqual(args.blockId, "block:019af8a0-2002-7000-8000-000000000002")
        XCTAssertEqual(args.lens, .changes)
        XCTAssertEqual(args.expandLens, true)
        XCTAssertEqual(args.sidebarCollapsed, true)
    }

    func testDemoBootShelfSortingAndVoiceStartsOff() async {
        let defaults = makeIsolatedDefaults()
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "-rex-demo", "YES"])
        let store = CockpitStore(launchArgs: args, defaults: defaults)

        await store.boot()
        // Wait briefly for the async event stream snapshot delivery.
        for _ in 0..<25 where store.blocks.isEmpty {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(store.isDemoMode)
        XCTAssertFalse(store.blocks.isEmpty, "Demo boot should load bundled fixture blocks")
        XCTAssertNotNil(store.selectedBlockId)

        // INVARIANT #10: Voice starts strictly off on launch.
        XCTAssertEqual(store.voiceCoordinator.visualState, .off)
        XCTAssertFalse(store.voiceCoordinator.isConnected)

        // Shelves ordering: NEEDS YOU (blocked + error) -> WORKING -> IDLE (done + idle).
        let kinds = store.shelfSections.map(\.kind)
        XCTAssertEqual(kinds, [.needsYou, .working, .idle])

        let needsYouStates = Set(store.shelfSections[0].blocks.map(\.state))
        XCTAssertTrue(needsYouStates.isSubset(of: [.blocked, .error]))

        let workingStates = Set(store.shelfSections[1].blocks.map(\.state))
        XCTAssertEqual(workingStates, [.working])

        let idleStates = Set(store.shelfSections[2].blocks.map(\.state))
        XCTAssertTrue(idleStates.isSubset(of: [.done, .idle]))

        await store.shutdown()
    }

    func testExpandLensOverlayDoesNotMutateTerminalCapacityOrSplitWidth() async {
        let defaults = makeIsolatedDefaults()
        let demoBackend = ShellDemoTerminalBackend()
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(
            launchArgs: args,
            defaults: defaults,
            terminalBackend: demoBackend
        )

        await store.boot()
        for _ in 0..<25 where store.selectedBlockId == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }

        guard let blockId = store.selectedBlockId else {
            return XCTFail("Expected a selected demo block")
        }

        let initialCapacity = TerminalGrid(cols: 112, rows: 38, cellWidthPx: 8, cellHeightPx: 16)
        store.handleTerminalCapacityChanged(initialCapacity, for: blockId)
        try? await Task.sleep(for: .milliseconds(160))

        let updatesBefore = await demoBackend.recordedCapacityUpdates()
        let splitBefore = store.layout(forWindowWidth: 1480)

        // Toggle Cmd+E full-width expand overlay on and off.
        XCTAssertFalse(store.isLensExpanded)
        store.toggleLensExpanded()
        XCTAssertTrue(store.isLensExpanded)

        let splitDuring = store.layout(forWindowWidth: 1480)
        XCTAssertEqual(splitDuring.terminalWidth, splitBefore.terminalWidth)
        XCTAssertEqual(store.lastKnownTerminalCapacity, initialCapacity)

        try? await Task.sleep(for: .milliseconds(160))
        let updatesDuring = await demoBackend.recordedCapacityUpdates()
        XCTAssertEqual(updatesDuring, updatesBefore, "Cmd+E expand must NOT send terminal resize")

        store.toggleLensExpanded()
        XCTAssertFalse(store.isLensExpanded)

        await store.shutdown()
    }

    func testSidebarSelectionNeverCallsFocusOnMacAndRespectsWarmLRU() async {
        let defaults = makeIsolatedDefaults()
        let baseTransport = DemoOfflineTransport()
        let spyTransport = FocusTrackingTransport(wrapping: baseTransport)
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(
            launchArgs: args,
            defaults: defaults,
            transport: spyTransport
        )

        await store.boot()
        for _ in 0..<25 where store.blocks.count < 5 {
            try? await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertGreaterThanOrEqual(store.blocks.count, 5)

        // Browse across every single sidebar session.
        for block in store.blocks {
            store.selectBlock(block.blockId)
        }

        try? await Task.sleep(for: .milliseconds(50))
        let spyFocusCalls = await spyTransport.focusCalls
        XCTAssertEqual(spyFocusCalls, 0, "Sidebar selection must NEVER call /focus-mac")
        XCTAssertEqual(store.focusOnMacCallCount, 0)

        // Warm stream LRU must remain capped at 4 (1 visible + 3 warm).
        XCTAssertLessThanOrEqual(store.warmStreamBlockIds.count, CockpitStore.maxWarmStreams)
        XCTAssertEqual(store.warmStreamBlockIds.first, store.selectedBlockId)

        // Explicit `showInRexApp` is the only action that hits `/focus-mac`.
        if let firstId = store.blocks.first?.blockId {
            store.showInRexApp(blockId: firstId)
            try? await Task.sleep(for: .milliseconds(80))
            let afterExplicit = await spyTransport.focusCalls
            XCTAssertEqual(afterExplicit, 1)
            XCTAssertEqual(store.focusOnMacCallCount, 1)
        }

        await store.shutdown()
    }

    func testVoiceDeepLinkOpensPopoverWithoutClaimingMic() async {
        let defaults = makeIsolatedDefaults()
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(launchArgs: args, defaults: defaults)

        await store.boot()
        store.handleDeepLink(URL(string: "rexapp://voice?mode=operator")!)

        XCTAssertTrue(store.isVoicePopoverPresented)
        XCTAssertEqual(store.voiceCoordinator.visualState, .off)
        XCTAssertFalse(store.voiceCoordinator.isConnected)

        await store.shutdown()
    }

    func testFilterChipsLensTabsDeepLinksAndTakeDowngrade() async {
        let defaults = makeIsolatedDefaults()
        let args = CockpitLaunchArgs.parse(arguments: ["RexMac", "--demo"])
        let store = CockpitStore(launchArgs: args, defaults: defaults)

        await store.boot()
        for _ in 0..<25 where store.blocks.count < 2 {
            try? await Task.sleep(for: .milliseconds(20))
        }

        // Filter chips restrict shelves cleanly.
        store.sidebarFilter = .needsYou
        XCTAssertEqual(store.shelfSections.map(\.kind), [.needsYou])
        store.sidebarFilter = .working
        XCTAssertEqual(store.shelfSections.map(\.kind), [.working])
        store.sidebarFilter = .all

        // Deep links switch theme immediately.
        store.handleDeepLink(URL(string: "rexapp://theme/oled")!)
        XCTAssertEqual(store.themeID, .oled)

        // Lens tab open / select / close seam.
        store.openLens(.commands)
        XCTAssertEqual(store.activeLensTab, .builtin(.commands))
        store.selectLensTab(oneBasedIndex: 1)
        XCTAssertEqual(store.activeLensTab, store.openLensTabs.first)
        let beforeCloseCount = store.openLensTabs.count
        store.closeActiveLensTab()
        XCTAssertEqual(store.openLensTabs.count, beforeCloseCount - 1)

        // §2.2: deselecting a pane with `.take` intent downgrades it to `.request`.
        let first = store.blocks[0].blockId
        let second = store.blocks[1].blockId
        store.selectBlock(first)
        store.setOwnershipIntent(.take, for: first)
        XCTAssertEqual(store.activeTerminalController?.intent, .take)
        store.selectBlock(second)
        store.selectBlock(first)
        XCTAssertEqual(store.activeTerminalController?.intent, .request)

        await store.shutdown()
    }
}

/// Forwarding `RexTransport` wrapper counting `focusOnMac` RPC invocations.
private actor FocusTrackingTransport: RexTransport {
    private let inner: any RexTransport
    private(set) var focusCalls = 0

    nonisolated var mode: TransportMode { inner.mode }
    nonisolated var displayEndpoint: String { inner.displayEndpoint }
    nonisolated var events: AsyncStream<RexTransportEvent> { inner.events }

    init(wrapping inner: any RexTransport) {
        self.inner = inner
    }

    func connect() async { await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func handleForegroundWake() async { await inner.handleForegroundWake() }
    func fetchHealth() async throws -> HealthResponse { try await inner.fetchHealth() }
    func fetchState() async throws -> StateSnapshot { try await inner.fetchState() }
    func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse {
        try await inner.fetchBlockDetail(blockId: blockId)
    }
    func updateBlockMeta(
        blockId: String,
        pinned: Bool?,
        muted: Bool?,
        unread: Bool?
    ) async throws -> MetaUpdateResponse {
        try await inner.updateBlockMeta(
            blockId: blockId,
            pinned: pinned,
            muted: muted,
            unread: unread
        )
    }
    func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse {
        try await inner.fetchTranscript(blockId: blockId, limit: limit)
    }
    func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws -> ScreenResponse {
        try await inner.fetchScreen(blockId: blockId, lines: lines, unwrap: unwrap)
    }
    func sendMessage(blockId: String, request: SendRequest) async throws -> SendResponse {
        try await inner.sendMessage(blockId: blockId, request: request)
    }
    func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws -> KeyResponse
    {
        try await inner.sendKey(blockId: blockId, key: key, idempotencyKey: idempotencyKey)
    }
    func answerPrompt(blockId: String, request: PromptAnswerRequest) async throws
        -> PromptAnswerResponse
    {
        try await inner.answerPrompt(blockId: blockId, request: request)
    }
    func ownBlock(blockId: String, take: Bool, cols: Int?, rows: Int?) async throws
        -> OwnBlockResponse
    {
        try await inner.ownBlock(blockId: blockId, take: take, cols: cols, rows: rows)
    }
    func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse {
        try await inner.resizeBlock(blockId: blockId, cols: cols, rows: rows)
    }
    func fetchDiff(blockId: String) async throws -> DiffResponse {
        try await inner.fetchDiff(blockId: blockId)
    }
    func focusOnMac(blockId: String) async throws -> FocusMacResponse {
        focusCalls += 1
        return try await inner.focusOnMac(blockId: blockId)
    }
    func fetchActions(query: String) async throws -> ActionsResponse {
        try await inner.fetchActions(query: query)
    }
    func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse {
        try await inner.performAction(
            name: name,
            sessionId: sessionId,
            windowId: windowId,
            blockId: blockId,
            confirmed: confirmed
        )
    }
    func createSession(label: String?, cwd: String?, preset: AgentKind) async throws
        -> WorkspaceCreateResponse
    {
        try await inner.createSession(label: label, cwd: cwd, preset: preset)
    }
    func createWindow(sessionId: String, label: String?, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    {
        try await inner.createWindow(
            sessionId: sessionId,
            label: label,
            cwd: cwd,
            preset: preset
        )
    }
    func splitBlock(blockId: String, direction: String, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    {
        try await inner.splitBlock(
            blockId: blockId,
            direction: direction,
            cwd: cwd,
            preset: preset
        )
    }
    func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse {
        try await inner.closeBlock(blockId: blockId, confirmed: confirmed)
    }
    func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse {
        try await inner.search(query: query, scope: scope, limit: limit)
    }
    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?
    ) async {
        await inner.subscribeTerminal(
            blockId: blockId,
            streamId: streamId,
            fitMode: fitMode,
            cols: cols,
            rows: rows
        )
    }
    func unsubscribeTerminal(blockId: String, streamId: UInt8) async {
        await inner.unsubscribeTerminal(blockId: blockId, streamId: streamId)
    }
    func sendTerminalRawInput(blockId: String, data: String) async {
        await inner.sendTerminalRawInput(blockId: blockId, data: data)
    }
    func subscribeTranscript(blockId: String) async {
        await inner.subscribeTranscript(blockId: blockId)
    }
    func unsubscribeTranscript(blockId: String) async {
        await inner.unsubscribeTranscript(blockId: blockId)
    }
    func subscribeVoice() async { await inner.subscribeVoice() }
    func unsubscribeVoice() async { await inner.unsubscribeVoice() }
}
