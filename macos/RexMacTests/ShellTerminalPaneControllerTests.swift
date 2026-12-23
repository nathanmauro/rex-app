import Foundation
import RexCore
import RexCoreUI
import RexTerminalKit
import XCTest

@testable import RexMac

@MainActor
final class ShellTerminalPaneControllerTests: XCTestCase {
    func testFitHereAlwaysResendsTakeEvenWhenIntentIsAlreadyTake() async {
        let backend = RecordingTerminalBackend()
        let controller = makeController(intent: .take, backend: backend)
        let cap = TerminalGrid(cols: 100, rows: 32)
        controller.noteContainerCapacity(cap)

        // `setIntent(.take)` is swallowed when intent is already `.take`.
        controller.setIntent(.take)
        await controller.drainPendingRPCs()
        let intentsAfterSet = await backend.recordedIntents()
        XCTAssertTrue(intentsAfterSet.isEmpty)

        // Explicit `fitHere()` bypasses the guard and sends capacity + `.take`.
        controller.fitHere()
        await controller.drainPendingRPCs()
        let intentsAfterFit = await backend.recordedIntents()
        let capacitiesAfterFit = await backend.recordedCapacities()
        XCTAssertEqual(intentsAfterFit, [.take])
        XCTAssertEqual(capacitiesAfterFit, [cap])

        // Second `fitHere()` after preemption sends `.take` again.
        controller.fitHere()
        await controller.drainPendingRPCs()
        let intentsAfterSecondFit = await backend.recordedIntents()
        XCTAssertEqual(intentsAfterSecondFit, [.take, .take])
    }

    func testOwnerDisplayNameResolvesForGuestAndIgnoresStaleLookups() async {
        let backend = RecordingTerminalBackend()
        await backend.setClientNames([
            "client-a": "Rex.app",
            "client-blank": "   ",
        ])

        let controller = makeController(intent: .request, backend: backend)
        controller.start()
        await controller.drainPendingRPCs()

        await backend.yield(.role(.guest(ownerClientId: "client-a")))
        await waitUntil { controller.ownerDisplayName == "Rex.app" }
        XCTAssertEqual(controller.ownerDisplayName, "Rex.app")

        // Whitespace-only name normalizes to nil so header falls back to "another client".
        await backend.yield(.role(.guest(ownerClientId: "client-blank")))
        await waitUntil { controller.role == .guest(ownerClientId: "client-blank") }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(controller.ownerDisplayName)

        // Slow lookup for an old guest must not overwrite after becoming driver.
        await backend.setNameLookupDelayMs(60)
        await backend.yield(.role(.guest(ownerClientId: "client-a")))
        await waitUntil { controller.role == .guest(ownerClientId: "client-a") }
        await backend.yield(.role(.driver))
        await waitUntil { controller.role == .driver }
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertNil(controller.ownerDisplayName)
    }

    func testClosedEventStopsStreamWithoutRetry() async {
        let backend = RecordingTerminalBackend()
        let controller = makeController(intent: .request, backend: backend)
        controller.start()
        await controller.drainPendingRPCs()
        let openedToken = controller.sessionToken
        XCTAssertNotNil(openedToken)

        await backend.yield(.closed(reason: "block_closed"))
        await waitUntil { controller.closedReason == "block_closed" }
        await controller.drainPendingRPCs()

        XCTAssertNil(controller.sessionToken)
        let logAfterClose = await backend.lifecycleLog()
        XCTAssertEqual(
            logAfterClose,
            [.open(openedToken!), .close(openedToken!)]
        )

        // Further start, resync, input, or intent calls are suppressed.
        controller.start()
        controller.requestResync()
        controller.sendRawInput(Data("ls\r".utf8))
        controller.fitHere()
        await controller.drainPendingRPCs()
        try? await Task.sleep(for: .milliseconds(30))

        let finalLog = await backend.lifecycleLog()
        let resyncs = await backend.resyncCount()
        let inputs = await backend.inputCount()
        let intents = await backend.recordedIntents()
        XCTAssertEqual(finalLog.count, 2)
        XCTAssertEqual(resyncs, 0)
        XCTAssertEqual(inputs, 0)
        XCTAssertTrue(intents.isEmpty)
    }

    func testStopThenStartSerializesTokenKeyedCloseBeforeNextOpen() async throws {
        let backend = RecordingTerminalBackend()
        await backend.setCloseDelayMs(40)

        let controller = makeController(intent: .request, backend: backend)
        controller.start()
        let firstToken = try XCTUnwrap(controller.sessionToken)

        controller.stop()
        controller.start()
        let secondToken = try XCTUnwrap(controller.sessionToken)
        XCTAssertNotEqual(firstToken, secondToken)

        await controller.drainPendingRPCs()
        let log = await backend.lifecycleLog()
        XCTAssertEqual(
            log,
            [.open(firstToken), .close(firstToken), .open(secondToken)]
        )
    }

    func testDemoBackendStaleTokenCloseNeverFinishesNewerStream() async {
        let backend = ShellDemoTerminalBackend()
        let token1 = UUID()
        let token2 = UUID()

        _ = await backend.openSession(
            blockId: "b1",
            sessionId: "s1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: token1
        )
        let stream2 = await backend.openSession(
            blockId: "b1",
            sessionId: "s1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: token2
        )

        // Late close with the superseded token must be ignored.
        await backend.closeSession(blockId: "b1", sessionToken: token1)
        await backend.sendInput(Data("Z".utf8), to: "b1")

        var sawEcho = false
        for await event in stream2 {
            if case .output(let data) = event, data == Data("Z".utf8) {
                sawEcho = true
                break
            }
        }
        XCTAssertTrue(sawEcho, "Newer stream must remain open after a stale token close")
    }

    func testBridgeBackendStaleTokenCloseNeverFinishesNewerStream() async {
        let transport = DemoOfflineTransport()
        let backend = BridgeTerminalBackend(transport: transport)
        let token1 = UUID()
        let token2 = UUID()

        _ = await backend.openSession(
            blockId: "b1",
            sessionId: "s1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: token1
        )
        let stream2 = await backend.openSession(
            blockId: "b1",
            sessionId: "s1",
            intent: .request,
            initialCapacity: nil,
            capabilities: [],
            sessionToken: token2
        )

        await backend.closeSession(blockId: "b1", sessionToken: token1)
        backend.forwardBridgeEvent(
            .terminalReady(
                blockId: "b1",
                streamId: 2,
                cols: 80,
                rows: 24,
                mode2004: true,
                altScreen: false,
                ownerClientId: nil,
                reset: true
            )
        )
        backend.forwardBridgeEvent(
            .terminalData(blockId: "b1", streamId: 2, payload: Data("OK".utf8))
        )

        var sawPayload = false
        for await event in stream2 {
            if case .output(let data) = event, data == Data("OK".utf8) {
                sawPayload = true
                break
            }
        }
        XCTAssertTrue(sawPayload, "Newer bridge stream must survive a stale token close")
    }

    func testSeedAndEpochResetNeverTriggerResync() async {
        let backend = RecordingTerminalBackend()
        let controller = makeController(intent: .request, backend: backend)
        controller.start()
        await controller.drainPendingRPCs()

        await backend.yield(.epochBegan(TerminalGrid(cols: 80, rows: 24)))
        await backend.yield(.seed(.vt(Data("\u{1B}[?1049hALT\u{1B}[?1049lMAIN".utf8))))
        await backend.yield(.seed(.vt(Data("\u{1B}[?1049hSTILL_ALT".utf8))))
        await backend.yield(.epochBegan(TerminalGrid(cols: 80, rows: 24)))
        try? await Task.sleep(for: .milliseconds(40))

        let resyncsBeforeLive = await backend.resyncCount()
        XCTAssertEqual(resyncsBeforeLive, 0)

        // Live exit from alternate screen triggers one resync.
        await backend.yield(.output(Data("\u{1B}[?1049hLIVE".utf8)))
        await backend.yield(.output(Data("\u{1B}[?1049l".utf8)))
        await waitUntil {
            await backend.resyncCount() == 1
        }
        let resyncsAfterLive = await backend.resyncCount()
        XCTAssertEqual(resyncsAfterLive, 1)
    }

    func testTerminalBackgroundFollowsServerThemeOverLocalTheme() async {
        let backend = RecordingTerminalBackend()
        let localA = TerminalTheme(theme: .charcoal)
        let localB = TerminalTheme(theme: .light)
        var server = TerminalTheme(theme: .oled)
        server.background = RexRGB(r: 9, g: 18, b: 27)

        let controller = makeController(intent: .request, theme: localA, backend: backend)
        XCTAssertEqual(controller.terminalBackground, localA.background)

        controller.start()
        await controller.drainPendingRPCs()

        await backend.yield(.theme(server))
        await waitUntil { controller.terminalBackground == server.background }
        XCTAssertEqual(controller.terminalBackground, server.background)

        controller.applyTheme(localB)
        XCTAssertEqual(controller.terminalBackground, server.background)
    }

    // MARK: - Helpers

    private func makeController(
        intent: TerminalOwnershipIntent,
        theme: TerminalTheme = TerminalTheme(theme: .charcoal),
        backend: any TerminalBackend
    ) -> ShellTerminalPaneController {
        ShellTerminalPaneController(
            blockId: "block-1",
            sessionId: "session-1",
            initialGrid: TerminalGrid(cols: 80, rows: 24),
            intent: intent,
            theme: theme,
            fontSize: 13,
            backend: backend
        )
    }

    private func waitUntil(
        timeoutMs: Int = 1_000,
        _ predicate: @escaping () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if await predicate() {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor RecordingTerminalBackend: TerminalBackend {
    enum LifecycleEvent: Equatable, Sendable {
        case open(UUID)
        case close(UUID)
    }

    private var activeToken: UUID?
    private var continuation: AsyncStream<TerminalSessionEvent>.Continuation?
    private var log: [LifecycleEvent] = []
    private var intents: [TerminalOwnershipIntent] = []
    private var capacities: [TerminalGrid] = []
    private var resyncs = 0
    private var inputs = 0
    private var clientNames: [String: String] = [:]
    private var closeDelayMs = 0
    private var nameLookupDelayMs = 0

    func setClientNames(_ names: [String: String]) {
        clientNames = names
    }

    func setCloseDelayMs(_ ms: Int) {
        closeDelayMs = ms
    }

    func setNameLookupDelayMs(_ ms: Int) {
        nameLookupDelayMs = ms
    }

    func yield(_ event: TerminalSessionEvent) {
        continuation?.yield(event)
    }

    func lifecycleLog() -> [LifecycleEvent] { log }
    func recordedIntents() -> [TerminalOwnershipIntent] { intents }
    func recordedCapacities() -> [TerminalGrid] { capacities }
    func resyncCount() -> Int { resyncs }
    func inputCount() -> Int { inputs }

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
        continuation?.finish()
        activeToken = sessionToken
        log.append(.open(sessionToken))
        var captured: AsyncStream<TerminalSessionEvent>.Continuation!
        let stream = AsyncStream<TerminalSessionEvent> { cont in
            captured = cont
        }
        continuation = captured
        return stream
    }

    func closeSession(blockId: String) async {
        continuation?.finish()
        continuation = nil
        activeToken = nil
    }

    func closeSession(blockId: String, sessionToken: UUID) async {
        if closeDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(closeDelayMs))
        }
        log.append(.close(sessionToken))
        guard activeToken == sessionToken else {
            return
        }
        await closeSession(blockId: blockId)
    }

    func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        intents.append(intent)
    }

    func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        capacities.append(grid)
    }

    func sendInput(_ data: Data, to blockId: String) async {
        inputs += 1
    }

    func requestResync(for blockId: String) async {
        resyncs += 1
    }

    func clientDisplayName(for clientId: String) async -> String? {
        if nameLookupDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(nameLookupDelayMs))
        }
        return clientNames[clientId]
    }
}
