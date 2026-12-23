import Foundation
import RexCore
import RexTerminalKit
import RexWire
import os

/// Splits raw terminal input chunks into valid UTF-8 strings and base64-encoded invalid byte runs,
/// carrying at most 3 trailing bytes of an incomplete multi-byte UTF-8 sequence across calls (M5).
enum UTF8InputSplitter {
    enum Segment: Equatable, Sendable {
        case utf8(String)
        case bytesB64(String)
    }

    static func split(incoming: Data, carry: inout Data) -> [Segment] {
        guard !incoming.isEmpty else {
            return []
        }

        var buffer = Data()
        buffer.reserveCapacity(carry.count + incoming.count)
        buffer.append(carry)
        buffer.append(incoming)
        carry.removeAll(keepingCapacity: true)

        let bytes = [UInt8](buffer)
        let count = bytes.count
        var segments: [Segment] = []
        var validChunk: [UInt8] = []
        var invalidChunk: [UInt8] = []
        var i = 0

        func flushValid() {
            guard !validChunk.isEmpty else {
                return
            }
            segments.append(.utf8(String(decoding: validChunk, as: UTF8.self)))
            validChunk.removeAll(keepingCapacity: true)
        }

        func flushInvalid() {
            guard !invalidChunk.isEmpty else {
                return
            }
            segments.append(.bytesB64(Data(invalidChunk).base64EncodedString()))
            invalidChunk.removeAll(keepingCapacity: true)
        }

        while i < count {
            let b0 = bytes[i]
            if b0 < 0x80 {
                flushInvalid()
                validChunk.append(b0)
                i += 1
                continue
            }

            let expectedLen: Int
            let firstContRange: ClosedRange<UInt8>
            switch b0 {
            case 0xC2...0xDF:
                expectedLen = 2
                firstContRange = 0x80...0xBF
            case 0xE0:
                expectedLen = 3
                firstContRange = 0xA0...0xBF
            case 0xE1...0xEC, 0xEE...0xEF:
                expectedLen = 3
                firstContRange = 0x80...0xBF
            case 0xED:
                expectedLen = 3
                firstContRange = 0x80...0x9F
            case 0xF0:
                expectedLen = 4
                firstContRange = 0x90...0xBF
            case 0xF1...0xF3:
                expectedLen = 4
                firstContRange = 0x80...0xBF
            case 0xF4:
                expectedLen = 4
                firstContRange = 0x80...0x8F
            default:
                flushValid()
                invalidChunk.append(b0)
                i += 1
                continue
            }

            let remaining = count - i
            var validPrefix = 1
            while validPrefix < min(expectedLen, remaining) {
                let nextByte = bytes[i + validPrefix]
                let allowed: ClosedRange<UInt8> =
                    validPrefix == 1 ? firstContRange : 0x80...0xBF
                if !allowed.contains(nextByte) {
                    break
                }
                validPrefix += 1
            }

            if validPrefix == expectedLen {
                flushInvalid()
                validChunk.append(contentsOf: bytes[i..<(i + expectedLen)])
                i += expectedLen
            } else if i + validPrefix == count && validPrefix < expectedLen {
                // Truncated multi-byte sequence at chunk end: hold (1...3 bytes) for next write.
                flushValid()
                flushInvalid()
                carry.append(contentsOf: bytes[i..<count])
                break
            } else {
                flushValid()
                invalidChunk.append(contentsOf: bytes[i..<(i + validPrefix)])
                i += validPrefix
            }
        }

        flushValid()
        flushInvalid()
        return segments
    }
}

/// Live WebSocket terminal backend over `rex-bridge.v1` implementing Mythos §4 invariants M1–M5:
/// - M1: Never calls `fetchScreen`. Drops bytes until `terminal_ready` matches `streamId`.
/// - M2: Allocates `streamId` in `1...255` keyed to `sessionToken`; quarantines closed IDs until
///       `unsubscribe_terminal` completes or the WebSocket reconnects.
/// - M3: `herdr:*` sessions always observe under `.watch` and `.request`, emitting
///       `.role(.guest(ownerClientId: "herdr"))`. Only explicit `.take` posts `/own {take}`.
/// - M4: Receives raw `[0x01][streamId][VT]` directly from `BridgeTransport`'s per-stream handler,
///       coalescing chunks to one output yield per main-queue turn without touching `CockpitStore`.
/// - M5: Keeps a `<= 3`-byte UTF-8 carry per stream, sends invalid runs as `bytesB64`, supports
///       tiered history resubscription (`200 -> 800 -> 2000`), and returns `"Herdr"` display names.
public actor BridgeTerminalBackend: TerminalBackend {
    public static let historyTiers: [Int] = [200, 800, 2000]
    public static let defaultHistoryTier = 200

    public typealias HistoryStateHandler = @Sendable (String, Bool, Int) -> Void

    private final class StreamRecord: @unchecked Sendable {
        let blockId: String
        let sessionToken: UUID
        let isHerdr: Bool
        var streamId: UInt8
        let continuation: AsyncStream<TerminalSessionEvent>.Continuation
        var isReady = false
        var hasOpenedEpoch = false
        var isTaking = false
        var intent: TerminalOwnershipIntent
        var lastCapacity: TerminalGrid?
        var ownerClientId: String?
        var historyTier: Int
        var hasMoreHistory = false
        var pendingBytes = Data()
        var flushScheduled = false
        var hasFlushedFirstPaint = false
        var utf8Carry = Data()
        var isClosed = false

        init(
            blockId: String,
            sessionToken: UUID,
            isHerdr: Bool,
            streamId: UInt8,
            intent: TerminalOwnershipIntent,
            initialCapacity: TerminalGrid?,
            historyTier: Int,
            continuation: AsyncStream<TerminalSessionEvent>.Continuation
        ) {
            self.blockId = blockId
            self.sessionToken = sessionToken
            self.isHerdr = isHerdr
            self.streamId = streamId
            self.intent = intent
            self.lastCapacity = initialCapacity
            self.historyTier = historyTier
            self.continuation = continuation
        }
    }

    private final class HubState: @unchecked Sendable {
        var nextStreamId: UInt8 = 1
        var recordsByToken: [UUID: StreamRecord] = [:]
        var tokenByStreamId: [UInt8: UUID] = [:]
        var tokenByBlockId: [String: UUID] = [:]
        var quarantinedStreamIds: Set<UInt8> = []
        var onHistoryStateChanged: HistoryStateHandler?
        var onStreamError: (@Sendable (String, String) -> Void)?

        func allocateStreamId() -> UInt8? {
            for _ in 0..<255 {
                let candidate = nextStreamId
                nextStreamId = candidate == 255 ? 1 : candidate + 1
                if tokenByStreamId[candidate] == nil && !quarantinedStreamIds.contains(candidate) {
                    return candidate
                }
            }
            return nil
        }
    }

    private let transport: any RexTransport
    private let defaultHistoryTier: Int
    private let installControlHandler: Bool
    private let hub: OSAllocatedUnfairLock<HubState>
    private var controlHandlerInstalled = false

    public init(
        transport: any RexTransport,
        defaultHistoryTier: Int = BridgeTerminalBackend.defaultHistoryTier,
        installControlHandler: Bool = true
    ) {
        self.transport = transport
        self.defaultHistoryTier = defaultHistoryTier
        self.installControlHandler = installControlHandler
        self.hub = OSAllocatedUnfairLock(initialState: HubState())
    }

    public func setCallbacks(
        onHistoryStateChanged: HistoryStateHandler? = nil,
        onStreamError: (@Sendable (String, String) -> Void)? = nil
    ) {
        hub.withLock { state in
            state.onHistoryStateChanged = onHistoryStateChanged
            state.onStreamError = onStreamError
        }
    }

    public func openSession(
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

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        await installControlHandlerIfNeeded()

        let (stream, captured) = AsyncStream.makeStream(of: TerminalSessionEvent.self)

        let isHerdr = Self.isHerdrBlock(blockId)
        let shouldFitOnOpen = !isHerdr && intent != .watch
        let tier = defaultHistoryTier

        let setup: (sid: UInt8?, replaced: (streamId: UInt8, wasTaking: Bool)?) = hub.withLock {
            state in
            var replaced: (UInt8, Bool)?
            if let prevToken = state.tokenByBlockId.removeValue(forKey: blockId),
                let prev = state.recordsByToken.removeValue(forKey: prevToken)
            {
                prev.isClosed = true
                prev.pendingBytes.removeAll(keepingCapacity: false)
                prev.utf8Carry.removeAll(keepingCapacity: false)
                state.tokenByStreamId.removeValue(forKey: prev.streamId)
                state.quarantinedStreamIds.insert(prev.streamId)
                prev.continuation.finish()
                replaced = (prev.streamId, prev.isTaking)
            }

            guard let sid = state.allocateStreamId() else {
                captured.yield(.fidelity(.approximate(.disconnected)))
                captured.finish()
                return (nil, replaced)
            }

            let record = StreamRecord(
                blockId: blockId,
                sessionToken: sessionToken,
                isHerdr: isHerdr,
                streamId: sid,
                intent: intent,
                initialCapacity: initialCapacity,
                historyTier: tier,
                continuation: captured
            )
            record.isTaking = shouldFitOnOpen
            if isHerdr {
                record.ownerClientId = "herdr"
            }
            state.recordsByToken[sessionToken] = record
            state.tokenByStreamId[sid] = sessionToken
            state.tokenByBlockId[blockId] = sessionToken
            return (sid, replaced)
        }

        if let replaced = setup.replaced {
            await teardownTransportStream(
                blockId: blockId,
                streamId: replaced.streamId,
                releaseOwnership: replaced.wasTaking
            )
        }

        guard let sid = setup.sid else {
            return stream
        }

        guard isSessionActive(token: sessionToken, streamId: sid) else {
            return stream
        }

        let hubRef = hub
        await transport.registerBinaryStreamHandler(
            { payload in
                Self.enqueueBinaryPayload(payload, streamId: sid, hub: hubRef)
            },
            for: sid
        )

        guard isSessionActive(token: sessionToken, streamId: sid) else {
            await teardownTransportStream(
                blockId: blockId,
                streamId: sid,
                releaseOwnership: false
            )
            return stream
        }

        // M1/M3: Subscribe directly without ever calling `fetchScreen`. Herdr attaches observe-only.
        await transport.subscribeTerminal(
            blockId: blockId,
            streamId: sid,
            fitMode: shouldFitOnOpen,
            cols: shouldFitOnOpen ? initialCapacity?.cols : nil,
            rows: shouldFitOnOpen ? initialCapacity?.rows : nil,
            history: tier
        )

        guard isSessionActive(token: sessionToken, streamId: sid) else {
            await teardownTransportStream(
                blockId: blockId,
                streamId: sid,
                releaseOwnership: shouldFitOnOpen
            )
            return stream
        }

        if isHerdr {
            captured.yield(.role(.guest(ownerClientId: "herdr")))
            if intent == .take {
                await applyTake(
                    blockId: blockId,
                    token: sessionToken,
                    capacity: initialCapacity
                )
            }
        } else {
            captured.yield(.role(shouldFitOnOpen ? .driver : .watching))
        }

        return stream
    }

    public func closeSession(blockId: String) async {
        let token = hub.withLock { $0.tokenByBlockId[blockId] }
        guard let token else {
            return
        }
        await closeSession(blockId: blockId, sessionToken: token)
    }

    public func closeSession(blockId: String, sessionToken: UUID) async {
        let removed: (blockId: String, streamId: UInt8, wasTaking: Bool)? = hub.withLock { state in
            guard let record = state.recordsByToken.removeValue(forKey: sessionToken) else {
                return nil
            }
            record.isClosed = true
            record.pendingBytes.removeAll(keepingCapacity: false)
            record.utf8Carry.removeAll(keepingCapacity: false)
            if state.tokenByStreamId[record.streamId] == sessionToken {
                state.tokenByStreamId.removeValue(forKey: record.streamId)
            }
            if state.tokenByBlockId[record.blockId] == sessionToken {
                state.tokenByBlockId.removeValue(forKey: record.blockId)
            }
            state.quarantinedStreamIds.insert(record.streamId)
            let wasTaking = record.isTaking
            record.isTaking = false
            record.continuation.finish()
            return (record.blockId, record.streamId, wasTaking)
        }

        guard let removed else {
            return
        }

        await teardownTransportStream(
            blockId: removed.blockId,
            streamId: removed.streamId,
            releaseOwnership: removed.wasTaking
        )
    }

    public func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        enum Transition {
            case none
            case take(token: UUID, capacity: TerminalGrid?)
            case release(
                token: UUID,
                wasTaking: Bool,
                isHerdr: Bool,
                ownerClientId: String?,
                continuation: AsyncStream<TerminalSessionEvent>.Continuation
            )
        }

        let transition: Transition = hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId],
                let record = state.recordsByToken[token],
                !record.isClosed
            else {
                return .none
            }
            record.intent = intent
            // M3: For `herdr:*`, only explicit `.take` leaves observe mode.
            let wantsTake = record.isHerdr ? (intent == .take) : (intent != .watch)
            if wantsTake {
                return .take(
                    token: token,
                    capacity: record.lastCapacity
                )
            }
            let wasTaking = record.isTaking
            record.isTaking = false
            return .release(
                token: token,
                wasTaking: wasTaking,
                isHerdr: record.isHerdr,
                ownerClientId: record.ownerClientId,
                continuation: record.continuation
            )
        }

        switch transition {
        case .none:
            return
        case .take(let token, let capacity):
            await applyTake(
                blockId: blockId,
                token: token,
                capacity: capacity
            )
        case .release(_, let wasTaking, let isHerdr, let ownerClientId, let continuation):
            if wasTaking {
                _ = try? await transport.ownBlock(
                    blockId: blockId,
                    take: false,
                    cols: nil,
                    rows: nil
                )
            }
            if isHerdr {
                continuation.yield(.role(.guest(ownerClientId: ownerClientId ?? "herdr")))
            } else {
                continuation.yield(.role(.watching))
            }
        }
    }

    public func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        let shouldResize: Bool = hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId],
                let record = state.recordsByToken[token],
                !record.isClosed
            else {
                return false
            }
            record.lastCapacity = grid
            return record.isTaking
        }
        guard shouldResize else {
            return
        }
        _ = try? await transport.resizeBlock(blockId: blockId, cols: grid.cols, rows: grid.rows)
    }

    public func sendInput(_ data: Data, to blockId: String) async {
        guard !data.isEmpty else {
            return
        }
        let segments: [UTF8InputSplitter.Segment] = hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId],
                let record = state.recordsByToken[token],
                !record.isClosed
            else {
                return []
            }
            return UTF8InputSplitter.split(incoming: data, carry: &record.utf8Carry)
        }

        for segment in segments {
            switch segment {
            case .utf8(let text):
                await transport.sendTerminalRawInput(blockId: blockId, data: text, bytesB64: nil)
            case .bytesB64(let encoded):
                await transport.sendTerminalRawInput(
                    blockId: blockId,
                    data: nil,
                    bytesB64: encoded
                )
            }
        }
    }

    public func requestResync(for blockId: String) async {
        await resubscribe(blockId: blockId, nextHistoryTier: nil)
    }

    /// Re-subscribes at the next history tier (`200 -> 800 -> 2000`) when earlier scrollback exists.
    public func loadEarlierHistory(for blockId: String) async {
        let targetTier: Int? = hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId],
                let record = state.recordsByToken[token],
                !record.isClosed,
                record.hasMoreHistory
            else {
                return nil
            }
            return Self.historyTiers.first { $0 > record.historyTier }
        }
        guard let targetTier else {
            return
        }
        await resubscribe(blockId: blockId, nextHistoryTier: targetTier)
    }

    public func historyState(for blockId: String) -> (hasMore: Bool, tier: Int) {
        hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId],
                let record = state.recordsByToken[token],
                !record.isClosed
            else {
                return (false, defaultHistoryTier)
            }
            return (record.hasMoreHistory, record.historyTier)
        }
    }

    public func clientDisplayName(for clientId: String) async -> String? {
        if clientId == "herdr" || clientId.hasPrefix("herdr:") {
            return "Herdr"
        }
        return nil
    }

    public nonisolated func handleConnectionChanged(_ health: ConnectionHealth) {
        hub.withLock { state in
            switch health {
            case .connected:
                state.quarantinedStreamIds.removeAll()
            case .disconnected, .reconnecting, .unreachable, .authDenied:
                state.quarantinedStreamIds.removeAll()
                for record in state.recordsByToken.values {
                    record.isReady = false
                    record.hasFlushedFirstPaint = false
                    record.pendingBytes.removeAll(keepingCapacity: false)
                }
            case .connecting:
                break
            }
        }
    }

    /// Releases every active take, unsubscribes all open streams, and clears the control handler.
    public func shutdown() async {
        let entries: [(blockId: String, token: UUID)] = hub.withLock { state in
            state.recordsByToken.values.map { ($0.blockId, $0.sessionToken) }
        }
        for entry in entries {
            await closeSession(blockId: entry.blockId, sessionToken: entry.token)
        }
        if controlHandlerInstalled {
            controlHandlerInstalled = false
            await transport.setTerminalControlHandler(nil)
        }
    }

    /// Fallback entry point for transports that emit terminal lifecycle events on `events`.
    public nonisolated func forwardBridgeEvent(_ event: RexTransportEvent) {
        Self.handleControlOrDataEvent(event, hub: hub)
    }

    // MARK: - Test Inspection Seams

    func activeStreamId(for blockId: String) -> UInt8? {
        hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId] else {
                return nil
            }
            return state.recordsByToken[token]?.streamId
        }
    }

    func isStreamQuarantined(_ streamId: UInt8) -> Bool {
        hub.withLock { $0.quarantinedStreamIds.contains(streamId) }
    }

    func utf8CarryCount(for blockId: String) -> Int {
        hub.withLock { state in
            guard let token = state.tokenByBlockId[blockId] else {
                return 0
            }
            return state.recordsByToken[token]?.utf8Carry.count ?? 0
        }
    }

    // MARK: - Private

    private static func isHerdrBlock(_ blockId: String) -> Bool {
        blockId.hasPrefix("herdr:")
    }

    private func installControlHandlerIfNeeded() async {
        guard installControlHandler, !controlHandlerInstalled else {
            return
        }
        controlHandlerInstalled = true
        let hubRef = hub
        await transport.setTerminalControlHandler { event in
            Self.handleControlOrDataEvent(event, hub: hubRef)
        }
    }

    private func isSessionActive(token: UUID, streamId: UInt8) -> Bool {
        hub.withLock { state in
            guard let record = state.recordsByToken[token], !record.isClosed else {
                return false
            }
            return record.streamId == streamId && state.tokenByStreamId[streamId] == token
        }
    }

    private func teardownTransportStream(
        blockId: String,
        streamId: UInt8,
        releaseOwnership: Bool
    ) async {
        if releaseOwnership {
            _ = try? await transport.ownBlock(
                blockId: blockId,
                take: false,
                cols: nil,
                rows: nil
            )
        }
        await transport.unregisterBinaryStreamHandler(for: streamId)
        await transport.unsubscribeTerminal(blockId: blockId, streamId: streamId)
        hub.withLock { state in
            _ = state.quarantinedStreamIds.remove(streamId)
        }
    }

    private func applyTake(
        blockId: String,
        token: UUID,
        capacity: TerminalGrid?
    ) async {
        do {
            _ = try await transport.ownBlock(
                blockId: blockId,
                take: true,
                cols: capacity?.cols,
                rows: capacity?.rows
            )
            let shouldRollbackRelease: Bool = hub.withLock { state in
                guard let record = state.recordsByToken[token], !record.isClosed else {
                    return true
                }
                let stillWantsTake =
                    record.isHerdr ? (record.intent == .take) : (record.intent != .watch)
                guard stillWantsTake else {
                    record.isTaking = false
                    return true
                }
                record.isTaking = true
                record.continuation.yield(.role(.driver))
                return false
            }
            if shouldRollbackRelease {
                _ = try? await transport.ownBlock(
                    blockId: blockId,
                    take: false,
                    cols: nil,
                    rows: nil
                )
            }
        } catch {
            hub.withLock { state in
                guard let record = state.recordsByToken[token], !record.isClosed else {
                    return
                }
                record.isTaking = false
                if record.isHerdr {
                    record.continuation.yield(
                        .role(.guest(ownerClientId: record.ownerClientId ?? "herdr"))
                    )
                } else {
                    record.continuation.yield(.role(.watching))
                }
            }
        }
    }

    private func resubscribe(blockId: String, nextHistoryTier: Int?) async {
        let swap:
            (
                token: UUID,
                oldSid: UInt8,
                newSid: UInt8,
                fitMode: Bool,
                capacity: TerminalGrid?,
                tier: Int
            )? = hub.withLock { state in
                guard let token = state.tokenByBlockId[blockId],
                    let record = state.recordsByToken[token],
                    !record.isClosed,
                    let newSid = state.allocateStreamId()
                else {
                    return nil
                }
                let oldSid = record.streamId
                state.tokenByStreamId.removeValue(forKey: oldSid)
                state.quarantinedStreamIds.insert(oldSid)
                record.streamId = newSid
                record.isReady = false
                record.pendingBytes.removeAll(keepingCapacity: false)
                if let nextHistoryTier {
                    record.historyTier = nextHistoryTier
                }
                state.tokenByStreamId[newSid] = token
                let fitMode = !record.isHerdr && record.isTaking
                return (token, oldSid, newSid, fitMode, record.lastCapacity, record.historyTier)
            }

        guard let swap else {
            return
        }

        let hubRef = hub
        await transport.registerBinaryStreamHandler(
            { payload in
                Self.enqueueBinaryPayload(payload, streamId: swap.newSid, hub: hubRef)
            },
            for: swap.newSid
        )

        guard isSessionActive(token: swap.token, streamId: swap.newSid) else {
            await teardownTransportStream(
                blockId: blockId,
                streamId: swap.newSid,
                releaseOwnership: false
            )
            await teardownTransportStream(
                blockId: blockId,
                streamId: swap.oldSid,
                releaseOwnership: false
            )
            return
        }

        await transport.subscribeTerminal(
            blockId: blockId,
            streamId: swap.newSid,
            fitMode: swap.fitMode,
            cols: swap.fitMode ? swap.capacity?.cols : nil,
            rows: swap.fitMode ? swap.capacity?.rows : nil,
            history: swap.tier
        )
        await teardownTransportStream(
            blockId: blockId,
            streamId: swap.oldSid,
            releaseOwnership: false
        )
    }

    private static func enqueueBinaryPayload(
        _ payload: Data,
        streamId: UInt8,
        hub: OSAllocatedUnfairLock<HubState>
    ) {
        guard !payload.isEmpty else {
            return
        }
        let schedule: (token: UUID, delayMs: Int)? = hub.withLock { state in
            // M2: Drop frames targeting unmapped or quarantined stream IDs.
            guard !state.quarantinedStreamIds.contains(streamId),
                let token = state.tokenByStreamId[streamId],
                let record = state.recordsByToken[token],
                !record.isClosed,
                record.streamId == streamId,
                // M1: Drop any byte received before `terminal_ready` matching this `streamId`.
                record.isReady
            else {
                return nil
            }
            record.pendingBytes.append(payload)
            guard !record.flushScheduled else {
                return nil
            }
            record.flushScheduled = true
            let delayMs = !record.hasFlushedFirstPaint ? 0 : (record.isTaking ? 16 : 33)
            return (token, delayMs)
        }

        guard let schedule else {
            return
        }
        // M4: Deliver first paint on the next main-queue turn, then pace to 60 Hz while driving
        // (16 ms) or 30 Hz while passively observing (33 ms) so 40 Hz TUI tickers coalesce cleanly.
        if schedule.delayMs == 0 {
            DispatchQueue.main.async {
                flushPendingBytes(for: schedule.token, hub: hub)
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(schedule.delayMs)) {
                flushPendingBytes(for: schedule.token, hub: hub)
            }
        }
    }

    private static func flushPendingBytes(
        for token: UUID,
        hub: OSAllocatedUnfairLock<HubState>
    ) {
        hub.withLock { state in
            guard let record = state.recordsByToken[token] else {
                return
            }
            record.flushScheduled = false
            guard !record.isClosed, record.isReady, !record.pendingBytes.isEmpty else {
                record.pendingBytes.removeAll(keepingCapacity: false)
                return
            }
            record.hasFlushedFirstPaint = true
            let coalesced = record.pendingBytes
            record.pendingBytes = Data()
            record.continuation.yield(.output(coalesced))
        }
    }

    private static func flushInlineLocked(_ record: StreamRecord) {
        guard !record.pendingBytes.isEmpty else {
            return
        }
        record.hasFlushedFirstPaint = true
        let coalesced = record.pendingBytes
        record.pendingBytes = Data()
        record.continuation.yield(.output(coalesced))
    }

    private static func handleControlOrDataEvent(
        _ event: RexTransportEvent,
        hub: OSAllocatedUnfairLock<HubState>
    ) {
        switch event {
        case .terminalReady(
            let blockId,
            let streamId,
            let cols,
            let rows,
            _,
            let altScreen,
            let ownerClientId,
            let reset,
            let historyLines,
            let hasMoreHistory
        ):
            let historyNotice: (HistoryStateHandler, String, Bool, Int)? = hub.withLock { state in
                guard !state.quarantinedStreamIds.contains(streamId),
                    let token = state.tokenByStreamId[streamId],
                    let record = state.recordsByToken[token],
                    !record.isClosed,
                    record.streamId == streamId,
                    record.blockId == blockId
                else {
                    return nil
                }

                let grid = TerminalGrid(cols: cols, rows: rows)
                if reset || !record.hasOpenedEpoch {
                    record.pendingBytes.removeAll(keepingCapacity: false)
                    record.hasOpenedEpoch = true
                    record.hasFlushedFirstPaint = false
                    record.isReady = true
                    record.continuation.yield(.epochBegan(grid))
                } else {
                    flushInlineLocked(record)
                    record.isReady = true
                    record.continuation.yield(.grid(grid))
                }

                record.ownerClientId = ownerClientId ?? (record.isHerdr ? "herdr" : nil)
                if record.isHerdr {
                    if record.isTaking && ownerClientId != "herdr" {
                        record.continuation.yield(.role(.driver))
                    } else {
                        if ownerClientId == "herdr" {
                            record.isTaking = false
                        }
                        record.continuation.yield(
                            .role(.guest(ownerClientId: record.ownerClientId ?? "herdr"))
                        )
                    }
                } else if record.isTaking {
                    record.continuation.yield(.role(.driver))
                } else if let ownerClientId, !ownerClientId.isEmpty {
                    record.continuation.yield(.role(.guest(ownerClientId: ownerClientId)))
                } else {
                    record.continuation.yield(.role(.watching))
                }

                record.continuation.yield(
                    .fidelity(altScreen ? .approximate(.altScreen) : .exact)
                )

                if let historyLines, historyLines > record.historyTier {
                    record.historyTier = historyLines
                }
                let nextHasMore = hasMoreHistory ?? false
                record.hasMoreHistory = nextHasMore
                if let handler = state.onHistoryStateChanged {
                    return (handler, blockId, nextHasMore, record.historyTier)
                }
                return nil
            }
            if let (handler, id, hasMore, tier) = historyNotice {
                handler(id, hasMore, tier)
            }

        case .terminalData(_, let streamId, let payload):
            enqueueBinaryPayload(payload, streamId: streamId, hub: hub)

        case .terminalMeta(
            let blockId,
            let streamId,
            let cols,
            let rows,
            _,
            let altScreen,
            let ownerClientId,
            let exitCode
        ):
            hub.withLock { state in
                guard !state.quarantinedStreamIds.contains(streamId),
                    let token = state.tokenByStreamId[streamId],
                    let record = state.recordsByToken[token],
                    !record.isClosed,
                    record.streamId == streamId,
                    record.blockId == blockId
                else {
                    return
                }
                flushInlineLocked(record)
                if let cols, let rows {
                    record.continuation.yield(.grid(TerminalGrid(cols: cols, rows: rows)))
                }
                if let altScreen {
                    record.continuation.yield(
                        .fidelity(altScreen ? .approximate(.altScreen) : .exact)
                    )
                }
                if let ownerClientId {
                    record.ownerClientId = ownerClientId
                    if record.isHerdr && ownerClientId == "herdr" {
                        record.isTaking = false
                        record.continuation.yield(.role(.guest(ownerClientId: "herdr")))
                    } else if !record.isTaking {
                        record.continuation.yield(.role(.guest(ownerClientId: ownerClientId)))
                    }
                }
                if let exitCode {
                    record.continuation.yield(.ended(exitCode: exitCode))
                }
            }

        case .terminalClosed(let blockId, let streamId, let reason):
            hub.withLock { state in
                guard let token = state.tokenByStreamId[streamId],
                    let record = state.recordsByToken[token],
                    !record.isClosed,
                    record.streamId == streamId,
                    record.blockId == blockId
                else {
                    return
                }
                flushInlineLocked(record)
                record.isTaking = false
                record.continuation.yield(.closed(reason: reason ?? "closed"))
            }

        case .terminalError(let blockId, let streamId, let message):
            let errorHandler: ((@Sendable (String, String) -> Void))? = hub.withLock { state in
                guard let token = state.tokenByStreamId[streamId],
                    let record = state.recordsByToken[token],
                    !record.isClosed,
                    record.blockId == blockId
                else {
                    return nil
                }
                record.continuation.yield(.fidelity(.approximate(.disconnected)))
                return state.onStreamError
            }
            errorHandler?(blockId, message)

        default:
            break
        }
    }
}

/// Routes `herdr:*` blocks (and Rex blocks when `server.sock` is unavailable) to
/// `BridgeTerminalBackend`, while leaving local Rex blocks on `LiveRexTerminalBackend`.
public actor CompositeTerminalBackend: TerminalBackend {
    private enum Route {
        case primary
        case bridge
    }

    private let primaryBackend: (any TerminalBackend)?
    private let bridgeBackend: any TerminalBackend
    private let shutdownPrimary: (@Sendable () async -> Void)?
    private let shutdownBridge: @Sendable () async -> Void

    private var routeByToken: [UUID: Route] = [:]
    private var activeTokenByBlock: [String: UUID] = [:]

    public init(
        liveRexBackend: LiveRexTerminalBackend?,
        bridgeBackend: BridgeTerminalBackend
    ) {
        self.primaryBackend = liveRexBackend
        self.bridgeBackend = bridgeBackend
        if let liveRexBackend {
            self.shutdownPrimary = { await liveRexBackend.shutdown() }
        } else {
            self.shutdownPrimary = nil
        }
        self.shutdownBridge = { await bridgeBackend.shutdown() }
    }

    init(
        primaryBackend: (any TerminalBackend)?,
        bridgeBackend: any TerminalBackend,
        shutdownPrimary: (@Sendable () async -> Void)? = nil,
        shutdownBridge: @escaping @Sendable () async -> Void = {}
    ) {
        self.primaryBackend = primaryBackend
        self.bridgeBackend = bridgeBackend
        self.shutdownPrimary = shutdownPrimary
        self.shutdownBridge = shutdownBridge
    }

    public func openSession(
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

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        let route = defaultRoute(for: blockId)
        if let previousToken = activeTokenByBlock[blockId],
            let previousRoute = routeByToken[previousToken],
            previousRoute != route
        {
            routeByToken.removeValue(forKey: previousToken)
            await backend(for: previousRoute).closeSession(
                blockId: blockId,
                sessionToken: previousToken
            )
        }
        routeByToken[sessionToken] = route
        activeTokenByBlock[blockId] = sessionToken
        return await backend(for: route).openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities,
            sessionToken: sessionToken
        )
    }

    public func closeSession(blockId: String) async {
        if let token = activeTokenByBlock.removeValue(forKey: blockId),
            let route = routeByToken.removeValue(forKey: token)
        {
            await backend(for: route).closeSession(blockId: blockId, sessionToken: token)
            return
        }
        await backend(for: defaultRoute(for: blockId)).closeSession(blockId: blockId)
    }

    public func closeSession(blockId: String, sessionToken: UUID) async {
        let route = routeByToken.removeValue(forKey: sessionToken) ?? defaultRoute(for: blockId)
        if activeTokenByBlock[blockId] == sessionToken {
            activeTokenByBlock.removeValue(forKey: blockId)
        }
        await backend(for: route).closeSession(blockId: blockId, sessionToken: sessionToken)
    }

    public func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        await backend(for: currentRoute(for: blockId)).setIntent(intent, for: blockId)
    }

    public func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        await backend(for: currentRoute(for: blockId)).updateCapacity(grid, for: blockId)
    }

    public func sendInput(_ data: Data, to blockId: String) async {
        await backend(for: currentRoute(for: blockId)).sendInput(data, to: blockId)
    }

    public func requestResync(for blockId: String) async {
        await backend(for: currentRoute(for: blockId)).requestResync(for: blockId)
    }

    public func noteUserEngagement(for blockId: String) async {
        await backend(for: currentRoute(for: blockId)).noteUserEngagement(for: blockId)
    }

    public func clientDisplayName(for clientId: String) async -> String? {
        if clientId == "herdr" || clientId.hasPrefix("herdr:") {
            return "Herdr"
        }
        if let primaryBackend, let name = await primaryBackend.clientDisplayName(for: clientId) {
            return name
        }
        return await bridgeBackend.clientDisplayName(for: clientId)
    }

    public func shutdown() async {
        routeByToken.removeAll()
        activeTokenByBlock.removeAll()
        await shutdownBridge()
        if let shutdownPrimary {
            await shutdownPrimary()
        }
    }

    private func defaultRoute(for blockId: String) -> Route {
        if blockId.hasPrefix("herdr:") || primaryBackend == nil {
            return .bridge
        }
        return .primary
    }

    private func currentRoute(for blockId: String) -> Route {
        if let token = activeTokenByBlock[blockId], let route = routeByToken[token] {
            return route
        }
        return defaultRoute(for: blockId)
    }

    private func backend(for route: Route) -> any TerminalBackend {
        switch route {
        case .primary:
            return primaryBackend ?? bridgeBackend
        case .bridge:
            return bridgeBackend
        }
    }
}
