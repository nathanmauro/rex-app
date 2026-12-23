import CoreGraphics
import Foundation
import RexCore
import RexFixtures
import RexTerminalKit
import XCTest

// MARK: - Mock Surface

@MainActor
private final class MockTerminalSurface: TerminalSurfaceHosting {
    let platformView = PlatformView()
    var capabilities: SurfaceCapabilities = []
    weak var delegate: (any TerminalSurfaceDelegate)?

    var isAlternateScreenActive = false
    var isUserScrolledBack = false

    private(set) var resets: [TerminalGrid] = []
    private(set) var loadedSeeds: [TerminalSeed] = []
    private(set) var fedChunks: [Data] = []
    private(set) var setGrids: [TerminalGrid] = []
    private(set) var appliedThemes: [TerminalTheme] = []
    private(set) var capacityQueries: [CGSize] = []

    /// Simulates a naughty emulator emitting a DSR/DA reply synchronously during `load` or `feed`
    /// to verify invariant S2 defense-in-depth inside `TerminalPaneController`.
    var syntheticReplyDuringFeed: Data?

    func reset(to grid: TerminalGrid) {
        resets.append(grid)
    }

    func load(_ seed: TerminalSeed) {
        loadedSeeds.append(seed)
        if let reply = syntheticReplyDuringFeed {
            delegate?.surface(self, userInput: reply)
        }
    }

    func feed(_ bytes: Data) {
        fedChunks.append(bytes)
        if let reply = syntheticReplyDuringFeed {
            delegate?.surface(self, userInput: reply)
        }
    }

    func setGrid(_ grid: TerminalGrid) {
        setGrids.append(grid)
    }

    func capacity(for size: CGSize) -> TerminalGrid {
        capacityQueries.append(size)
        return TerminalGrid(
            cols: max(1, Int(size.width / 8)),
            rows: max(1, Int(size.height / 16)),
            cellWidthPx: 8,
            cellHeightPx: 16
        )
    }

    func apply(theme: TerminalTheme) {
        appliedThemes.append(theme)
    }

    var allFedBytes: Data {
        fedChunks.reduce(into: Data()) { $0.append($1) }
    }
}

// MARK: - Mock Backend

private actor MockTerminalBackend: TerminalBackend {
    private var continuations: [String: AsyncStream<TerminalSessionEvent>.Continuation] = [:]

    private(set) var openedBlocks: [String] = []
    private(set) var closedBlocks: [String] = []
    private(set) var updatedCapacities: [(String, TerminalGrid)] = []
    private(set) var receivedInputs: [(String, Data)] = []
    private(set) var resyncRequests: [String] = []
    private(set) var engagementNotes: [String] = []
    private(set) var intents: [(String, TerminalOwnershipIntent)] = []

    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent> {
        openedBlocks.append(blockId)
        var continuation: AsyncStream<TerminalSessionEvent>.Continuation!
        let stream = AsyncStream<TerminalSessionEvent>(bufferingPolicy: .unbounded) { cont in
            continuation = cont
        }
        continuations[blockId] = continuation
        return stream
    }

    func yield(_ event: TerminalSessionEvent, to blockId: String) {
        continuations[blockId]?.yield(event)
    }

    func closeSession(blockId: String) async {
        closedBlocks.append(blockId)
        continuations.removeValue(forKey: blockId)?.finish()
    }

    func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        intents.append((blockId, intent))
    }

    func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        updatedCapacities.append((blockId, grid))
    }

    func sendInput(_ data: Data, to blockId: String) async {
        receivedInputs.append((blockId, data))
    }

    func requestResync(for blockId: String) async {
        resyncRequests.append(blockId)
    }

    func noteUserEngagement(for blockId: String) async {
        engagementNotes.append(blockId)
    }
}

// MARK: - Tests

@MainActor
final class TerminalPaneControllerTests: XCTestCase {
    func testChunked64KiBFeedingPreservesExactStreamOrder() async throws {
        let backend = MockTerminalBackend()
        let surface = MockTerminalSurface()
        let controller = TerminalPaneController(
            backend: backend,
            surface: surface,
            feedChunkSize: 65_536,
            capacityDebounce: .milliseconds(30)
        )

        let grid = TerminalGrid(cols: 120, rows: 40, cellWidthPx: 8, cellHeightPx: 16)
        await controller.open(blockId: "block:1", sessionId: "session:1", intent: .request)

        let payload = Data((0..<200_000).map { UInt8($0 & 0x7F) })
        await backend.yield(.epochBegan(grid), to: "block:1")
        await backend.yield(.seed(.vt(Data("SEED".utf8))), to: "block:1")
        await backend.yield(.output(payload), to: "block:1")
        await backend.yield(.role(.driver), to: "block:1")
        await backend.yield(.fidelity(.exact), to: "block:1")
        await backend.yield(.ended(exitCode: 0), to: "block:1")

        try await waitUntil { surface.allFedBytes.count == 200_000 && controller.hasEnded }

        XCTAssertEqual(surface.resets, [grid])
        XCTAssertEqual(surface.loadedSeeds, [.vt(Data("SEED".utf8))])
        XCTAssertEqual(surface.fedChunks.map(\.count), [65_536, 65_536, 65_536, 3_392])
        XCTAssertEqual(surface.allFedBytes, payload)
        XCTAssertEqual(controller.grid, grid)
        XCTAssertEqual(controller.role, .driver)
        XCTAssertEqual(controller.fidelity, .exact)
        XCTAssertEqual(controller.endedExitCode, 0)

        await controller.close()
    }

    func testInvariantS1ServerAuthoritativeGridAndLiveResizeSuppression() async throws {
        let backend = MockTerminalBackend()
        let surface = MockTerminalSurface()
        let controller = TerminalPaneController(
            backend: backend,
            surface: surface,
            capacityDebounce: .milliseconds(40)
        )

        await controller.open(blockId: "block:1", sessionId: "session:1", intent: .request)

        // During live resize, zero capacity updates fire and `setGrid` is never called.
        controller.beginLiveResize()
        controller.layoutSizeDidChange(CGSize(width: 800, height: 480))
        controller.layoutSizeDidChange(CGSize(width: 960, height: 640))
        try await Task.sleep(for: .milliseconds(80))

        var caps = await backend.updatedCapacities
        XCTAssertTrue(caps.isEmpty, "No capacity RPCs may fire while isLiveResizing == true")
        XCTAssertTrue(surface.setGrids.isEmpty, "S1: layout change must never mutate surface grid")

        // Ending live resize flushes only the final settled capacity after debounce.
        controller.endLiveResize(finalSize: CGSize(width: 1040, height: 640))
        try await Task.sleep(for: .milliseconds(80))

        caps = await backend.updatedCapacities
        XCTAssertEqual(caps.count, 1)
        XCTAssertEqual(
            caps[0].1, TerminalGrid(cols: 130, rows: 40, cellWidthPx: 8, cellHeightPx: 16))
        XCTAssertTrue(surface.setGrids.isEmpty, "S1: setGrid waits for server in-band resize APC")

        // In-band resize APC (.grid) finally updates the surface grid.
        let serverGrid = TerminalGrid(cols: 130, rows: 40, cellWidthPx: 8, cellHeightPx: 16)
        await backend.yield(.grid(serverGrid), to: "block:1")
        try await waitUntil { surface.setGrids == [serverGrid] }
        XCTAssertEqual(controller.grid, serverGrid)

        await controller.close()
    }

    func testInvariantS2DropsEmulatorRepliesDuringLoadAndFeed() async throws {
        let backend = MockTerminalBackend()
        let surface = MockTerminalSurface()
        surface.syntheticReplyDuringFeed = Data("\u{1B}[?62;22c".utf8)

        let controller = TerminalPaneController(backend: backend, surface: surface)
        await controller.open(blockId: "block:1", sessionId: "session:1", intent: .request)

        await backend.yield(.epochBegan(TerminalGrid(cols: 80, rows: 24)), to: "block:1")
        await backend.yield(.seed(.vt(Data("\u{1B}[c".utf8))), to: "block:1")
        await backend.yield(.output(Data("\u{1B}[6n".utf8)), to: "block:1")

        try await waitUntil { surface.fedChunks.count == 1 }
        try await Task.sleep(for: .milliseconds(30))

        var inputs = await backend.receivedInputs
        XCTAssertTrue(
            inputs.isEmpty, "S2: replies emitted synchronously during load/feed must be dropped")

        // Real user input outside load/feed forwards in order and records engagement.
        surface.delegate?.surface(surface, userInput: Data("ls\r".utf8))
        try await waitUntil {
            await backend.receivedInputs.count == 1
        }
        inputs = await backend.receivedInputs
        XCTAssertEqual(inputs[0].1, Data("ls\r".utf8))
        let engagements = await backend.engagementNotes
        XCTAssertEqual(engagements, ["block:1"])

        await controller.close()
    }

    func testResyncDeferredWhileUserScrolledBack() async throws {
        let backend = MockTerminalBackend()
        let surface = MockTerminalSurface()
        let controller = TerminalPaneController(backend: backend, surface: surface)

        await controller.open(blockId: "block:1", sessionId: "session:1", intent: .request)
        await backend.yield(.epochBegan(TerminalGrid(cols: 80, rows: 24)), to: "block:1")
        await backend.yield(.seed(.vt(Data("initial".utf8))), to: "block:1")
        try await waitUntil { surface.loadedSeeds.count == 1 }

        // Scroll up: manual resync, leaving alt-screen, and unsolicited epochBegan all defer.
        surface.isUserScrolledBack = true
        controller.requestResync()
        surface.delegate?.surfaceDidLeaveAlternateScreen(surface)
        await backend.yield(.epochBegan(TerminalGrid(cols: 80, rows: 24)), to: "block:1")
        await backend.yield(.seed(.vt(Data("stale-resync".utf8))), to: "block:1")
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertTrue(controller.isResyncDeferred)
        XCTAssertEqual(
            surface.resets.count, 1, "Must not wipe scrollback while user is scrolled back")
        let resyncsBefore = await backend.resyncRequests
        XCTAssertTrue(resyncsBefore.isEmpty)

        // Return to bottom: deferred resync triggers cleanly once.
        surface.isUserScrolledBack = false
        controller.notifyScrollPositionChanged()
        try await waitUntil { await backend.resyncRequests.count == 1 }
        XCTAssertFalse(controller.isResyncDeferred)

        await controller.close()
    }

    func testDemoTerminalBackendLoadsFixturesAndEchoesInput() async throws {
        let backend = DemoTerminalBackend()
        let surface = MockTerminalSurface()
        let controller = TerminalPaneController(backend: backend, surface: surface)

        let blockId = "block:019af8a0-2001-7000-8000-000000000001"
        await controller.open(
            blockId: blockId,
            sessionId: "session:demo",
            intent: .request
        )

        try await waitUntil { !surface.loadedSeeds.isEmpty && controller.role == .driver }

        XCTAssertEqual(controller.fidelity, .exact)
        XCTAssertEqual(controller.grid?.cols, 118)
        XCTAssertEqual(controller.grid?.rows, 42)

        guard case .vt(let seedBytes)? = surface.loadedSeeds.first else {
            XCTFail("Expected VT seed from DemoTerminalBackend")
            return
        }
        let seedText = String(decoding: seedBytes, as: UTF8.self)
        XCTAssertTrue(seedText.contains("Claude Code"))
        XCTAssertTrue(seedText.contains("\r\n"), "Demo VT fixture should normalize bare LF to CRLF")

        // Typing echoes cleanly (Enter -> CRLF, Backspace -> BS SP BS, Ctrl-C -> ^C CRLF).
        surface.delegate?.surface(surface, userInput: Data("hi\u{7F}!\r\u{03}".utf8))
        try await waitUntil { !surface.allFedBytes.isEmpty }
        let echoed = String(decoding: surface.allFedBytes, as: UTF8.self)
        XCTAssertEqual(echoed, "hi\u{08} \u{08}!\r\n^C\r\n")

        // Explicit bundle initializer also works directly with RexFixturesBundle.bundle.
        let explicitBackend = DemoTerminalBackend(bundle: RexFixturesBundle.bundle)
        let stream = await explicitBackend.openSession(
            blockId: blockId,
            sessionId: "session:demo",
            intent: .watch,
            initialCapacity: nil,
            capabilities: []
        )
        var gotWatchRole = false
        for await event in stream {
            if event == .role(.watching) {
                gotWatchRole = true
                break
            }
        }
        XCTAssertTrue(gotWatchRole)
        await explicitBackend.closeSession(blockId: blockId)
        await controller.close()
    }

    // MARK: - Helper

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition")
    }
}
