import AppKit
import Foundation
import RexCore
import RexTerminalKit
import XCTest

@testable import RexMac

final class UnifiedHerdrCockpitTests: XCTestCase {
    private func makeTestDefaults() -> (UserDefaults, String) {
        let suiteName = "dev.nathan.rex.mac.tests.unified.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return (defaults, suiteName)
    }

    private func makeBlock(
        id: String,
        sessionId: String = "s1",
        backend: String? = "rex",
        remoteHost: String? = nil
    ) -> BlockSummary {
        BlockSummary(
            blockId: id,
            sessionId: sessionId,
            windowId: "w1",
            sessionLabel: "main",
            windowLabel: "win",
            title: id,
            agent: .claude,
            agentApp: "claude-code",
            state: .idle,
            blockedKind: nil,
            progress: nil,
            lastWords: "",
            cwd: "/tmp",
            repo: nil,
            branch: nil,
            dirty: false,
            diffAdded: 0,
            diffRemoved: 0,
            ports: [],
            hasTranscript: false,
            transcriptProfile: nil,
            voiceAttached: false,
            lastExit: nil,
            mode2004: true,
            cols: 120,
            rows: 40,
            ownerClientId: backend == "herdr" ? "herdr" : nil,
            pinned: false,
            muted: false,
            unread: false,
            unreadCount: 0,
            updatedAt: "2026-12-09T00:00:00.000Z",
            prompt: nil,
            elevatedChildStatus: false,
            flavor: "terminal",
            backend: backend,
            remoteHost: remoteHost
        )
    }

    // MARK: - Sidecar Layout & Launch Args

    func testCockpitLayoutSidecarModeAndTrafficLightInset() {
        XCTAssertEqual(CockpitLayout.sidecarMinWidth, 360)

        let compact = CockpitLayout.solve(
            windowWidth: 360,
            sidebarPref: 262,
            sidebarCollapsed: true,
            lensPref: 480,
            lensMode: .collapsed,
            sidecarMode: true
        )
        XCTAssertEqual(compact.terminalWidth, 0)
        XCTAssertFalse(compact.showsTerminal)
        XCTAssertFalse(compact.showsLensDivider)
        XCTAssertFalse(compact.showsSidebarDivider)
        XCTAssertFalse(compact.isLensAutoHidden)
        XCTAssertEqual(compact.lensWidth, 360)
        XCTAssertEqual(compact.lensLeadingTrafficLightInset(isExpanded: false), 68)

        let narrowUncollapsed = CockpitLayout.solve(
            windowWidth: 360,
            sidebarPref: 262,
            sidebarCollapsed: false,
            lensPref: 480,
            lensMode: .docked,
            sidecarMode: true
        )
        XCTAssertEqual(narrowUncollapsed.sidebarWidth, 0)
        XCTAssertEqual(narrowUncollapsed.terminalWidth, 0)
        XCTAssertEqual(narrowUncollapsed.lensWidth, 360)
        XCTAssertEqual(narrowUncollapsed.lensLeadingTrafficLightInset(isExpanded: false), 68)

        let withSidebar = CockpitLayout.solve(
            windowWidth: 700,
            sidebarPref: 262,
            sidebarCollapsed: false,
            lensPref: 480,
            lensMode: .docked,
            sidecarMode: true
        )
        XCTAssertEqual(withSidebar.sidebarWidth, 262)
        XCTAssertTrue(withSidebar.showsSidebarDivider)
        XCTAssertFalse(withSidebar.showsLensDivider)
        XCTAssertEqual(withSidebar.terminalWidth, 0)
        XCTAssertEqual(withSidebar.lensWidth, 700 - 262 - CockpitLayout.dividerWidth)
        XCTAssertEqual(withSidebar.lensLeadingTrafficLightInset(isExpanded: false), 0)

        XCTAssertEqual(CockpitLayout.restoredCockpitWidth(savedWidth: 1380), 1380)
        XCTAssertEqual(CockpitLayout.restoredCockpitWidth(savedWidth: 420), 760)
        XCTAssertEqual(CockpitLayout.restoredCockpitWidth(savedWidth: nil), 1480)
    }

    func testLaunchArgsParsesSidecarFlag() {
        let on = CockpitLaunchArgs.parse(arguments: ["RexMac", "-rex-sidecar", "YES"])
        XCTAssertEqual(on.sidecarMode, true)
        let off = CockpitLaunchArgs.parse(arguments: ["RexMac", "-rex-sidecar", "NO"])
        XCTAssertEqual(off.sidecarMode, false)
    }

    @MainActor
    func testSidecarEnterReleasesClosesUnmountsAndExitRestoresWithoutTake() async {
        let (defaults, _) = makeTestDefaults()
        let spy = SpyBackend()
        let transport = MockBridgeTransport(blocks: [makeBlock(id: "herdr:t7", backend: "herdr")])
        let store = CockpitStore(
            launchArgs: CockpitLaunchArgs(base: LaunchConfig(demoFlag: false)),
            defaults: defaults,
            transport: transport,
            terminalBackend: spy
        )
        store.layoutWindowWidth = 1420
        await store.boot()
        await transport.emitSnapshot()
        try? await Task.sleep(for: .milliseconds(30))

        store.fitHere(blockId: "herdr:t7")
        await store.activeTerminalController?.drainPendingRPCs()

        var windowEvents: [(Bool, CGFloat?)] = []
        store.onRequestWindowSidecarTransition = { entering, width in
            windowEvents.append((entering, width))
        }

        await store.setSidecarMode(true)
        XCTAssertTrue(store.isSidecarMode)
        XCTAssertFalse(store.isTerminalMounted)
        XCTAssertEqual(store.windowMinWidth, 360)
        XCTAssertTrue(store.warmStreamBlockIds.isEmpty)
        XCTAssertEqual(store.savedCockpitWindowWidth, 1420)
        XCTAssertEqual(windowEvents.count, 1)
        XCTAssertEqual(windowEvents.first?.0, true)

        let events = await spy.recordedEvents()
        let watchIdx = events.lastIndex(of: "intent:watch:herdr:t7")
        let closeIdx = events.lastIndex(of: "close:herdr:t7")
        XCTAssertNotNil(watchIdx)
        XCTAssertNotNil(closeIdx)
        if let watchIdx, let closeIdx {
            XCTAssertLessThan(watchIdx, closeIdx, "Take release must finish before closeSession")
        }

        let capsBefore = await spy.capacityCount()
        store.handleTerminalCapacityChanged(TerminalGrid(cols: 20, rows: 5), for: "herdr:t7")
        try? await Task.sleep(for: .milliseconds(20))
        let capsAfter = await spy.capacityCount()
        XCTAssertEqual(capsBefore, capsAfter, "Sidecar must block collapsing capacity updates")

        await store.setSidecarMode(false)
        await store.activeTerminalController?.drainPendingRPCs()
        XCTAssertFalse(store.isSidecarMode)
        XCTAssertTrue(store.isTerminalMounted)
        XCTAssertEqual(store.windowMinWidth, 760)
        XCTAssertEqual(windowEvents.last?.0, false)
        XCTAssertEqual(windowEvents.last?.1, 1420)
        XCTAssertNotEqual(store.userIntent(for: "herdr:t7"), .take)
        XCTAssertNotNil(store.activeTerminalController)
        await store.shutdown()
    }

    // MARK: - BridgeTerminalBackend (M1, M2, M3, M5) & CompositeTerminalBackend

    func testBridgeBackendM1NoDoubleSeedAndDropsPreReadyBytes() async {
        let transport = MockBridgeTransport()
        let backend = BridgeTerminalBackend(transport: transport)

        let stream = await backend.openSession(
            blockId: "herdr:t7",
            sessionId: "herdr-space:sp1",
            intent: .request,
            initialCapacity: TerminalGrid(cols: 100, rows: 30),
            capabilities: [],
            sessionToken: UUID()
        )
        let sid = await backend.activeStreamId(for: "herdr:t7")
        XCTAssertEqual(sid, 1)

        let fetchCount = await transport.fetchScreenCount
        XCTAssertEqual(fetchCount, 0, "M1: BridgeTerminalBackend must never call fetchScreen")

        // Pre-ready bytes must be dropped.
        await transport.deliverBinary(Data("STALE".utf8), to: 1)
        await transport.deliverControl(
            .terminalReady(
                blockId: "herdr:t7",
                streamId: 1,
                cols: 132,
                rows: 40,
                mode2004: true,
                altScreen: false,
                ownerClientId: "herdr",
                reset: true,
                historyLines: 200,
                hasMoreHistory: true
            )
        )
        await transport.deliverBinary(Data("HELLO ".utf8), to: 1)
        await transport.deliverBinary(Data("HERDR".utf8), to: 1)

        var sawEpoch = false
        var output = Data()
        for await event in stream {
            switch event {
            case .epochBegan(let grid):
                XCTAssertEqual(grid, TerminalGrid(cols: 132, rows: 40))
                sawEpoch = true
            case .output(let data):
                output.append(data)
                if output == Data("HELLO HERDR".utf8) {
                    await backend.closeSession(blockId: "herdr:t7")
                }
            default:
                break
            }
        }
        XCTAssertTrue(sawEpoch)
        XCTAssertEqual(String(data: output, encoding: .utf8), "HELLO HERDR")

        await backend.requestResync(for: "herdr:t7")
        let fetchCountAfter = await transport.fetchScreenCount
        XCTAssertEqual(fetchCountAfter, 0)
    }

    func testBridgeBackendM2QuarantinesClosedStreamIdUntilUnsubscribeCompletes() async {
        let transport = MockBridgeTransport()
        await transport.setHoldUnsubscribe(true)
        let backend = BridgeTerminalBackend(transport: transport)
        let token1 = UUID()

        _ = await backend.openSession(
            blockId: "herdr:t7",
            sessionId: "sp1",
            intent: .watch,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: token1
        )
        let sid1 = await backend.activeStreamId(for: "herdr:t7")
        XCTAssertEqual(sid1, 1)

        let closeTask = Task {
            await backend.closeSession(blockId: "herdr:t7", sessionToken: token1)
        }
        try? await Task.sleep(for: .milliseconds(30))

        let quarantinedDuringClose = await backend.isStreamQuarantined(1)
        XCTAssertTrue(quarantinedDuringClose)

        // Concurrent reopen must pick a new streamId while 1 is quarantined.
        let stream2 = await backend.openSession(
            blockId: "herdr:t7",
            sessionId: "sp1",
            intent: .watch,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: UUID()
        )
        let sid2 = await backend.activeStreamId(for: "herdr:t7")
        XCTAssertNotEqual(sid2, 1)
        XCTAssertEqual(sid2, 2)

        await transport.deliverControl(
            .terminalReady(
                blockId: "herdr:t7",
                streamId: 2,
                cols: 80,
                rows: 24,
                mode2004: true,
                altScreen: false,
                ownerClientId: "herdr",
                reset: true
            )
        )
        // Late frame on quarantined streamId 1 & unmapped streamId 99 must be dropped.
        await transport.deliverBinary(Data("GHOST1".utf8), to: 1)
        await transport.deliverBinary(Data("GHOST99".utf8), to: 99)
        await transport.deliverBinary(Data("LIVE2".utf8), to: 2)

        for await event in stream2 {
            if case .output(let data) = event {
                XCTAssertEqual(String(data: data, encoding: .utf8), "LIVE2")
                break
            }
        }

        await transport.releaseHeldUnsubscribes()
        await closeTask.value
        let quarantinedAfter = await backend.isStreamQuarantined(1)
        XCTAssertFalse(quarantinedAfter)
        await backend.shutdown()
    }

    func testBridgeBackendM3HerdrStaysObserveUnderRequestAndReleasesAfterTake() async {
        let transport = MockBridgeTransport()
        let backend = BridgeTerminalBackend(transport: transport)
        let cap = TerminalGrid(cols: 111, rows: 33)

        let stream = await backend.openSession(
            blockId: "herdr:t7",
            sessionId: "sp1",
            intent: .request,
            initialCapacity: cap,
            capabilities: [],
            sessionToken: UUID()
        )

        let subs = await transport.subscribes
        XCTAssertEqual(subs.count, 1)
        XCTAssertEqual(subs[0].fitMode, false, "M3: herdr:* must subscribe observe-only")
        XCTAssertNil(subs[0].cols)
        XCTAssertNil(subs[0].rows)
        XCTAssertEqual(subs[0].history, 200)

        let ownCallsAfterOpen = await transport.ownCalls
        XCTAssertTrue(ownCallsAfterOpen.isEmpty)

        await backend.updateCapacity(TerminalGrid(cols: 95, rows: 28), for: "herdr:t7")
        let resizeCallsWhileObserving = await transport.resizeCalls
        XCTAssertTrue(resizeCallsWhileObserving.isEmpty)

        // Switching between `.watch` and `.request` on `herdr:*` never claims PTY.
        await backend.setIntent(.watch, for: "herdr:t7")
        await backend.setIntent(.request, for: "herdr:t7")
        let ownCallsAfterRequest = await transport.ownCalls
        XCTAssertTrue(ownCallsAfterRequest.isEmpty)

        let displayName = await backend.clientDisplayName(for: "herdr")
        XCTAssertEqual(displayName, "Herdr")

        // First role event must identify Herdr as the owner for the header guest chip.
        var iterator = stream.makeAsyncIterator()
        let firstEvent = await iterator.next()
        XCTAssertEqual(firstEvent, .role(.guest(ownerClientId: "herdr")))

        // Explicit `.take` sends `/own { take: true }` with the cached capacity.
        await backend.setIntent(.take, for: "herdr:t7")
        let ownCallsAfterTake = await transport.ownCalls
        XCTAssertEqual(ownCallsAfterTake.count, 1)
        XCTAssertEqual(ownCallsAfterTake[0].take, true)
        XCTAssertEqual(ownCallsAfterTake[0].cols, 95)
        XCTAssertEqual(ownCallsAfterTake[0].rows, 28)

        // Leaving `.take` back to `.request` releases explicitly.
        await backend.setIntent(.request, for: "herdr:t7")
        let ownCallsAfterRelease = await transport.ownCalls
        XCTAssertEqual(ownCallsAfterRelease.count, 2)
        XCTAssertEqual(ownCallsAfterRelease[1].take, false)

        await backend.shutdown()
    }

    func testUTF8InputSplitterCarryAndInvalidBase64() {
        var carry = Data()
        let part1 = UTF8InputSplitter.split(
            incoming: Data([0x61, 0xF0, 0x9F, 0x9A]), carry: &carry)
        XCTAssertEqual(part1, [.utf8("a")])
        XCTAssertEqual(carry.count, 3)

        let part2 = UTF8InputSplitter.split(incoming: Data([0x80, 0xFF, 0x62]), carry: &carry)
        XCTAssertEqual(
            part2, [.utf8("🚀"), .bytesB64(Data([0xFF]).base64EncodedString()), .utf8("b")])
        XCTAssertTrue(carry.isEmpty)
    }

    func testCompositeBackendRoutesByPrefixAndTokenAndFansOutShutdown() async {
        let primary = SpyBackend()
        let bridge = SpyBackend()
        let shutdownOrder = RecorderBox()
        let composite = CompositeTerminalBackend(
            primaryBackend: primary,
            bridgeBackend: bridge,
            shutdownPrimary: { await shutdownOrder.append("primary") },
            shutdownBridge: { await shutdownOrder.append("bridge") }
        )

        let rexToken = UUID()
        let herdrToken = UUID()
        _ = await composite.openSession(
            blockId: "block:1",
            sessionId: "s1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: rexToken
        )
        _ = await composite.openSession(
            blockId: "herdr:t7",
            sessionId: "herdr-space:sp1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: herdrToken
        )

        await composite.closeSession(blockId: "block:1", sessionToken: rexToken)
        await composite.closeSession(blockId: "herdr:t7", sessionToken: herdrToken)
        await composite.shutdown()

        let primaryEvents = await primary.recordedEvents()
        let bridgeEvents = await bridge.recordedEvents()
        XCTAssertEqual(primaryEvents, ["open:block:1", "close:block:1"])
        XCTAssertEqual(bridgeEvents, ["open:herdr:t7", "close:herdr:t7"])
        let shut = await shutdownOrder.items()
        XCTAssertEqual(Set(shut), ["primary", "bridge"])
    }

    // MARK: - FollowFocusController

    @MainActor
    func testFollowFocusBackendGatingSeqDedupeAndNoFeedbackLoop() async {
        XCTAssertEqual(
            FollowFocusController.classify(bundleIdentifier: "com.superlogical.rex"), .rex)
        XCTAssertEqual(
            FollowFocusController.classify(bundleIdentifier: "app.sheprd.desktop"), .herdr)
        XCTAssertEqual(FollowFocusController.classify(bundleIdentifier: "dev.herdr.mac"), .herdr)
        XCTAssertEqual(
            FollowFocusController.classify(bundleIdentifier: "dev.nathan.rex.mac"), .cockpit)
        XCTAssertEqual(FollowFocusController.classify(bundleIdentifier: "com.apple.Safari"), .other)

        let recorder = RecorderBox()
        var selected: [String] = []
        let controller = FollowFocusController(
            notificationCenter: nil,
            debounce: .milliseconds(20),
            initialBundleIdentifier: "dev.nathan.rex.mac",
            onSubscribe: { backends in
                await recorder.append("sub:\(backends.joined(separator: ","))")
            },
            onUnsubscribe: {
                await recorder.append("unsub")
            },
            onSelectBlock: { blockId in
                selected.append(blockId)
            }
        )

        // Disabled -> zero subscriptions even when Herdr activates.
        controller.handleActivatedBundleIdentifier("app.sheprd.desktop")
        await controller.drainPendingSubscriptions()
        let whileDisabled = await recorder.items()
        XCTAssertTrue(whileDisabled.isEmpty)

        // Enable while Herdr is frontmost -> subscribes only to `herdr`.
        controller.setEnabled(true)
        await controller.drainPendingSubscriptions()
        let afterEnable = await recorder.items()
        XCTAssertEqual(afterEnable, ["sub:herdr"])

        // Mismatching backend ignored (though seq advances monotonically).
        controller.handleFocusChanged(
            ActiveFocusState(
                seq: 1,
                updatedAt: "2026-12-09T00:00:01Z",
                backend: "rex",
                blockId: "block:1",
                byBackend: ActiveFocusByBackend(rex: "block:1", herdr: "herdr:t7")
            )
        )
        // Matching backend delivered after debounce.
        controller.handleFocusChanged(
            ActiveFocusState(
                seq: 2,
                updatedAt: "2026-12-09T00:00:02Z",
                backend: "herdr",
                blockId: "herdr:t7",
                byBackend: ActiveFocusByBackend(rex: "block:1", herdr: "herdr:t7")
            )
        )
        // Duplicate / stale seq dropped.
        controller.handleFocusChanged(
            ActiveFocusState(
                seq: 2,
                updatedAt: "2026-12-09T00:00:02Z",
                backend: "herdr",
                blockId: "herdr:t9",
                byBackend: ActiveFocusByBackend(rex: "block:1", herdr: "herdr:t9")
            )
        )
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(selected, ["herdr:t7"])

        // Occluding window unsubscribes immediately (0 polling while hidden).
        controller.setWindowVisible(false)
        await controller.drainPendingSubscriptions()
        let afterHide = await recorder.items()
        XCTAssertEqual(afterHide, ["sub:herdr", "unsub"])

        // Selecting via `origin: .follow` on CockpitStore triggers zero focusOnMac RPCs and keeps intent.
        let (defaults, _) = makeTestDefaults()
        let transport = MockBridgeTransport(blocks: [
            makeBlock(id: "block:1", backend: "rex"),
            makeBlock(id: "herdr:t7", backend: "herdr"),
        ])
        let store = CockpitStore(
            launchArgs: CockpitLaunchArgs(base: LaunchConfig(demoFlag: false)),
            defaults: defaults,
            transport: transport,
            terminalBackend: SpyBackend()
        )
        await store.boot()
        await transport.emitSnapshot()
        try? await Task.sleep(for: .milliseconds(30))
        store.setOwnershipIntent(.take, for: "block:1")
        store.selectBlock("herdr:t7", origin: .follow)
        XCTAssertEqual(store.selectedBlockId, "herdr:t7")
        XCTAssertEqual(store.focusOnMacCallCount, 0)
        XCTAssertEqual(store.userIntent(for: "block:1"), .take)
        await store.shutdown()
    }

    // MARK: - TerminalFontCatalog & MetricsKey

    @MainActor
    func testTerminalFontCatalogDefaultsFallbackAndMetricsKey() {
        XCTAssertEqual(SwiftTermSurface.defaultFontFamily, "Menlo")
        XCTAssertEqual(SwiftTermSurface.defaultFontSize, 14.0)

        let families = TerminalFontCatalog.availableFamilies()
        XCTAssertGreaterThanOrEqual(families.count, 2)
        XCTAssertEqual(families[0], "Menlo")
        XCTAssertEqual(families[1], TerminalFontCatalog.sfMonoSentinel)

        let sfMono = TerminalFontCatalog.resolveFont(
            family: TerminalFontCatalog.sfMonoSentinel,
            size: 14.0
        )
        let expectedSystemMono = NSFont.monospacedSystemFont(ofSize: 14.0, weight: .regular)
        XCTAssertEqual(sfMono.fontName, expectedSystemMono.fontName)

        let (defaults, _) = makeTestDefaults()
        defaults.set("NonexistentMonoFontXYZ", forKey: "dev.nathan.rex.mac.terminalFontFamily")
        let store = CockpitStore(
            launchArgs: CockpitLaunchArgs(base: LaunchConfig(demoFlag: true)),
            defaults: defaults
        )
        XCTAssertEqual(store.terminalFontFamily, "NonexistentMonoFontXYZ")
        let resolvedFallback = TerminalFontCatalog.resolveFont(
            family: store.terminalFontFamily,
            size: store.terminalFontSize
        )
        XCTAssertEqual(resolvedFallback.familyName, "Menlo")
        XCTAssertEqual(
            defaults.string(forKey: "dev.nathan.rex.mac.terminalFontFamily"),
            "NonexistentMonoFontXYZ",
            "Missing font fallback must preserve the saved UserDefaults preference"
        )

        let menloKey = SwiftTermSurface.metricsKey(
            fontFamily: "Menlo",
            fontSize: 14.0,
            backingScaleFactor: 2.0
        )
        let sfKey = SwiftTermSurface.metricsKey(
            fontFamily: TerminalFontCatalog.sfMonoSentinel,
            fontSize: 14.0,
            backingScaleFactor: 2.0
        )
        XCTAssertNotEqual(menloKey, sfKey)
    }
}

// MARK: - Test Doubles

private actor RecorderBox {
    private var values: [String] = []
    func append(_ value: String) { values.append(value) }
    func items() -> [String] { values }
}

private actor SpyBackend: TerminalBackend {
    private var log: [String] = []
    private var capacities = 0

    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent> {
        await openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities,
            sessionToken: UUID()
        )
    }

    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        log.append("open:\(blockId)")
        return AsyncStream { _ in }
    }

    func closeSession(blockId: String) async {
        log.append("close:\(blockId)")
    }

    func closeSession(blockId: String, sessionToken: UUID) async {
        log.append("close:\(blockId)")
    }

    func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        log.append("intent:\(intent.rawValue):\(blockId)")
    }

    func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        capacities += 1
        log.append("cap:\(grid.cols)x\(grid.rows):\(blockId)")
    }

    func sendInput(_ data: Data, to blockId: String) async {}
    func requestResync(for blockId: String) async {}
    func recordedEvents() -> [String] { log }
    func capacityCount() -> Int { capacities }
}

private actor MockBridgeTransport: RexTransport {
    struct SubscribeCall: Sendable {
        let blockId: String
        let streamId: UInt8
        let fitMode: Bool
        let cols: Int?
        let rows: Int?
        let history: Int?
    }

    struct OwnCall: Sendable {
        let blockId: String
        let take: Bool
        let cols: Int?
        let rows: Int?
    }

    nonisolated let mode: TransportMode = .bridge
    nonisolated let displayEndpoint = "http://127.0.0.1:7460"
    nonisolated let events: AsyncStream<RexTransportEvent>

    private let continuation: AsyncStream<RexTransportEvent>.Continuation
    private let blocks: [BlockSummary]
    private var binaryHandlers: [UInt8: BinaryStreamHandler] = [:]
    private var controlHandler: TerminalControlEventHandler?
    private var holdUnsubscribe = false
    private var unsubscribeWaiters: [CheckedContinuation<Void, Never>] = []

    var fetchScreenCount = 0
    var subscribes: [SubscribeCall] = []
    var ownCalls: [OwnCall] = []
    var resizeCalls: [(String, Int, Int)] = []

    init(blocks: [BlockSummary] = []) {
        self.blocks = blocks
        var captured: AsyncStream<RexTransportEvent>.Continuation!
        self.events = AsyncStream { cont in
            captured = cont
        }
        self.continuation = captured
    }

    func setHoldUnsubscribe(_ hold: Bool) {
        holdUnsubscribe = hold
    }

    func releaseHeldUnsubscribes() {
        holdUnsubscribe = false
        let waiters = unsubscribeWaiters
        unsubscribeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func deliverBinary(_ data: Data, to streamId: UInt8) {
        binaryHandlers[streamId]?(data)
    }

    func deliverControl(_ event: RexTransportEvent) {
        if let controlHandler {
            controlHandler(event)
        } else {
            continuation.yield(event)
        }
    }

    func emitSnapshot() {
        let snap = StateSnapshot(
            protocolVersion: "rex-bridge.v1",
            mode: "live",
            revision: 1,
            generatedAt: "2026-12-09T00:00:00.000Z",
            host: HostInfo(
                hostId: "h1",
                hostName: "my-mac",
                tailnetUrl: "https://example.ts.net",
                directRexUrl: "https://example-rex.ts.net",
                rexApiRevision: 37,
                rexServerVersion: "1.0.2",
                rexConnected: true,
                herdrConnected: true
            ),
            attentionCount: 0,
            counts: PulseSorting.computeCounts(for: blocks),
            sessions: [],
            blocks: blocks,
            voice: .initialOff
        )
        continuation.yield(.snapshot(snap))
    }

    func connect() async {}
    func disconnect() async {}
    func handleForegroundWake() async {}

    func registerBinaryStreamHandler(_ handler: @escaping BinaryStreamHandler, for streamId: UInt8)
        async
    {
        binaryHandlers[streamId] = handler
    }

    func unregisterBinaryStreamHandler(for streamId: UInt8) async {
        binaryHandlers.removeValue(forKey: streamId)
    }

    func setTerminalControlHandler(_ handler: TerminalControlEventHandler?) async {
        controlHandler = handler
    }

    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?
    ) async {
        await subscribeTerminal(
            blockId: blockId,
            streamId: streamId,
            fitMode: fitMode,
            cols: cols,
            rows: rows,
            history: nil
        )
    }

    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?,
        history: Int?
    ) async {
        subscribes.append(
            SubscribeCall(
                blockId: blockId,
                streamId: streamId,
                fitMode: fitMode,
                cols: cols,
                rows: rows,
                history: history
            )
        )
    }

    func unsubscribeTerminal(blockId: String, streamId: UInt8) async {
        if holdUnsubscribe {
            await withCheckedContinuation { cont in
                unsubscribeWaiters.append(cont)
            }
        }
    }

    func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws -> ScreenResponse {
        fetchScreenCount += 1
        throw RexAPIError.network("should not be called")
    }

    func ownBlock(blockId: String, take: Bool, cols: Int?, rows: Int?) async throws
        -> OwnBlockResponse
    {
        ownCalls.append(OwnCall(blockId: blockId, take: take, cols: cols, rows: rows))
        return OwnBlockResponse(
            ok: true,
            blockId: blockId,
            owned: take,
            ownerClientId: take ? "rex-cockpit" : "herdr",
            cols: cols ?? 120,
            rows: rows ?? 40
        )
    }

    func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse {
        resizeCalls.append((blockId, cols, rows))
        return ResizeResponse(ok: true, blockId: blockId, cols: cols, rows: rows)
    }

    func sendTerminalRawInput(blockId: String, data: String) async {}
    func subscribeTranscript(blockId: String) async {}
    func unsubscribeTranscript(blockId: String) async {}
    func subscribeVoice() async {}
    func unsubscribeVoice() async {}

    func fetchHealth() async throws -> HealthResponse {
        try await DemoOfflineTransport().fetchHealth()
    }
    func fetchState() async throws -> StateSnapshot {
        try await DemoOfflineTransport().fetchState()
    }
    func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse {
        try await DemoOfflineTransport().fetchBlockDetail(blockId: blockId)
    }
    func updateBlockMeta(blockId: String, pinned: Bool?, muted: Bool?, unread: Bool?) async throws
        -> MetaUpdateResponse
    {
        try await DemoOfflineTransport().updateBlockMeta(
            blockId: blockId, pinned: pinned, muted: muted, unread: unread)
    }
    func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse {
        try await DemoOfflineTransport().fetchTranscript(blockId: blockId, limit: limit)
    }
    func sendMessage(blockId: String, request: SendRequest) async throws -> SendResponse {
        try await DemoOfflineTransport().sendMessage(blockId: blockId, request: request)
    }
    func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws -> KeyResponse
    {
        try await DemoOfflineTransport().sendKey(
            blockId: blockId, key: key, idempotencyKey: idempotencyKey)
    }
    func answerPrompt(blockId: String, request: PromptAnswerRequest) async throws
        -> PromptAnswerResponse
    {
        try await DemoOfflineTransport().answerPrompt(blockId: blockId, request: request)
    }
    func fetchDiff(blockId: String) async throws -> DiffResponse {
        try await DemoOfflineTransport().fetchDiff(blockId: blockId)
    }
    func focusOnMac(blockId: String) async throws -> FocusMacResponse {
        try await DemoOfflineTransport().focusOnMac(blockId: blockId)
    }
    func fetchActions(query: String) async throws -> ActionsResponse {
        try await DemoOfflineTransport().fetchActions(query: query)
    }
    func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse {
        try await DemoOfflineTransport().performAction(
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
        try await DemoOfflineTransport().createSession(label: label, cwd: cwd, preset: preset)
    }
    func createWindow(sessionId: String, label: String?, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    {
        try await DemoOfflineTransport().createWindow(
            sessionId: sessionId, label: label, cwd: cwd, preset: preset)
    }
    func splitBlock(blockId: String, direction: String, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    {
        try await DemoOfflineTransport().splitBlock(
            blockId: blockId, direction: direction, cwd: cwd, preset: preset)
    }
    func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse {
        try await DemoOfflineTransport().closeBlock(blockId: blockId, confirmed: confirmed)
    }
    func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse {
        try await DemoOfflineTransport().search(query: query, scope: scope, limit: limit)
    }
}
