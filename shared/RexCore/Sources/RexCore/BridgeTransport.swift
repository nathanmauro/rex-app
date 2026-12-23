import Foundation

/// Live `rex-bridge.v1` transport (REST + multiplexed `/ws` JSON + binary `0x01` frames).
/// Honors the exact keepalive, frozen-timer guard, exponential backoff, and 4-fail `/api/health`
/// probe contract from `docs/protocol.md`.
public actor BridgeTransport: RexTransport {
    public nonisolated let mode: TransportMode = .bridge
    public nonisolated let displayEndpoint: String
    public nonisolated let events: AsyncStream<RexTransportEvent>

    let baseURL: URL
    let session: URLSession
    nonisolated let fileUploader: BlockFileUploader
    private let continuation: AsyncStream<RexTransportEvent>.Continuation
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    private let platformTag: String
    private let clientName: String

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private var isStopped = true
    private var lastRevision: UInt64?
    private var lastInboundAt = Date()
    private var lastPingSentAt: Date?
    private var pendingPingTs: Int64?
    private var pongDeadlineSec: TimeInterval = 5.0
    private var consecutiveFailures = 0
    private var currentBackoffMs: Double = 500
    private var latestRttMs: Int?

    private struct TerminalSubSpec {
        let streamId: UInt8
        let fit: Bool
        let cols: Int?
        let rows: Int?
        let history: Int?
    }

    public private(set) var welcomeHerdrConnected: Bool?
    public private(set) var welcomeHerdrVersion: String?

    private var streamBlockByID: [UInt8: String] = [:]
    private var binaryStreamHandlers: [UInt8: BinaryStreamHandler] = [:]
    private var terminalControlHandler: TerminalControlEventHandler?
    private var activeTerminalSubs: [String: TerminalSubSpec] = [:]
    private var activeFocusBackends: [String]?
    private var activeTranscriptSubs: Set<String> = []
    private var voiceSubscribed = false

    // Timing constants from docs/protocol.md
    private let silencePingIntervalSec: TimeInterval = 10.0
    private let normalPongDeadlineSec: TimeInterval = 5.0
    private let wakePongDeadlineSec: TimeInterval = 2.5
    private let frozenTimerSlackSec: TimeInterval = 2.0
    private let minBackoffMs: Double = 500
    private let maxBackoffMs: Double = 10_000
    private let healthProbeThreshold = 4

    public init(
        baseURLString: String,
        platformTag: String = "ios",
        clientName: String = "rex-ios"
    ) {
        let resolved = TransportURLHelper.normalizedBaseURL(baseURLString)
        self.baseURL = resolved
        self.displayEndpoint = resolved.absoluteString
        self.platformTag = platformTag
        self.clientName = clientName

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
        self.fileUploader = BlockFileUploader(baseURL: resolved)

        var streamCont: AsyncStream<RexTransportEvent>.Continuation!
        self.events = AsyncStream<RexTransportEvent> { cont in
            streamCont = cont
        }
        self.continuation = streamCont
    }

    deinit {
        continuation.finish()
    }

    public func connect() async {
        isStopped = false
        consecutiveFailures = 0
        currentBackoffMs = minBackoffMs
        reconnectTask?.cancel()
        reconnectTask = nil
        await openSocket()
    }

    public func disconnect() async {
        isStopped = true
        reconnectTask?.cancel()
        reconnectTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        continuation.yield(.connectionChanged(.disconnected))
    }

    public func handleForegroundWake() async {
        guard !isStopped else {
            return
        }
        guard wsTask != nil else {
            reconnectTask?.cancel()
            await openSocket()
            return
        }
        // Tight 2.5s pong deadline immediately after foreground/wake.
        pongDeadlineSec = wakePongDeadlineSec
        await sendPingNow()
    }

    // MARK: - WebSocket Lifecycle

    private func openSocket() async {
        guard !isStopped else {
            return
        }

        keepaliveTask?.cancel()
        receiveTask?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)

        if consecutiveFailures == 0 {
            continuation.yield(.connectionChanged(.connecting))
        } else {
            continuation.yield(.connectionChanged(.reconnecting(attempt: consecutiveFailures)))
        }

        let wsURL = TransportURLHelper.webSocketURL(fromBase: baseURL, path: "/ws")
        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 10
        let task = session.webSocketTask(with: request)
        wsTask = task
        lastInboundAt = Date()
        pendingPingTs = nil
        lastPingSentAt = nil
        pongDeadlineSec = normalPongDeadlineSec
        task.resume()

        // Send rex-bridge.v1 hello immediately.
        var hello: [String: Any] = [
            "t": "hello",
            "clientName": clientName,
            "clientVersion": "0.1.0",
            "platform": platformTag,
        ]
        if let lastRevision {
            hello["lastRevision"] = lastRevision
        }
        await sendJSONFrame(hello, on: task)

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
        keepaliveTask = Task { [weak self] in
            await self?.keepaliveLoop(task: task)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && wsTask === task {
            do {
                let message = try await task.receive()
                lastInboundAt = Date()
                switch message {
                case .string(let text):
                    if let data = text.data(using: .utf8) {
                        handleTextFrame(data)
                    }
                case .data(let data):
                    handleBinaryFrame(data)
                @unknown default:
                    break
                }
            } catch {
                if wsTask === task && !isStopped {
                    await handleSocketDrop(error: error)
                }
                return
            }
        }
    }

    private func keepaliveLoop(task: URLSessionWebSocketTask) async {
        let tickSec: TimeInterval = 1.0
        var expectedTickAt = Date().addingTimeInterval(tickSec)

        while !Task.isCancelled && wsTask === task && !isStopped {
            try? await Task.sleep(for: .seconds(tickSec))
            guard !Task.isCancelled && wsTask === task && !isStopped else {
                return
            }

            let now = Date()
            let drift = now.timeIntervalSince(expectedTickAt)
            expectedTickAt = now.addingTimeInterval(tickSec)

            // Frozen-timer guard: if wall clock jumped > 2s past scheduled tick, probe immediately
            // instead of falsely declaring the link dead.
            if drift > frozenTimerSlackSec {
                pongDeadlineSec = wakePongDeadlineSec
                await sendPingNow()
                continue
            }

            if let sentAt = lastPingSentAt, pendingPingTs != nil {
                if now.timeIntervalSince(sentAt) >= pongDeadlineSec {
                    await handleSocketDrop(error: URLError(.timedOut))
                    return
                }
                continue
            }

            if now.timeIntervalSince(lastInboundAt) >= silencePingIntervalSec {
                pongDeadlineSec = normalPongDeadlineSec
                await sendPingNow()
            }
        }
    }

    private func sendPingNow() async {
        guard let task = wsTask else {
            return
        }
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        pendingPingTs = ts
        lastPingSentAt = Date()
        await sendJSONFrame(["t": "ping", "ts": ts], on: task)
    }

    private func handleSocketDrop(error: Error) async {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        pendingPingTs = nil
        lastPingSentAt = nil

        guard !isStopped else {
            return
        }

        consecutiveFailures += 1

        if consecutiveFailures >= healthProbeThreshold {
            await probeHealthAfterFailures(lastError: error)
        } else {
            continuation.yield(.connectionChanged(.reconnecting(attempt: consecutiveFailures)))
        }

        let jitter = Double.random(in: 0.8...1.2)
        let delayMs = min(maxBackoffMs, currentBackoffMs) * jitter
        currentBackoffMs = min(maxBackoffMs, currentBackoffMs * 2.0)

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delayMs)))
            await self?.openSocket()
        }
    }

    private func probeHealthAfterFailures(lastError: Error) async {
        do {
            let url = baseURL.appendingPathComponent("api/health")
            var req = URLRequest(url: url)
            req.timeoutInterval = 5
            let (data, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 403 {
                if let env = try? decoder.decode(BridgeErrorEnvelope.self, from: data) {
                    continuation.yield(
                        .connectionChanged(
                            .authDenied(code: env.error.code, message: env.error.message)
                        )
                    )
                } else {
                    continuation.yield(
                        .connectionChanged(
                            .authDenied(
                                code: "auth_required",
                                message: "Tailscale identity check rejected (403)."
                            )
                        )
                    )
                }
                // Back off calmly on auth failures rather than spinning rapidly.
                currentBackoffMs = maxBackoffMs
                return
            }
            continuation.yield(
                .connectionChanged(
                    .unreachable(
                        message:
                            "Bridge HTTP \(code) at \(TransportURLHelper.hostAndPort(of: baseURL))."
                    )
                )
            )
        } catch {
            let detail = lastError.localizedDescription
            continuation.yield(
                .connectionChanged(
                    .unreachable(
                        message:
                            "Cannot reach \(TransportURLHelper.hostAndPort(of: baseURL)): \(detail)"
                    )
                )
            )
        }
    }

    private func restoreSubscriptions() async {
        for (blockId, sub) in activeTerminalSubs {
            var frame: [String: Any] = [
                "t": "subscribe_terminal",
                "blockId": blockId,
                "streamId": Int(sub.streamId),
                "mode": sub.fit ? "fit" : "watch",
                "replayLines": sub.history ?? 2000,
            ]
            if let history = sub.history {
                frame["history"] = history
            }
            if let cols = sub.cols, let rows = sub.rows, sub.fit {
                frame["cols"] = cols
                frame["rows"] = rows
            }
            await sendJSONFrame(frame)
        }
        if let backends = activeFocusBackends, !backends.isEmpty {
            await sendJSONFrame(["t": "subscribe_focus", "backends": backends])
        }
        for blockId in activeTranscriptSubs {
            await sendJSONFrame(["t": "subscribe_transcript", "blockId": blockId])
        }
        if voiceSubscribed {
            await sendJSONFrame(["t": "subscribe_voice"])
        }
    }

    // MARK: - Direct Terminal Stream Handlers

    /// Delivers raw `[0x01][streamId][VT]` payloads straight to the subscriber, bypassing the
    /// shared `events` stream and observable SwiftUI stores.
    public func registerBinaryStreamHandler(
        _ handler: @escaping BinaryStreamHandler,
        for streamId: UInt8
    ) async {
        binaryStreamHandlers[streamId] = handler
    }

    public func unregisterBinaryStreamHandler(for streamId: UInt8) async {
        binaryStreamHandlers.removeValue(forKey: streamId)
    }

    /// Optional synchronous sink for terminal lifecycle frames so `terminal_ready` / `terminal_meta`
    /// stay strictly ordered ahead of binary `[0x01]` frames read on the next receive turn.
    public func setTerminalControlHandler(_ handler: TerminalControlEventHandler?) async {
        terminalControlHandler = handler
    }

    private func emitTerminalControl(_ event: RexTransportEvent) {
        if let terminalControlHandler {
            terminalControlHandler(event)
            return
        }
        continuation.yield(event)
    }

    // MARK: - Frame Decoding

    func handleBinaryFrame(_ data: Data) {
        guard data.count >= 2 else {
            return
        }
        let kind = data[data.startIndex]
        guard kind == 0x01 else {
            return
        }
        let streamId = data[data.index(after: data.startIndex)]
        let payloadStart = data.index(data.startIndex, offsetBy: 2)
        let payload = Data(data[payloadStart...])
        if let handler = binaryStreamHandlers[streamId] {
            handler(payload)
            return
        }
        if let blockId = streamBlockByID[streamId] {
            continuation.yield(
                .terminalData(blockId: blockId, streamId: streamId, payload: payload))
        }
    }

    func handleTextFrame(_ data: Data) {
        struct TypePeek: Decodable { let t: String }
        guard let peek = try? decoder.decode(TypePeek.self, from: data) else {
            return
        }

        switch peek.t {
        case "welcome":
            struct WelcomeFrame: Decodable {
                let herdrConnected: Bool?
                let herdrVersion: String?
            }
            if let welcome = try? decoder.decode(WelcomeFrame.self, from: data) {
                welcomeHerdrConnected = welcome.herdrConnected
                welcomeHerdrVersion = welcome.herdrVersion
            }
            consecutiveFailures = 0
            currentBackoffMs = minBackoffMs
            continuation.yield(.connectionChanged(.connected(rttMs: latestRttMs)))
            Task { [weak self] in
                await self?.restoreSubscriptions()
                await self?.sendPingNow()
            }

        case "pong":
            struct PongFrame: Decodable { let ts: Int64 }
            if let pong = try? decoder.decode(PongFrame.self, from: data) {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let rtt = max(0, Int(nowMs - pong.ts))
                latestRttMs = rtt
                if pendingPingTs == pong.ts {
                    pendingPingTs = nil
                    lastPingSentAt = nil
                }
                pongDeadlineSec = normalPongDeadlineSec
                continuation.yield(.connectionChanged(.connected(rttMs: rtt)))
            }

        case "snapshot":
            struct SnapshotFrame: Decodable { let state: StateSnapshot }
            if let frame = try? decoder.decode(SnapshotFrame.self, from: data) {
                lastRevision = frame.state.revision
                continuation.yield(.snapshot(frame.state))
            }

        case "block_upsert":
            struct Frame: Decodable {
                let revision: UInt64
                let block: BlockSummary
                let attentionCount: Int
                let counts: StateCounts
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                lastRevision = f.revision
                continuation.yield(
                    .blockUpsert(
                        revision: f.revision,
                        block: f.block,
                        attentionCount: f.attentionCount,
                        counts: f.counts
                    )
                )
            }

        case "block_removed":
            struct Frame: Decodable {
                let revision: UInt64
                let blockId: String
                let sessionId: String
                let windowId: String
                let attentionCount: Int
                let counts: StateCounts
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                lastRevision = f.revision
                continuation.yield(
                    .blockRemoved(
                        revision: f.revision,
                        blockId: f.blockId,
                        sessionId: f.sessionId,
                        windowId: f.windowId,
                        attentionCount: f.attentionCount,
                        counts: f.counts
                    )
                )
            }

        case "sessions_changed":
            struct Frame: Decodable {
                let revision: UInt64
                let sessions: [SessionGroup]
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                lastRevision = f.revision
                continuation.yield(.sessionsChanged(revision: f.revision, sessions: f.sessions))
            }

        case "meta_updated":
            struct Frame: Decodable {
                let revision: UInt64
                let blockId: String
                let meta: BlockMeta
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                lastRevision = f.revision
                continuation.yield(
                    .metaUpdated(revision: f.revision, blockId: f.blockId, meta: f.meta)
                )
            }

        case "terminal_ready":
            struct Frame: Decodable {
                let blockId: String
                let streamId: Int
                let cols: Int
                let rows: Int
                let mode2004: Bool
                let altScreen: Bool
                let ownerClientId: String?
                let reset: Bool?
                let historyLines: Int?
                let hasMoreHistory: Bool?
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                let sid = UInt8(clamping: f.streamId)
                streamBlockByID[sid] = f.blockId
                emitTerminalControl(
                    .terminalReady(
                        blockId: f.blockId,
                        streamId: sid,
                        cols: f.cols,
                        rows: f.rows,
                        mode2004: f.mode2004,
                        altScreen: f.altScreen,
                        ownerClientId: f.ownerClientId,
                        reset: f.reset ?? true,
                        historyLines: f.historyLines,
                        hasMoreHistory: f.hasMoreHistory
                    )
                )
            }

        case "terminal_meta":
            struct Exited: Decodable { let code: Int }
            struct Frame: Decodable {
                let blockId: String
                let streamId: Int
                let cols: Int?
                let rows: Int?
                let mode2004: Bool?
                let altScreen: Bool?
                let ownerClientId: String?
                let exited: Exited?
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                emitTerminalControl(
                    .terminalMeta(
                        blockId: f.blockId,
                        streamId: UInt8(clamping: f.streamId),
                        cols: f.cols,
                        rows: f.rows,
                        mode2004: f.mode2004,
                        altScreen: f.altScreen,
                        ownerClientId: f.ownerClientId,
                        exitCode: f.exited?.code
                    )
                )
            }

        case "terminal_closed":
            struct Frame: Decodable {
                let blockId: String
                let streamId: Int
                let reason: String?
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                let sid = UInt8(clamping: f.streamId)
                streamBlockByID.removeValue(forKey: sid)
                emitTerminalControl(
                    .terminalClosed(
                        blockId: f.blockId,
                        streamId: sid,
                        reason: f.reason
                    )
                )
            }

        case "terminal_error":
            struct Frame: Decodable {
                let blockId: String
                let streamId: Int
                let error: String
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                emitTerminalControl(
                    .terminalError(
                        blockId: f.blockId,
                        streamId: UInt8(clamping: f.streamId),
                        message: f.error
                    )
                )
            }

        case "focus_changed":
            struct Frame: Decodable {
                let activeFocus: ActiveFocusState
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.focusChanged(f.activeFocus))
            }

        case "transcript_append":
            struct Frame: Decodable {
                let blockId: String
                let turns: [TranscriptTurn]
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.transcriptAppend(blockId: f.blockId, turns: f.turns))
            }

        case "transcript_update":
            struct Frame: Decodable {
                let blockId: String
                let turn: TranscriptTurn
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.transcriptUpdate(blockId: f.blockId, turn: f.turn))
            }

        case "voice_place":
            struct Frame: Decodable { let voice: VoicePlaceState }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.voicePlace(f.voice))
            }

        case "voice_caption":
            struct Frame: Decodable { let segment: VoiceCaptionSegment }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.voiceCaption(f.segment))
            }

        case "voice_warning":
            if let w = try? decoder.decode(VoiceWarning.self, from: data) {
                continuation.yield(.voiceWarning(w))
            }

        case "error":
            struct Frame: Decodable {
                let code: String
                let message: String
            }
            if let f = try? decoder.decode(Frame.self, from: data) {
                continuation.yield(.protocolError(code: f.code, message: f.message))
            }

        default:
            break
        }
    }

    func sendJSONFrame(_ dict: [String: Any], on target: URLSessionWebSocketTask? = nil)
        async
    {
        guard let task = target ?? wsTask,
            let data = try? JSONSerialization.data(withJSONObject: dict),
            let text = String(data: data, encoding: .utf8)
        else {
            return
        }
        try? await task.send(.string(text))
    }

    // MARK: - Subscriptions

    public func subscribeTerminal(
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

    public func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?,
        history: Int?
    ) async {
        streamBlockByID[streamId] = blockId
        activeTerminalSubs[blockId] = TerminalSubSpec(
            streamId: streamId,
            fit: fitMode,
            cols: cols,
            rows: rows,
            history: history
        )
        var frame: [String: Any] = [
            "t": "subscribe_terminal",
            "blockId": blockId,
            "streamId": Int(streamId),
            "mode": fitMode ? "fit" : "watch",
            "replayLines": history ?? 2000,
        ]
        if let history {
            frame["history"] = history
        }
        if fitMode, let cols, let rows {
            frame["cols"] = cols
            frame["rows"] = rows
        }
        await sendJSONFrame(frame)
    }

    public func unsubscribeTerminal(blockId: String, streamId: UInt8) async {
        if activeTerminalSubs[blockId]?.streamId == streamId {
            activeTerminalSubs.removeValue(forKey: blockId)
        }
        streamBlockByID.removeValue(forKey: streamId)
        await sendJSONFrame([
            "t": "unsubscribe_terminal",
            "blockId": blockId,
            "streamId": Int(streamId),
        ])
    }

    public func sendTerminalRawInput(blockId: String, data: String) async {
        await sendTerminalRawInput(blockId: blockId, data: data, bytesB64: nil)
    }

    public func sendTerminalRawInput(blockId: String, data: String?, bytesB64: String?) async {
        var frame: [String: Any] = [
            "t": "terminal_input_raw",
            "blockId": blockId,
        ]
        if let data {
            frame["data"] = data
        }
        if let bytesB64 {
            frame["bytesB64"] = bytesB64
        }
        guard data != nil || bytesB64 != nil else {
            return
        }
        await sendJSONFrame(frame)
    }

    public func sendSubscribeFocus(backends: [String]) async {
        activeFocusBackends = backends
        await sendJSONFrame([
            "t": "subscribe_focus",
            "backends": backends,
        ])
    }

    public func sendUnsubscribeFocus() async {
        activeFocusBackends = nil
        await sendJSONFrame([
            "t": "unsubscribe_focus"
        ])
    }

    public func subscribeTranscript(blockId: String) async {
        activeTranscriptSubs.insert(blockId)
        await sendJSONFrame(["t": "subscribe_transcript", "blockId": blockId])
    }

    public func unsubscribeTranscript(blockId: String) async {
        activeTranscriptSubs.remove(blockId)
        await sendJSONFrame(["t": "unsubscribe_transcript", "blockId": blockId])
    }

    public func subscribeVoice() async {
        voiceSubscribed = true
        await sendJSONFrame(["t": "subscribe_voice"])
    }

    public func unsubscribeVoice() async {
        voiceSubscribed = false
        await sendJSONFrame(["t": "unsubscribe_voice"])
    }

    // MARK: - REST Client

    func request<T: Decodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> T {
        let baseStr = baseURL.absoluteString
        let fullStr = baseStr + path
        guard var comps = URLComponents(string: fullStr) else {
            throw RexAPIError.network("Malformed URL: \(fullStr)")
        }
        if !query.isEmpty {
            comps.queryItems = query
        }
        guard let url = comps.url else {
            throw RexAPIError.network("Invalid URL components for \(path)")
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw RexAPIError.network(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let envelope = try? decoder.decode(BridgeErrorEnvelope.self, from: data) {
                throw RexAPIError(
                    statusCode: status,
                    code: envelope.error.code,
                    message: envelope.error.message,
                    retryable: envelope.error.retryable,
                    draftPreview: envelope.error.details?.draftPreview
                )
            }
            throw RexAPIError(
                statusCode: status,
                code: "http_\(status)",
                message: "Bridge returned HTTP \(status).",
                retryable: status >= 500 || status == 429,
                draftPreview: nil
            )
        }

        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw RexAPIError(
                statusCode: status,
                code: "decode_error",
                message: "Failed to decode \(path): \(error.localizedDescription)",
                retryable: false,
                draftPreview: nil
            )
        }
    }

    public func fetchHealth() async throws -> HealthResponse {
        try await request(method: "GET", path: "/api/health")
    }

    public func fetchState() async throws -> StateSnapshot {
        let state: StateSnapshot = try await request(method: "GET", path: "/api/state")
        lastRevision = state.revision
        return state
    }

    public func fetchFocus() async throws -> ActiveFocusState? {
        struct Payload: Decodable {
            let activeFocus: ActiveFocusState?

            private enum CodingKeys: String, CodingKey {
                case activeFocus
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if container.contains(.activeFocus) {
                    self.activeFocus = try container.decodeIfPresent(
                        ActiveFocusState.self,
                        forKey: .activeFocus
                    )
                } else {
                    self.activeFocus = try? ActiveFocusState(from: decoder)
                }
            }
        }
        let payload: Payload = try await request(method: "GET", path: "/api/focus")
        return payload.activeFocus
    }

    public func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        return try await request(method: "GET", path: "/api/blocks/\(seg)")
    }

    public func updateBlockMeta(
        blockId: String,
        pinned: Bool?,
        muted: Bool?,
        unread: Bool?
    ) async throws -> MetaUpdateResponse {
        struct Body: Encodable {
            let pinned: Bool?
            let muted: Bool?
            let unread: Bool?
        }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(Body(pinned: pinned, muted: muted, unread: unread))
        return try await request(method: "PATCH", path: "/api/blocks/\(seg)/meta", body: data)
    }

    public func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        return try await request(
            method: "GET",
            path: "/api/blocks/\(seg)/transcript",
            query: [URLQueryItem(name: "limit", value: String(limit))]
        )
    }

    public func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws
        -> ScreenResponse
    {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        return try await request(
            method: "GET",
            path: "/api/blocks/\(seg)/screen",
            query: [
                URLQueryItem(name: "format", value: "vt"),
                URLQueryItem(name: "lines", value: String(lines)),
                URLQueryItem(name: "unwrap", value: unwrap ? "true" : "false"),
            ]
        )
    }

    public func sendMessage(blockId: String, request sendReq: SendRequest) async throws
        -> SendResponse
    {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(sendReq)
        return try await request(method: "POST", path: "/api/blocks/\(seg)/send", body: data)
    }

    public func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws
        -> KeyResponse
    {
        struct Body: Encodable {
            let key: String
            let idempotencyKey: String
        }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(Body(key: key.rawValue, idempotencyKey: idempotencyKey))
        return try await request(method: "POST", path: "/api/blocks/\(seg)/key", body: data)
    }

    public func answerPrompt(
        blockId: String,
        request answerReq: PromptAnswerRequest
    ) async throws -> PromptAnswerResponse {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(answerReq)
        return try await request(
            method: "POST",
            path: "/api/blocks/\(seg)/prompt/answer",
            body: data
        )
    }

    public func ownBlock(
        blockId: String,
        take: Bool,
        cols: Int?,
        rows: Int?
    ) async throws -> OwnBlockResponse {
        struct Body: Encodable {
            let mode: String
            let cols: Int?
            let rows: Int?
        }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(
            Body(mode: take ? "take" : "release", cols: cols, rows: rows)
        )
        return try await request(method: "POST", path: "/api/blocks/\(seg)/own", body: data)
    }

    public func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse {
        struct Body: Encodable {
            let cols: Int
            let rows: Int
        }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(Body(cols: cols, rows: rows))
        return try await request(method: "POST", path: "/api/blocks/\(seg)/resize", body: data)
    }

    public func fetchDiff(blockId: String) async throws -> DiffResponse {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        return try await request(method: "GET", path: "/api/blocks/\(seg)/diff")
    }

    public func focusOnMac(blockId: String) async throws -> FocusMacResponse {
        let seg = TransportURLHelper.encodePathSegment(blockId)
        return try await request(
            method: "POST", path: "/api/blocks/\(seg)/focus-mac", body: Data("{}".utf8))
    }

    public func fetchActions(query: String) async throws -> ActionsResponse {
        let items = query.isEmpty ? [] : [URLQueryItem(name: "q", value: query)]
        return try await request(method: "GET", path: "/api/actions", query: items)
    }

    public func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse {
        struct Body: Encodable {
            let action: String
            let sessionId: String?
            let windowId: String?
            let blockId: String?
            let confirmed: Bool
        }
        let data = try encoder.encode(
            Body(
                action: name,
                sessionId: sessionId,
                windowId: windowId,
                blockId: blockId,
                confirmed: confirmed
            )
        )
        return try await request(method: "POST", path: "/api/actions/perform", body: data)
    }

    public func createSession(label: String?, cwd: String?, preset: AgentKind) async throws
        -> WorkspaceCreateResponse
    {
        try await createSession(
            label: label,
            cwd: cwd,
            preset: preset,
            backend: nil,
            machine: nil
        )
    }

    public func createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind,
        backend: String?,
        machine: String?
    ) async throws -> WorkspaceCreateResponse {
        struct Body: Encodable {
            let label: String?
            let cwd: String?
            let preset: String
            let backend: String?
            let machine: String?
        }
        let data = try encoder.encode(
            Body(
                label: label,
                cwd: cwd,
                preset: preset.rawValue,
                backend: backend,
                machine: machine
            )
        )
        return try await request(method: "POST", path: "/api/sessions", body: data)
    }

    public func createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        struct Body: Encodable {
            let label: String?
            let cwd: String?
            let preset: String
        }
        let seg = TransportURLHelper.encodePathSegment(sessionId)
        let data = try encoder.encode(Body(label: label, cwd: cwd, preset: preset.rawValue))
        return try await request(
            method: "POST",
            path: "/api/sessions/\(seg)/windows",
            body: data
        )
    }

    public func splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        struct Body: Encodable {
            let direction: String
            let cwd: String?
            let preset: String
        }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(
            Body(direction: direction, cwd: cwd, preset: preset.rawValue)
        )
        return try await request(method: "POST", path: "/api/blocks/\(seg)/split", body: data)
    }

    public func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse {
        struct Body: Encodable { let confirmed: Bool }
        let seg = TransportURLHelper.encodePathSegment(blockId)
        let data = try encoder.encode(Body(confirmed: confirmed))
        return try await request(method: "POST", path: "/api/blocks/\(seg)/close", body: data)
    }

    public func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse
    {
        try await request(
            method: "GET",
            path: "/api/search",
            query: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "scope", value: scope.rawValue),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
    }
}
