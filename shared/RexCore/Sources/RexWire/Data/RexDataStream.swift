import Foundation
import RexTerminalKit
import os

/// Diagnostic counters for a single per-block `RexDataStream` actor.
public struct RexDataStreamStats: Equatable, Sendable {
    public let bytesConsumed: UInt64
    public let freshEpochCount: Int
    public let resumeCount: Int
    public let shedEpochCount: Int
    public let isLive: Bool
    public let sawGhostsnpMagic: Bool
}

/// Thread-safe byte budget tracking yielded-but-unconsumed `.output` and `.seed(.vt)` bytes.
///
/// Paired with `TerminalEventChannel` so a slow or stalled renderer trips the 8 MiB epoch-shedding
/// guard even when the socket read loop drains frames rapidly off `NWConnection`.
final class PendingByteBudget: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)

    var pendingBytes: Int {
        lock.withLock { $0 }
    }

    @discardableResult
    func add(_ count: Int) -> Int {
        guard count > 0 else { return pendingBytes }
        return lock.withLock { state in
            state += count
            return state
        }
    }

    @discardableResult
    func release(_ count: Int) -> Int {
        guard count > 0 else { return pendingBytes }
        return lock.withLock { state in
            state = max(0, state - count)
            return state
        }
    }

    func set(_ value: Int) {
        lock.withLock { $0 = max(0, value) }
    }

    static func byteCost(of event: TerminalSessionEvent) -> Int {
        switch event {
        case .output(let data):
            return data.count
        case .seed(.vt(let data)):
            return data.count
        case .seed(.ghosttySnapshot), .epochBegan, .grid, .theme, .role, .fidelity, .ended, .closed:
            return 0
        }
    }
}

/// Single-consumer pull-driven event queue backed by `PendingByteBudget`.
///
/// Exposes a standard `AsyncStream<TerminalSessionEvent>` without breaking the `TerminalBackend`
/// protocol signature, decrements pending bytes as the consumer pulls each event, and releases
/// queued epoch output immediately on `dropPendingEpochData()` when an epoch is shed.
final class TerminalEventChannel: @unchecked Sendable {
    private struct State {
        var buffer: [TerminalSessionEvent?] = []
        var head = 0
        var waiter: CheckedContinuation<TerminalSessionEvent?, Never>?
        var isFinished = false
    }

    let budget: PendingByteBudget
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(budget: PendingByteBudget = PendingByteBudget()) {
        self.budget = budget
    }

    func yield(_ event: TerminalSessionEvent) {
        let cost = PendingByteBudget.byteCost(of: event)
        let waiter: CheckedContinuation<TerminalSessionEvent?, Never>? = lock.withLock { state in
            guard !state.isFinished else { return nil }
            if let existingWaiter = state.waiter {
                state.waiter = nil
                return existingWaiter
            }
            state.buffer.append(event)
            if cost > 0 {
                budget.add(cost)
            }
            return nil
        }
        waiter?.resume(returning: event)
    }

    /// Discards queued `.epochBegan`, `.seed`, `.output`, and `.grid` events from a shed epoch so
    /// heap usage stays bounded even if the consumer never wakes up across reconnect cycles.
    func dropPendingEpochData() {
        lock.withLock { state in
            guard state.head < state.buffer.count else {
                state.buffer.removeAll(keepingCapacity: false)
                state.head = 0
                budget.set(0)
                return
            }

            var retained: [TerminalSessionEvent?] = []
            var retainedBytes = 0
            for idx in state.head..<state.buffer.count {
                guard let event = state.buffer[idx] else { continue }
                switch event {
                case .epochBegan, .seed, .output, .grid:
                    break
                case .theme, .role, .fidelity, .ended, .closed:
                    retained.append(event)
                    retainedBytes += PendingByteBudget.byteCost(of: event)
                }
            }
            state.buffer = retained
            state.head = 0
            budget.set(retainedBytes)
        }
    }

    func finish() {
        let waiter: CheckedContinuation<TerminalSessionEvent?, Never>? = lock.withLock { state in
            state.isFinished = true
            let pending = state.waiter
            state.waiter = nil
            return pending
        }
        waiter?.resume(returning: nil)
    }

    func makeStream() -> AsyncStream<TerminalSessionEvent> {
        AsyncStream(unfolding: { [self] in
            await self.next()
        })
    }

    private func next() async -> TerminalSessionEvent? {
        if Task.isCancelled {
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enum NextAction {
                    case immediate(TerminalSessionEvent?)
                    case suspended
                }

                let action: NextAction = lock.withLock { state in
                    if Task.isCancelled {
                        return .immediate(nil)
                    }
                    while state.head < state.buffer.count {
                        let popped = state.buffer[state.head]
                        state.buffer[state.head] = nil
                        state.head += 1
                        if state.head == state.buffer.count {
                            state.buffer.removeAll(keepingCapacity: true)
                            state.head = 0
                        } else if state.head >= 64 && state.head * 2 >= state.buffer.count {
                            state.buffer.removeFirst(state.head)
                            state.head = 0
                        }
                        if let event = popped {
                            let cost = PendingByteBudget.byteCost(of: event)
                            if cost > 0 {
                                budget.release(cost)
                            }
                            return .immediate(event)
                        }
                    }
                    if state.isFinished {
                        return .immediate(nil)
                    }
                    state.waiter = continuation
                    return .suspended
                }

                if case .immediate(let result) = action {
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            let waiter: CheckedContinuation<TerminalSessionEvent?, Never>? = lock.withLock {
                state in
                let pending = state.waiter
                state.waiter = nil
                return pending
            }
            waiter?.resume(returning: nil)
        }
    }
}

/// Narrow control-plane seam consumed by `RexDataStream` for deterministic unit tests.
protocol RexDataControlPlane: Sendable {
    var currentClientId: String? { get async }
    func ensureSessionAttached(_ sessionId: String) async throws
    func dataConnect(
        sessionId: String,
        blockId: String,
        dataRefId: String,
        subprotocol: String
    ) async throws -> RexDataTicket
    func terminalFormatWithRetry(
        sessionId: String,
        blockId: String,
        initialMaxBytes: Int
    ) async throws -> TerminalFormatResult
    func terminalModes(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalModesSnapshot
    func terminalSize(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalSizeResult
}

extension RexControlClient: RexDataControlPlane {}

/// Manages the `rex.data.terminal.v1` data socket, chunk-invariant `TerminalStreamFramer`,
/// §1.4 fenced quiet-window VT splice, backed-off auto-resync on non-quiet seeds,
/// exact-byte `RESUME` (with `0x02` backoff), and 8 MiB pending-output epoch shedding for one block.
actor RexDataStream {
    private static let logger = Logger(subsystem: "dev.nathan.rex.wire", category: "RexDataStream")

    static let maxSpliceAttempts = 4
    static let defaultSpliceQuietWindow: Duration = .milliseconds(10)
    static let defaultSpliceRetryQuietBudget: Duration = .milliseconds(250)
    static let defaultBusyAutoResyncQuietWindow: Duration = .milliseconds(40)
    static let busyAutoResyncDelaysMs: [Int] = [100, 400, 1_600]
    static let maxAutoResyncsPerEpoch = busyAutoResyncDelaysMs.count
    static let defaultHealthyLiveResetDuration: Duration = .seconds(5)
    static let shedBackoffBaseMs = 150
    static let shedBackoffCapMs = 5_000

    private static let duplicateStreamBackoffMs: [Int] = [100, 200, 400, 800, 800]
    private static let maxDataWSMessageBytes = 16 * 1_048_576
    private static let maxResumeWindowSeconds = RexWireModule.defaultResumeWindowSeconds

    /// Computes exponential reconnect backoff after `consecutiveSheds` (`150ms * 2^(n-1)`, max 5s).
    static func shedBackoffDuration(consecutiveSheds: Int) -> Duration {
        guard consecutiveSheds > 0 else { return .zero }
        let shift = min(consecutiveSheds - 1, 6)
        let delayMs = min(shedBackoffCapMs, shedBackoffBaseMs * (1 << shift))
        return .milliseconds(delayMs)
    }

    private enum StreamPhase {
        case idle
        case seeking
        case holdingForSplice(initialGrid: TerminalGrid)
        case live
        case waitingToResume(droppedAt: ContinuousClock.Instant)
        case closed

        var name: String {
            switch self {
            case .idle: "idle"
            case .seeking: "seeking"
            case .holdingForSplice: "holdingForSplice"
            case .live: "live"
            case .waitingToResume: "waitingToResume"
            case .closed: "closed"
            }
        }
    }

    private struct HeldItem {
        let startOffset: UInt64
        let endOffset: UInt64
        let payload: Payload

        enum Payload {
            case output(Data)
            case resize(RexResizeAPC)
            case theme(RexThemeAPC)
            case childExited(Int?)
        }
    }

    private struct SpliceAttempt {
        let c0: UInt64
        let format: TerminalFormatResult
        let modes: TerminalModesSnapshot
        let size: TerminalSizeResult
    }

    struct Diagnostics: Equatable, Sendable {
        let phaseName: String
        let consecutiveSheds: Int
        let lastScheduledShedDelay: Duration
        let autoResyncAttemptsInEpoch: Int
        let autoResyncScheduledCount: Int
        let lastSteadyFidelity: TerminalFidelity
        let reconnectToken: Data?
        let previousReconnectToken: Data?
        let isLiveResyncing: Bool
    }

    let blockId: String
    let sessionId: String
    let dataRefId: String
    let capabilities: SurfaceCapabilities
    let maxPendingOutputBytes: Int

    private let unixPath: String
    private let control: any RexDataControlPlane
    private let pendingOutputBudget: PendingByteBudget
    private let onShedEpoch: @Sendable () -> Void
    private let clockNow: @Sendable () -> ContinuousClock.Instant
    private let healthyLiveResetDuration: Duration
    private let spliceQuietWindow: Duration
    private let spliceRetryQuietBudget: Duration
    private let busyAutoResyncQuietWindow: Duration
    private let busyAutoResyncDelays: [Duration]
    private let pendingInboundBytesOverride: (@Sendable () -> Int)?
    private let autoConnectOnShed: Bool
    private let emit: @Sendable (TerminalSessionEvent) -> Void

    private var phase: StreamPhase = .idle
    private var socket: RexWebSocket?
    private var socketGeneration: UInt64 = 0
    private var readerTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private var spliceTask: Task<Void, Never>?
    private var autoResyncTask: Task<Void, Never>?

    private var framer: TerminalStreamFramer?
    private var epochClientId: String?
    private var reconnectToken: Data?
    private var previousReconnectToken: Data?
    private var resumeTtlMs: UInt32 = 60_000
    private var lastByteReceivedAt: ContinuousClock.Instant
    private var lastDataByteReceivedAt: ContinuousClock.Instant?

    private var heldItems: [HeldItem] = []
    private var heldOutputBytes: Int = 0
    private var lastCapturedSpliceAttempt: SpliceAttempt?
    private var isLiveResyncing = false
    private var resyncBuffer: [HeldItem] = []
    private var resyncBufferBytes: Int = 0

    private var currentGrid: TerminalGrid = TerminalGrid(cols: 80, rows: 24)
    private var lastSteadyFidelity: TerminalFidelity = .exact
    private var consecutiveSheds = 0
    private var lastScheduledShedDelay: Duration = .zero
    private var liveEnteredAt: ContinuousClock.Instant?
    private var autoResyncAttemptsInEpoch = 0
    private var autoResyncScheduledCount = 0

    private var controlConnected = true
    private var controlClientId: String?
    private var controlWaiters: [CheckedContinuation<Void, Never>] = []

    private var freshEpochCount = 0
    private var resumeCount = 0
    private var shedEpochCount = 0

    init(
        blockId: String,
        sessionId: String,
        unixPath: String,
        control: any RexDataControlPlane,
        capabilities: SurfaceCapabilities,
        dataRefId: String = RexWireModule.defaultDataRefId,
        maxPendingOutputBytes: Int = RexWireModule.defaultMaxPendingOutputBytes,
        pendingOutputBudget: PendingByteBudget = PendingByteBudget(),
        onShedEpoch: @escaping @Sendable () -> Void = {},
        clockNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        healthyLiveResetDuration: Duration = RexDataStream.defaultHealthyLiveResetDuration,
        spliceQuietWindow: Duration = RexDataStream.defaultSpliceQuietWindow,
        spliceRetryQuietBudget: Duration = RexDataStream.defaultSpliceRetryQuietBudget,
        busyAutoResyncQuietWindow: Duration = RexDataStream.defaultBusyAutoResyncQuietWindow,
        busyAutoResyncDelays: [Duration] = RexDataStream.busyAutoResyncDelaysMs.map {
            .milliseconds($0)
        },
        pendingInboundBytesOverride: (@Sendable () -> Int)? = nil,
        autoConnectOnShed: Bool = true,
        emit: @escaping @Sendable (TerminalSessionEvent) -> Void
    ) {
        self.blockId = blockId
        self.sessionId = sessionId
        self.unixPath = unixPath
        self.control = control
        self.capabilities = capabilities
        self.dataRefId = dataRefId
        self.maxPendingOutputBytes = max(65_536, maxPendingOutputBytes)
        self.pendingOutputBudget = pendingOutputBudget
        self.onShedEpoch = onShedEpoch
        self.clockNow = clockNow
        self.healthyLiveResetDuration = healthyLiveResetDuration
        self.spliceQuietWindow = spliceQuietWindow
        self.spliceRetryQuietBudget = spliceRetryQuietBudget
        self.busyAutoResyncQuietWindow = busyAutoResyncQuietWindow
        self.busyAutoResyncDelays = busyAutoResyncDelays
        self.pendingInboundBytesOverride = pendingInboundBytesOverride
        self.autoConnectOnShed = autoConnectOnShed
        self.lastByteReceivedAt = clockNow()
        self.emit = emit
    }

    func stats() -> RexDataStreamStats {
        RexDataStreamStats(
            bytesConsumed: framer?.bytesConsumed ?? 0,
            freshEpochCount: freshEpochCount,
            resumeCount: resumeCount,
            shedEpochCount: shedEpochCount,
            isLive: {
                if case .live = phase { return true }
                return false
            }(),
            sawGhostsnpMagic: framer?.sawGhostsnpMagic ?? false
        )
    }

    func diagnostics() -> Diagnostics {
        Diagnostics(
            phaseName: phase.name,
            consecutiveSheds: consecutiveSheds,
            lastScheduledShedDelay: lastScheduledShedDelay,
            autoResyncAttemptsInEpoch: autoResyncAttemptsInEpoch,
            autoResyncScheduledCount: autoResyncScheduledCount,
            lastSteadyFidelity: lastSteadyFidelity,
            reconnectToken: reconnectToken,
            previousReconnectToken: previousReconnectToken,
            isLiveResyncing: isLiveResyncing
        )
    }

    func start(controlClientId: String?) {
        guard case .idle = phase else { return }
        self.controlConnected = true
        self.controlClientId = controlClientId
        self.consecutiveSheds = 0
        self.lastScheduledShedDelay = .zero
        self.liveEnteredAt = nil
        scheduleFreshConnect()
    }

    /// Explicit close sending WS `1000` so Rex Server immediately disposes the stream buffer.
    func close(reason: String = "close") async {
        phase = .closed
        cancelSubtasks()
        resumeAllControlWaiters()

        let active = socket
        socket = nil
        socketGeneration &+= 1
        liveEnteredAt = nil
        autoResyncAttemptsInEpoch = 0
        clearHoldBuffers()

        if let active {
            await active.close(code: 1000, reason: reason)
        }
    }

    /// Initiates a transient data-socket drop using WS `1001` (or abrupt cancel) to trigger `RESUME`.
    func dropForResume(sendGoingAway1001: Bool = true) async {
        guard case .live = phase, let active = socket else { return }
        if sendGoingAway1001 {
            await active.close(code: 1001, reason: "going_away")
        } else {
            active.abort(reason: "abrupt_drop")
        }
    }

    /// Runs a §1.4 fenced resync on the live stream (re-seeds without dropping the data socket).
    func requestResync() {
        startLiveResyncIfLive(expectedGeneration: socketGeneration)
    }

    private func startLiveResyncIfLive(expectedGeneration: UInt64) {
        guard expectedGeneration == socketGeneration else { return }
        guard case .live = phase, !capabilities.contains(.ghosttySnapshot) else { return }
        guard !isLiveResyncing else { return }

        autoResyncTask?.cancel()
        autoResyncTask = nil
        isLiveResyncing = true
        resyncBuffer.removeAll(keepingCapacity: true)
        resyncBufferBytes = 0

        let generation = socketGeneration
        spliceTask?.cancel()
        spliceTask = Task { [weak self] in
            await self?.runLiveResync(expectedGeneration: generation)
        }
    }

    /// Updates control-plane connectivity state so `RESUME` stays strictly gated on control `resumed`.
    func notifyControlDisconnected() {
        controlConnected = false
    }

    func notifyControlConnected(clientId: String, resumed: Bool) {
        controlConnected = true
        controlClientId = clientId
        resumeAllControlWaiters()

        guard case .closed = phase else {
            if !resumed, epochClientId != nil, epochClientId != clientId {
                // Control lost its client_id: old data stream cannot survive or resume -> fresh epoch.
                shedAndReconnect(reason: "control_restarted")
            }
            return
        }
    }

    // MARK: - Internal Test Seams

    func testInstallFramer(
        nonce: UInt64,
        initialPhase: TerminalStreamFramer.Phase,
        live: Bool = false,
        reconnectToken: Data? = nil,
        grid: TerminalGrid = TerminalGrid(cols: 80, rows: 24)
    ) {
        socketGeneration &+= 1
        cancelSubtasks()
        clearHoldBuffers()
        currentGrid = grid
        framer = TerminalStreamFramer(
            channelNonce: nonce,
            initialPhase: initialPhase,
            captureSnapshot: capabilities.contains(.ghosttySnapshot)
        )
        self.reconnectToken = reconnectToken
        self.previousReconnectToken = nil
        self.autoResyncAttemptsInEpoch = 0
        self.autoResyncScheduledCount = 0
        self.lastByteReceivedAt = clockNow()
        self.lastDataByteReceivedAt = nil
        if live {
            self.phase = .live
            self.liveEnteredAt = clockNow()
        } else {
            self.phase = .seeking
            self.liveEnteredAt = nil
        }
    }

    func testHandleBinaryFrame(_ data: Data, bufferedBytes: Int = 0) {
        handleBinaryFrame(data, bufferedBytes: bufferedBytes, generation: socketGeneration)
    }

    func testRotateReconnectToken(to newToken: Data) {
        rotateReconnectToken(to: newToken)
    }

    func testAwaitSpliceCompletion() async {
        if let task = spliceTask {
            await task.value
        }
    }

    func testRunLiveResyncNow() async {
        guard case .live = phase, !capabilities.contains(.ghosttySnapshot) else { return }
        autoResyncTask?.cancel()
        autoResyncTask = nil
        isLiveResyncing = true
        resyncBuffer.removeAll(keepingCapacity: true)
        resyncBufferBytes = 0
        await runLiveResync(expectedGeneration: socketGeneration)
    }

    // MARK: - Connection & Handshake Loops

    private func scheduleFreshConnect(initialDelay: Duration = .zero) {
        guard !isClosed else { return }
        lifecycleTask?.cancel()
        socketGeneration &+= 1
        let expectedGen = socketGeneration
        lifecycleTask = Task { [weak self] in
            await self?.runConnectFreshLoop(
                expectedGeneration: expectedGen,
                initialDelay: initialDelay
            )
        }
    }

    private func runConnectFreshLoop(
        expectedGeneration: UInt64,
        initialDelay: Duration = .zero
    ) async {
        if initialDelay > .zero {
            try? await Task.sleep(for: initialDelay)
            guard isGenerationActive(expectedGeneration) else { return }
        }

        var attempt = 0

        while isGenerationActive(expectedGeneration) {
            if !controlConnected {
                emit(.fidelity(.approximate(.disconnected)))
                await waitForControlConnected()
                guard isGenerationActive(expectedGeneration) else { return }
                continue
            }

            do {
                try await control.ensureSessionAttached(sessionId)
                guard isGenerationActive(expectedGeneration) else { return }

                let ticketResponse = try await control.dataConnect(
                    sessionId: sessionId,
                    blockId: blockId,
                    dataRefId: dataRefId,
                    subprotocol: RexWireModule.dataProtocol
                )
                guard isGenerationActive(expectedGeneration) else { return }

                let ticketBytes = try RexDataHandshakeCodec.decodeBase64UrlTicket(
                    ticketResponse.ticket)
                let helloFrame = try RexDataHandshakeCodec.encodeHello(ticket: ticketBytes)

                let ws = try await RexWebSocket.connect(
                    unixPath: unixPath,
                    path: "/api/data",
                    subprotocol: RexWireModule.dataProtocol,
                    maxMessageBytes: Self.maxDataWSMessageBytes,
                    timeout: .seconds(5)
                )
                guard isGenerationActive(expectedGeneration) else {
                    await ws.close(code: 1000, reason: "stale_connect")
                    return
                }

                do {
                    try await ws.sendBinary(helloFrame)
                    guard isGenerationActive(expectedGeneration) else {
                        await ws.close(code: 1000, reason: "stale_connect")
                        return
                    }

                    let (handshake, trailing) = try await awaitHandshake(on: ws)
                    guard isGenerationActive(expectedGeneration) else {
                        await ws.close(code: 1000, reason: "stale_connect")
                        return
                    }

                    switch handshake {
                    case .welcome(let welcome):
                        let currentCid = await control.currentClientId ?? controlClientId
                        guard isGenerationActive(expectedGeneration) else {
                            await ws.close(code: 1000, reason: "stale_connect")
                            return
                        }
                        await installFreshSocket(
                            ws: ws,
                            welcome: welcome,
                            clientId: currentCid,
                            trailing: trailing,
                            expectedGeneration: expectedGeneration
                        )
                        return

                    case .reject(let reject):
                        ws.abort(reason: "hello rejected 0x\(String(reject.reasonCode, radix: 16))")
                        if reject.reason == .duplicateStream,
                            attempt < Self.duplicateStreamBackoffMs.count
                        {
                            let delayMs = Self.duplicateStreamBackoffMs[attempt]
                            attempt += 1
                            try? await Task.sleep(for: .milliseconds(delayMs))
                            guard isGenerationActive(expectedGeneration) else { return }
                            continue
                        }
                        throw RexWireError.dataRejected(
                            code: reject.reasonCode, reason: reject.reason)
                    }
                } catch {
                    if !isGenerationActive(expectedGeneration) {
                        await ws.close(code: 1000, reason: "stale_connect")
                        return
                    }
                    ws.abort(reason: error.localizedDescription)
                    throw error
                }
            } catch {
                guard isGenerationActive(expectedGeneration) else { return }
                if error.isRexNotFound {
                    // The block is gone (closed or destroyed): retrying would 404 forever.
                    Self.logger.info(
                        "data.connect 404 for \(self.blockId, privacy: .public); block closed"
                    )
                    emit(.closed(reason: "not_found"))
                    return
                }
                Self.logger.warning(
                    "Fresh data connect failed for \(self.blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                emit(.fidelity(.approximate(.disconnected)))
                let delayMs = min(5_000, 200 * (1 << min(attempt, 4)))
                attempt += 1
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard isGenerationActive(expectedGeneration) else { return }
            }
        }
    }

    private func scheduleResumeOrFresh(droppedAt: ContinuousClock.Instant) {
        guard !isClosed else { return }
        lifecycleTask?.cancel()
        socketGeneration &+= 1
        let expectedGen = socketGeneration
        lifecycleTask = Task { [weak self] in
            await self?.runResumeThenFallback(
                droppedAt: droppedAt,
                expectedGeneration: expectedGen
            )
        }
    }

    private func runResumeThenFallback(
        droppedAt: ContinuousClock.Instant,
        expectedGeneration: UInt64
    ) async {
        // If control is down, wait for control to settle (`resumed: true` vs `false`) first.
        if !controlConnected {
            emit(.fidelity(.approximate(.disconnected)))
            await waitForControlConnected()
        }

        guard isGenerationActive(expectedGeneration) else { return }

        guard canAttemptResume(droppedAt: droppedAt) else {
            reconnectToken = nil
            previousReconnectToken = nil
            await runConnectFreshLoop(expectedGeneration: expectedGeneration)
            return
        }

        var duplicateAttempt = 0
        var triedPreviousToken = false

        while isGenerationActive(expectedGeneration) && canAttemptResume(droppedAt: droppedAt) {
            guard let activeFramer = framer, let token = reconnectToken else {
                break
            }

            let consumed = activeFramer.bytesConsumed

            do {
                let resumeFrame = try RexDataHandshakeCodec.encodeResume(
                    reconnectToken: token,
                    bytesConsumed: consumed
                )
                let ws = try await RexWebSocket.connect(
                    unixPath: unixPath,
                    path: "/api/data",
                    subprotocol: RexWireModule.dataProtocol,
                    maxMessageBytes: Self.maxDataWSMessageBytes,
                    timeout: .seconds(5)
                )
                guard isGenerationActive(expectedGeneration) else {
                    await ws.close(code: 1000, reason: "stale_resume")
                    return
                }

                do {
                    try await ws.sendBinary(resumeFrame)
                    guard isGenerationActive(expectedGeneration) else {
                        await ws.close(code: 1000, reason: "stale_resume")
                        return
                    }

                    let (handshake, trailing) = try await awaitHandshake(on: ws)
                    guard isGenerationActive(expectedGeneration) else {
                        await ws.close(code: 1000, reason: "stale_resume")
                        return
                    }

                    switch handshake {
                    case .welcome(let welcome):
                        await installResumedSocket(
                            ws: ws,
                            welcome: welcome,
                            trailing: trailing,
                            expectedGeneration: expectedGeneration
                        )
                        return

                    case .reject(let reject):
                        ws.abort(
                            reason: "resume rejected 0x\(String(reject.reasonCode, radix: 16))")
                        switch reject.reason {
                        case .duplicateStream:
                            if duplicateAttempt < Self.duplicateStreamBackoffMs.count {
                                let delayMs = Self.duplicateStreamBackoffMs[duplicateAttempt]
                                duplicateAttempt += 1
                                try? await Task.sleep(for: .milliseconds(delayMs))
                                guard isGenerationActive(expectedGeneration) else { return }
                                continue
                            }
                            reconnectToken = nil
                            previousReconnectToken = nil
                            await runConnectFreshLoop(expectedGeneration: expectedGeneration)
                            return

                        case .closedOrUndercount, .malformedOrOvercount:
                            // 0x03 or 0x05 permanently ends the waiting server stream -> fresh epoch.
                            reconnectToken = nil
                            previousReconnectToken = nil
                            await runConnectFreshLoop(expectedGeneration: expectedGeneration)
                            return

                        case .badOrExpiredTicketOrToken:
                            if !triedPreviousToken,
                                let prev = previousReconnectToken,
                                prev != token
                            {
                                triedPreviousToken = true
                                reconnectToken = prev
                                try? await Task.sleep(for: .milliseconds(100))
                                guard isGenerationActive(expectedGeneration) else { return }
                                continue
                            }
                            reconnectToken = nil
                            previousReconnectToken = nil
                            await runConnectFreshLoop(expectedGeneration: expectedGeneration)
                            return

                        case .rateLimited, .internalError, .wrongSubprotocol, .none:
                            try? await Task.sleep(for: .milliseconds(250))
                            guard isGenerationActive(expectedGeneration) else { return }
                            reconnectToken = nil
                            previousReconnectToken = nil
                            await runConnectFreshLoop(expectedGeneration: expectedGeneration)
                            return
                        }
                    }
                } catch {
                    if !isGenerationActive(expectedGeneration) {
                        await ws.close(code: 1000, reason: "stale_resume")
                        return
                    }
                    ws.abort(reason: error.localizedDescription)
                    throw error
                }
            } catch {
                guard isGenerationActive(expectedGeneration) else { return }
                Self.logger.warning(
                    "Data RESUME failed for \(self.blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                try? await Task.sleep(for: .milliseconds(200))
                guard isGenerationActive(expectedGeneration) else { return }
                if !controlConnected {
                    emit(.fidelity(.approximate(.disconnected)))
                    await waitForControlConnected()
                    guard isGenerationActive(expectedGeneration) else { return }
                }
            }
        }

        guard isGenerationActive(expectedGeneration) else { return }
        reconnectToken = nil
        previousReconnectToken = nil
        await runConnectFreshLoop(expectedGeneration: expectedGeneration)
    }

    private func canAttemptResume(droppedAt: ContinuousClock.Instant) -> Bool {
        guard controlConnected else { return false }
        guard let epochCid = epochClientId, let liveCid = controlClientId, epochCid == liveCid
        else {
            return false
        }
        guard framer != nil, reconnectToken != nil else { return false }

        let ttlDuration = Duration.milliseconds(Int64(resumeTtlMs))
        let capDuration = Duration.seconds(Self.maxResumeWindowSeconds)
        let allowed = ttlDuration < capDuration ? ttlDuration : capDuration
        return droppedAt.duration(to: clockNow()) <= allowed
    }

    private func awaitHandshake(
        on ws: RexWebSocket
    ) async throws -> (RexDataHandshake, Data) {
        var iterator = ws.events.makeAsyncIterator()
        var decoder = RexDataHandshakeDecoder()

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            ws.abort(reason: "data handshake timed out")
        }
        defer { timeoutTask.cancel() }

        while let event = await iterator.next() {
            switch event {
            case .binary(let data):
                ws.markInboundBytesDrained(data.count)
                if let decoded = try decoder.feed(data) {
                    return (decoded.handshake, decoded.trailing)
                }
            case .text(let data):
                ws.markInboundBytesDrained(data.count)
                throw RexWireError.invalidHandshake("Unexpected text frame on rex.data.terminal.v1")
            case .pong:
                continue
            case .closed(let code, let reason, _):
                throw RexWireError.closed(code: code, reason: reason)
            }
        }

        throw RexWireError.closed(code: nil, reason: "Data socket closed before WELCOME/REJECT")
    }

    private func installFreshSocket(
        ws: RexWebSocket,
        welcome: RexDataWelcome,
        clientId: String?,
        trailing: Data,
        expectedGeneration: UInt64
    ) async {
        guard isGenerationActive(expectedGeneration) else {
            await ws.close(code: 1000, reason: "stale_fresh_install")
            return
        }

        readerTask?.cancel()
        spliceTask?.cancel()
        autoResyncTask?.cancel()
        clearHoldBuffers()

        socket = ws
        socketGeneration &+= 1
        let generation = socketGeneration

        epochClientId = clientId
        previousReconnectToken = nil
        reconnectToken = welcome.reconnectToken
        resumeTtlMs = welcome.resumeTtlMs > 0 ? welcome.resumeTtlMs : 60_000
        autoResyncAttemptsInEpoch = 0
        liveEnteredAt = nil
        freshEpochCount += 1

        framer = TerminalStreamFramer(
            channelNonce: welcome.channelNonce,
            initialPhase: .seeking,
            captureSnapshot: capabilities.contains(.ghosttySnapshot)
        )
        phase = .seeking
        lastByteReceivedAt = clockNow()
        lastDataByteReceivedAt = nil

        if !trailing.isEmpty {
            processPostWelcomeBytes(trailing, generation: generation)
        }

        guard socketGeneration == generation, !isClosed else { return }
        startReadLoop(ws: ws, generation: generation)
    }

    private func installResumedSocket(
        ws: RexWebSocket,
        welcome: RexDataWelcome,
        trailing: Data,
        expectedGeneration: UInt64
    ) async {
        guard isGenerationActive(expectedGeneration), framer != nil else {
            await ws.close(code: 1000, reason: "stale_resume_install")
            return
        }

        readerTask?.cancel()

        socket = ws
        socketGeneration &+= 1
        let generation = socketGeneration

        // Keep existing framer & cumulative `bytesConsumed` intact; preserve old token across rotation.
        rotateReconnectToken(to: welcome.reconnectToken)
        resumeTtlMs = welcome.resumeTtlMs > 0 ? welcome.resumeTtlMs : 60_000
        framer?.addNonce(welcome.channelNonce)
        resumeCount += 1

        phase = .live
        if liveEnteredAt == nil {
            liveEnteredAt = clockNow()
        }
        lastByteReceivedAt = clockNow()
        emit(.fidelity(lastSteadyFidelity))

        if !trailing.isEmpty {
            processPostWelcomeBytes(trailing, generation: generation)
        }

        guard socketGeneration == generation, !isClosed else { return }
        startReadLoop(ws: ws, generation: generation)
    }

    private func rotateReconnectToken(to newToken: Data) {
        let oldToken = reconnectToken
        previousReconnectToken = (oldToken != newToken) ? oldToken : nil
        reconnectToken = newToken
    }

    private func startReadLoop(
        ws: RexWebSocket,
        generation: UInt64
    ) {
        readerTask = Task { [weak self] in
            for await event in ws.events {
                guard let self else { return }
                switch event {
                case .binary(let data):
                    let bufferedBeforeDrain = ws.pendingInboundBytes
                    ws.markInboundBytesDrained(data.count)
                    await self.handleBinaryFrame(
                        data,
                        bufferedBytes: bufferedBeforeDrain,
                        generation: generation
                    )
                case .text(let data):
                    ws.markInboundBytesDrained(data.count)
                case .pong:
                    break
                case .closed(let code, let reason, _):
                    await self.handleSocketDropped(
                        generation: generation,
                        code: code,
                        reason: reason
                    )
                    return
                }
            }
            await self?.handleSocketDropped(generation: generation, code: nil, reason: "eof")
        }
    }

    private func handleBinaryFrame(_ data: Data, bufferedBytes: Int, generation: UInt64) {
        guard generation == socketGeneration, !isClosed else { return }

        switch phase {
        case .seeking:
            // Exempt `.seeking` from the 8 MiB guard because GHOSTSNP snapshots can reach 64 MiB.
            break

        case .holdingForSplice(let initialGrid):
            if bufferedBytes > maxPendingOutputBytes {
                handleSpliceHoldOverflow(generation: generation, initialGrid: initialGrid)
                return
            }

        case .live:
            // Count both unread socket bytes AND yielded-but-unconsumed consumer bytes (C1).
            let totalPending = bufferedBytes + pendingOutputBudget.pendingBytes
            if totalPending > maxPendingOutputBytes {
                shedAndReconnect(reason: "pending_output_exceeded_8mib")
                return
            }

        case .idle, .waitingToResume, .closed:
            return
        }

        processPostWelcomeBytes(data, generation: generation)
    }

    /// Atomically advances `framer.bytesConsumed` and processes emitted outputs in one actor step.
    private func processPostWelcomeBytes(_ chunk: Data, generation: UInt64) {
        guard generation == socketGeneration, var activeFramer = framer else { return }

        let startOffset = activeFramer.bytesConsumed
        let outputs = activeFramer.feed(chunk)
        let endOffset = activeFramer.bytesConsumed
        framer = activeFramer

        if !chunk.isEmpty {
            let timestamp = clockNow()
            lastByteReceivedAt = timestamp
            lastDataByteReceivedAt = timestamp
        }

        var pendingSnapshot: Data?

        for output in outputs {
            switch output {
            case .protocolViolation(let detail):
                Self.logger.error(
                    "Protocol violation on \(self.blockId, privacy: .public): \(detail, privacy: .public)"
                )
                shedAndReconnect(reason: "protocol_violation")
                return

            case .snapshot(let snapshotData):
                pendingSnapshot = snapshotData

            case .apc(.resize(let resize)):
                switch phase {
                case .seeking:
                    let grid = resize.grid
                    currentGrid = grid
                    if capabilities.contains(.ghosttySnapshot), let snap = pendingSnapshot {
                        pendingSnapshot = nil
                        phase = .live
                        liveEnteredAt = clockNow()
                        lastSteadyFidelity = .exact
                        emit(.epochBegan(grid))
                        emit(.seed(.ghosttySnapshot(snap)))
                        emit(.fidelity(.exact))
                    } else {
                        phase = .holdingForSplice(initialGrid: grid)
                        heldItems.removeAll(keepingCapacity: true)
                        heldOutputBytes = 0
                        lastCapturedSpliceAttempt = nil
                        startInitialSplice(generation: generation, initialGrid: grid)
                    }

                case .holdingForSplice:
                    heldItems.append(
                        HeldItem(
                            startOffset: startOffset, endOffset: endOffset, payload: .resize(resize)
                        )
                    )

                case .live:
                    currentGrid = resize.grid
                    if isLiveResyncing {
                        resyncBuffer.append(
                            HeldItem(
                                startOffset: startOffset, endOffset: endOffset,
                                payload: .resize(resize))
                        )
                    }
                    emit(.grid(resize.grid))

                case .idle, .waitingToResume, .closed:
                    break
                }

            case .apc(.theme(let themeAPC)):
                switch phase {
                case .holdingForSplice:
                    heldItems.append(
                        HeldItem(
                            startOffset: startOffset, endOffset: endOffset,
                            payload: .theme(themeAPC))
                    )
                case .live:
                    if isLiveResyncing {
                        resyncBuffer.append(
                            HeldItem(
                                startOffset: startOffset, endOffset: endOffset,
                                payload: .theme(themeAPC))
                        )
                    }
                    if let theme = themeAPC.makeTerminalTheme() {
                        emit(.theme(theme))
                    }
                default:
                    break
                }

            case .apc(.childExited(let exitCode)):
                switch phase {
                case .holdingForSplice:
                    heldItems.append(
                        HeldItem(
                            startOffset: startOffset,
                            endOffset: endOffset,
                            payload: .childExited(exitCode)
                        )
                    )
                case .live:
                    if isLiveResyncing {
                        resyncBuffer.append(
                            HeldItem(
                                startOffset: startOffset,
                                endOffset: endOffset,
                                payload: .childExited(exitCode)
                            )
                        )
                    }
                    emit(.ended(exitCode: exitCode))
                default:
                    break
                }

            case .vt(let vtBytes):
                switch phase {
                case .holdingForSplice(let initialGrid):
                    heldOutputBytes += vtBytes.count
                    heldItems.append(
                        HeldItem(
                            startOffset: startOffset, endOffset: endOffset,
                            payload: .output(vtBytes))
                    )
                    if heldOutputBytes > maxPendingOutputBytes {
                        handleSpliceHoldOverflow(generation: generation, initialGrid: initialGrid)
                        return
                    }

                case .live:
                    if isLiveResyncing {
                        resyncBufferBytes += vtBytes.count
                        if resyncBufferBytes > maxPendingOutputBytes {
                            // Abort only the in-flight resync; never drop a healthy live stream.
                            spliceTask?.cancel()
                            spliceTask = nil
                            isLiveResyncing = false
                            resyncBuffer.removeAll(keepingCapacity: false)
                            resyncBufferBytes = 0
                            scheduleBusyAutoResync(expectedGeneration: generation)
                        } else {
                            resyncBuffer.append(
                                HeldItem(
                                    startOffset: startOffset, endOffset: endOffset,
                                    payload: .output(vtBytes))
                            )
                        }
                    }

                    if pendingOutputBudget.pendingBytes + vtBytes.count > maxPendingOutputBytes {
                        shedAndReconnect(reason: "pending_output_exceeded_8mib")
                        return
                    }
                    emit(.output(vtBytes))

                default:
                    break
                }
            }
        }

        resetShedBackoffIfHealthyLive()
    }

    private func handleSocketDropped(generation: UInt64, code: UInt16?, reason: String) {
        guard generation == socketGeneration, !isClosed else { return }

        socket = nil
        readerTask = nil
        spliceTask?.cancel()
        spliceTask = nil
        autoResyncTask?.cancel()
        autoResyncTask = nil
        isLiveResyncing = false
        resyncBuffer.removeAll(keepingCapacity: false)
        resyncBufferBytes = 0

        let wasLive: Bool
        if case .live = phase {
            wasLive = true
        } else {
            wasLive = false
        }

        // Only RESUME from `.live` (never from `.seeking` or `.holdingForSplice`).
        // WS 1000 indicates a terminal close on the server, so start fresh.
        if wasLive && code != 1000 && reconnectToken != nil {
            let droppedAt = clockNow()
            phase = .waitingToResume(droppedAt: droppedAt)
            emit(.fidelity(.approximate(.disconnected)))
            scheduleResumeOrFresh(droppedAt: droppedAt)
        } else {
            clearHoldBuffers()
            reconnectToken = nil
            previousReconnectToken = nil
            liveEnteredAt = nil
            phase = .idle
            emit(.fidelity(.approximate(.disconnected)))
            scheduleFreshConnect()
        }
    }

    /// Sheds the current epoch past 8 MiB pending output (or protocol error): closes with WS `1000`,
    /// drops buffered output belonging to the shed epoch, and reconnects with exponential backoff.
    func shedAndReconnect(reason: String) {
        guard !isClosed else { return }
        resetShedBackoffIfHealthyLive()
        consecutiveSheds += 1
        let backoff = Self.shedBackoffDuration(consecutiveSheds: consecutiveSheds)
        lastScheduledShedDelay = backoff
        shedEpochCount += 1

        Self.logger.warning(
            "Shedding data epoch for \(self.blockId, privacy: .public): \(reason, privacy: .public) (consecutive=\(self.consecutiveSheds, privacy: .public), backoff=\(String(describing: backoff), privacy: .public))"
        )

        let active = socket
        socket = nil
        socketGeneration &+= 1
        readerTask?.cancel()
        readerTask = nil
        spliceTask?.cancel()
        spliceTask = nil
        autoResyncTask?.cancel()
        autoResyncTask = nil

        clearHoldBuffers()
        onShedEpoch()
        reconnectToken = nil
        previousReconnectToken = nil
        framer = nil
        liveEnteredAt = nil
        autoResyncAttemptsInEpoch = 0
        phase = .idle

        if let active {
            Task {
                await active.close(code: 1000, reason: reason)
            }
        }

        if autoConnectOnShed {
            scheduleFreshConnect(initialDelay: backoff)
        }
    }

    private func resetShedBackoffIfHealthyLive() {
        guard consecutiveSheds > 0, case .live = phase, let entered = liveEnteredAt else {
            return
        }
        if entered.duration(to: clockNow()) >= healthyLiveResetDuration {
            consecutiveSheds = 0
        }
    }

    // MARK: - §1.4 Fenced Quiet-Window Splice & Auto-Resync

    private func startInitialSplice(generation: UInt64, initialGrid: TerminalGrid) {
        spliceTask?.cancel()
        spliceTask = Task { [weak self] in
            await self?.runInitialSplice(expectedGeneration: generation, initialGrid: initialGrid)
        }
    }

    private func handleSpliceHoldOverflow(generation: UInt64, initialGrid: TerminalGrid) {
        guard generation == socketGeneration, case .holdingForSplice = phase else { return }

        Self.logger.warning(
            "Splice hold exceeded \(self.maxPendingOutputBytes, privacy: .public) B for \(self.blockId, privacy: .public); committing approximate busy seed"
        )

        spliceTask?.cancel()
        spliceTask = nil

        let items = heldItems
        heldItems.removeAll(keepingCapacity: false)
        heldOutputBytes = 0
        let fallbackAttempt = lastCapturedSpliceAttempt
        lastCapturedSpliceAttempt = nil

        let fidelity: TerminalFidelity = .approximate(.busy)
        lastSteadyFidelity = fidelity
        phase = .live
        liveEnteredAt = clockNow()

        let attempt =
            fallbackAttempt
            ?? SpliceAttempt(
                c0: 0,
                format: TerminalFormatResult(content: ""),
                modes: TerminalModesSnapshot(),
                size: TerminalSizeResult(
                    columns: initialGrid.cols,
                    rows: initialGrid.rows,
                    cellWidthPx: initialGrid.cellWidthPx,
                    cellHeightPx: initialGrid.cellHeightPx,
                    owner: nil,
                    desired: []
                )
            )

        commitSeed(
            attempt: attempt,
            baseGrid: initialGrid,
            items: items,
            fidelity: fidelity,
            maxTailOutputBytes: maxPendingOutputBytes
        )
        scheduleBusyAutoResync(expectedGeneration: generation)
    }

    private func runInitialSplice(expectedGeneration: UInt64, initialGrid: TerminalGrid) async {
        guard
            let (attempt, wasQuiet) = await captureFencedSeed(
                expectedGeneration: expectedGeneration)
        else {
            if expectedGeneration == socketGeneration, !isClosed {
                shedAndReconnect(reason: "initial_splice_rpc_failed")
            }
            return
        }

        guard expectedGeneration == socketGeneration, case .holdingForSplice = phase else {
            return
        }

        let items = heldItems
        heldItems.removeAll(keepingCapacity: false)
        heldOutputBytes = 0
        lastCapturedSpliceAttempt = nil

        let classification = SeedComposer.classify(for: attempt.modes, wasQuiet: wasQuiet)
        lastSteadyFidelity = classification.fidelity
        phase = .live
        liveEnteredAt = clockNow()

        commitSeed(
            attempt: attempt,
            baseGrid: initialGrid,
            items: items,
            fidelity: classification.fidelity
        )

        // Schedule auto-resync whenever `!wasQuiet`, including non-quiet alternate-screen seeds (H3).
        if !classification.wasQuiet {
            scheduleBusyAutoResync(expectedGeneration: expectedGeneration)
        }
    }

    private func runLiveResync(expectedGeneration: UInt64) async {
        defer {
            if expectedGeneration == socketGeneration {
                isLiveResyncing = false
                resyncBuffer.removeAll(keepingCapacity: false)
                resyncBufferBytes = 0
            }
        }

        guard
            let (attempt, wasQuiet) = await captureFencedSeed(
                expectedGeneration: expectedGeneration)
        else {
            return
        }

        guard expectedGeneration == socketGeneration, case .live = phase else {
            return
        }

        let classification = SeedComposer.classify(for: attempt.modes, wasQuiet: wasQuiet)

        // Never overwrite a live terminal with a non-quiet seed (H2).
        guard classification.wasQuiet else {
            let retained: TerminalFidelity =
                attempt.modes.isAlternateScreen ? .approximate(.altScreen) : .approximate(.busy)
            if lastSteadyFidelity != retained {
                lastSteadyFidelity = retained
                emit(.fidelity(retained))
            }
            scheduleBusyAutoResync(expectedGeneration: expectedGeneration)
            return
        }

        let items = resyncBuffer
        lastSteadyFidelity = classification.fidelity
        autoResyncAttemptsInEpoch = 0

        commitSeed(
            attempt: attempt,
            baseGrid: attempt.size.grid.cols > 0 ? attempt.size.grid : currentGrid,
            items: items,
            fidelity: classification.fidelity
        )
    }

    private func captureFencedSeed(
        expectedGeneration: UInt64
    ) async -> (attempt: SpliceAttempt, wasQuiet: Bool)? {
        var lastAttempt: SpliceAttempt?

        for index in 0..<Self.maxSpliceAttempts {
            guard !Task.isCancelled, expectedGeneration == socketGeneration,
                let activeFramer = framer
            else {
                return nil
            }

            let preInboundBytes = currentPendingInboundBytes()
            let rpcStartedAt = clockNow()
            let lastDataBeforeRPC = lastDataByteReceivedAt
            let c0 = activeFramer.bytesConsumed

            do {
                let format = try await control.terminalFormatWithRetry(
                    sessionId: sessionId,
                    blockId: blockId,
                    initialMaxBytes: RexWireModule.defaultFormatMaxBytes
                )
                let modes = try await control.terminalModes(
                    sessionId: sessionId,
                    blockId: blockId
                )
                // Control-plane fence verifying all prior writes flushed through the server lane.
                let size = try await control.terminalSize(
                    sessionId: sessionId,
                    blockId: blockId
                )

                guard expectedGeneration == socketGeneration else {
                    return nil
                }

                let attempt = SpliceAttempt(c0: c0, format: format, modes: modes, size: size)
                lastAttempt = attempt
                if case .holdingForSplice = phase {
                    lastCapturedSpliceAttempt = attempt
                }

                try await Task.sleep(for: spliceQuietWindow)

                guard expectedGeneration == socketGeneration, let postFramer = framer else {
                    return nil
                }

                let postInboundBytes = currentPendingInboundBytes()
                let dataPrecededRPC = lastDataByteReceivedAt.map { $0 < rpcStartedAt } ?? true
                let socketPrecededRPC =
                    socket?.lastInboundBinaryAt.map { $0 < rpcStartedAt } ?? true

                if preInboundBytes == 0,
                    postInboundBytes == 0,
                    postFramer.bytesConsumed == c0,
                    lastDataByteReceivedAt == lastDataBeforeRPC,
                    dataPrecededRPC,
                    socketPrecededRPC
                {
                    return (attempt, true)
                }

                // Wait up to `spliceRetryQuietBudget` for data quiet before the next attempt.
                if index + 1 < Self.maxSpliceAttempts {
                    await waitForQuiet(
                        quietDuration: spliceQuietWindow,
                        maxWait: spliceRetryQuietBudget,
                        expectedGeneration: expectedGeneration
                    )
                }
            } catch {
                if Task.isCancelled { return nil }
                Self.logger.warning(
                    "Splice attempt \(index + 1) failed for \(self.blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                if let fallback = lastAttempt {
                    return (fallback, false)
                }
                return nil
            }
        }

        if let lastAttempt {
            return (lastAttempt, false)
        }
        return nil
    }

    private func commitSeed(
        attempt: SpliceAttempt,
        baseGrid: TerminalGrid,
        items: [HeldItem],
        fidelity: TerminalFidelity,
        maxTailOutputBytes: Int? = nil
    ) {
        var committedGrid = baseGrid
        var committedTheme: TerminalTheme?
        var foldedExitCode: Int??
        var tailItems: [HeldItem] = []

        for item in items {
            if item.endOffset <= attempt.c0 {
                switch item.payload {
                case .output:
                    // Drop output already captured in `attempt.format`.
                    break
                case .resize(let resize):
                    committedGrid = resize.grid
                case .theme(let themeAPC):
                    if let theme = themeAPC.makeTerminalTheme() {
                        committedTheme = theme
                    }
                case .childExited(let code):
                    foldedExitCode = .some(code)
                }
            } else {
                tailItems.append(item)
            }
        }

        let seedBytes = SeedComposer.compose(
            vtContent: attempt.format.content, modes: attempt.modes)

        if let maxTail = maxTailOutputBytes {
            let outputLimit = max(0, maxTail - seedBytes.count)
            var keptReversed: [HeldItem] = []
            var keptBytes = 0
            for item in tailItems.reversed() {
                switch item.payload {
                case .output(let data):
                    if keptBytes + data.count <= outputLimit {
                        keptBytes += data.count
                        keptReversed.append(item)
                    } else if keptBytes < outputLimit {
                        let remaining = outputLimit - keptBytes
                        let suffix = Data(data.suffix(remaining))
                        keptBytes += suffix.count
                        keptReversed.append(
                            HeldItem(
                                startOffset: item.startOffset,
                                endOffset: item.endOffset,
                                payload: .output(suffix)
                            )
                        )
                    }
                case .resize, .theme, .childExited:
                    keptReversed.append(item)
                }
            }
            tailItems = keptReversed.reversed()
        }

        currentGrid = committedGrid

        emit(.epochBegan(committedGrid))
        if let committedTheme {
            emit(.theme(committedTheme))
        }
        emit(.seed(.vt(seedBytes)))
        emit(.fidelity(fidelity))

        var emittedExitInTail = false
        for item in tailItems {
            switch item.payload {
            case .output(let data):
                emit(.output(data))
            case .resize(let resize):
                currentGrid = resize.grid
                emit(.grid(resize.grid))
            case .theme(let themeAPC):
                if let theme = themeAPC.makeTerminalTheme() {
                    emit(.theme(theme))
                }
            case .childExited(let code):
                emittedExitInTail = true
                emit(.ended(exitCode: code))
            }
        }

        if let exitCode = foldedExitCode, !emittedExitInTail {
            emit(.ended(exitCode: exitCode))
        }
    }

    private func scheduleBusyAutoResync(expectedGeneration: UInt64) {
        guard expectedGeneration == socketGeneration, case .live = phase else { return }
        guard autoResyncAttemptsInEpoch < busyAutoResyncDelays.count else {
            Self.logger.debug(
                "Busy auto-resync cap (\(self.busyAutoResyncDelays.count, privacy: .public)) reached for \(self.blockId, privacy: .public)"
            )
            return
        }

        let backoffDelay = busyAutoResyncDelays[autoResyncAttemptsInEpoch]
        autoResyncAttemptsInEpoch += 1
        autoResyncScheduledCount += 1

        autoResyncTask?.cancel()
        autoResyncTask = Task { [weak self] in
            guard let self else { return }
            if backoffDelay > .zero {
                do {
                    try await Task.sleep(for: backoffDelay)
                } catch {
                    return
                }
            }
            while !Task.isCancelled {
                let ready = await self.waitStepForBusyAutoResync(
                    expectedGeneration: expectedGeneration
                )
                if ready {
                    await self.startLiveResyncIfLive(expectedGeneration: expectedGeneration)
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(15))
                } catch {
                    return
                }
            }
        }
    }

    private func waitStepForBusyAutoResync(expectedGeneration: UInt64) -> Bool {
        guard expectedGeneration == socketGeneration, case .live = phase else {
            autoResyncTask?.cancel()
            return false
        }
        return lastByteReceivedAt.duration(to: clockNow()) >= busyAutoResyncQuietWindow
    }

    private func waitForQuiet(
        quietDuration: Duration,
        maxWait: Duration,
        expectedGeneration: UInt64
    ) async {
        let deadline = clockNow().advanced(by: maxWait)
        while !Task.isCancelled && expectedGeneration == socketGeneration {
            let now = clockNow()
            if now >= deadline {
                return
            }
            if lastByteReceivedAt.duration(to: now) >= quietDuration {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForControlConnected() async {
        guard !controlConnected && !isClosed else { return }
        await withCheckedContinuation { continuation in
            controlWaiters.append(continuation)
        }
    }

    private func resumeAllControlWaiters() {
        let waiters = controlWaiters
        controlWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func clearHoldBuffers() {
        heldItems.removeAll(keepingCapacity: false)
        heldOutputBytes = 0
        lastCapturedSpliceAttempt = nil
        isLiveResyncing = false
        resyncBuffer.removeAll(keepingCapacity: false)
        resyncBufferBytes = 0
    }

    private func cancelSubtasks() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        readerTask?.cancel()
        readerTask = nil
        spliceTask?.cancel()
        spliceTask = nil
        autoResyncTask?.cancel()
        autoResyncTask = nil
    }

    private func currentPendingInboundBytes() -> Int {
        if let pendingInboundBytesOverride {
            return pendingInboundBytesOverride()
        }
        return socket?.pendingInboundBytes ?? 0
    }

    private func isGenerationActive(_ expectedGeneration: UInt64) -> Bool {
        !Task.isCancelled && !isClosed && socketGeneration == expectedGeneration
    }

    private var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }
}
