import Foundation
import RexCore
import RexTerminalKit
import os

/// Configuration for the `rex.control.v1` `hello` handshake frame.
public struct RexHelloConfig: Equatable, Sendable {
    public let kind: String
    public let platform: String
    public let name: String
    public let version: String
    public let apiRevision: UInt64
    public let apiMinRevision: UInt64
    public let label: String

    public static var defaultPlatform: String {
        #if os(macOS)
            return "macos"
        #else
            return "ios"
        #endif
    }

    public static var defaultLabel: String {
        #if os(macOS)
            return Host.current().localizedName ?? "mac"
        #else
            return "ios"
        #endif
    }

    public init(
        kind: String = "app",
        platform: String = defaultPlatform,
        name: String = "rex-cockpit",
        version: String = "0.1.0",
        apiRevision: UInt64 = UInt64(RexWireModule.apiRevision),
        apiMinRevision: UInt64 = UInt64(RexWireModule.apiMinRevision),
        label: String = defaultLabel
    ) {
        self.kind = kind
        self.platform = platform
        self.name = name
        self.version = version
        self.apiRevision = apiRevision
        self.apiMinRevision = apiMinRevision
        self.label = label
    }

    /// Encodes the uncompressed `hello` frame JSON, ensuring UTF-8 length stays strictly `< 480` B
    /// (and well below the `512` B wire hard limit), truncating `label` if a host name is unusually long.
    public func encodeHelloFrame(
        reconnectToken: String? = nil,
        maxBytes: Int = RexWireModule.maxHelloTargetBytes
    ) throws -> Data {
        struct HelloClient: Encodable {
            let kind: String
            let platform: String
            let name: String
            let version: String
            let label: String
        }

        struct HelloEnvelope: Encodable {
            let type = "hello"
            let api_revision: UInt64
            let api_min_revision: UInt64
            let client: HelloClient
            let reconnect_token: String?
        }

        func serialize(label candidate: String) throws -> Data {
            let envelope = HelloEnvelope(
                api_revision: apiRevision,
                api_min_revision: apiMinRevision,
                client: HelloClient(
                    kind: kind,
                    platform: platform,
                    name: name,
                    version: version,
                    label: candidate
                ),
                reconnect_token: reconnectToken
            )
            return try RexWireJSON.encodeData(envelope, sortedKeys: true)
        }

        let initial = try serialize(label: label)
        if initial.count < maxBytes {
            return initial
        }

        // Trim host label to fit beneath `maxBytes` when possible.
        let baseline = try serialize(label: "")
        let headroom = maxBytes - baseline.count - 1
        if headroom > 0 {
            let trimmedData = WSFrameCodec.truncateUTF8(label, maxBytes: headroom)
            let trimmedLabel = String(decoding: trimmedData, as: UTF8.self)
            var current = trimmedLabel
            while !current.isEmpty {
                let data = try serialize(label: current)
                if data.count < maxBytes {
                    return data
                }
                current.removeLast()
            }
        }

        throw RexWireError.helloTooLarge(byteCount: initial.count, limit: maxBytes)
    }
}

/// Decoded `welcome` handshake reply on `rex.control.v1`.
public struct RexControlWelcome: Equatable, Sendable {
    public let protocolName: String
    public let maxMessageBytes: Int
    public let clientId: String
    public let reconnectToken: String?
    public let resumed: Bool
    public let apiRevision: UInt64
    public let apiServerRevision: UInt64
}

/// Ticket returned by `data.connect`.
public struct RexDataTicket: Codable, Equatable, Sendable {
    public let ticket: String
    public let expiresInMs: UInt32

    enum CodingKeys: String, CodingKey {
        case ticket
        case expiresInMs = "expires_in_ms"
    }
}

/// One entry of `client.list`.
public struct RexClientInfo: Equatable, Sendable {
    public let clientId: String
    public let name: String?
    public let label: String?
    public let platform: String?

    public init(clientId: String, name: String?, label: String?, platform: String?) {
        self.clientId = clientId
        self.name = name
        self.label = label
        self.platform = platform
    }

    /// Short owner name for guest chips: the desktop app reports itself as `Rex`, which reads as
    /// ambiguous next to Rex Cockpit, so it is shown as `Rex.app`.
    public var displayName: String? {
        switch name {
        case nil, "":
            return label
        case "Rex":
            return "Rex.app"
        case "rex-cockpit":
            return "Rex Cockpit"
        case "rex-ios":
            return "Rex iOS"
        case let other?:
            return other
        }
    }
}

/// Minimal block descriptor returned by `session.describe_block`.
public struct RexBlockDescription: Equatable, Sendable {
    public struct DataRef: Equatable, Sendable {
        public let id: String
        public let subprotocol: String?
    }

    public let blockId: String
    public let flavor: String?
    public let label: String?
    public let owner: String?
    public let dataRefs: [DataRef]
}

/// Output payload returned by `com.superlogical.terminal.size`.
public struct TerminalSizeResult: Equatable, Sendable {
    public struct DesiredSize: Equatable, Sendable {
        public let clientId: String
        public let columns: Int
        public let rows: Int
        public let updatedAt: Date?
    }

    public let columns: Int
    public let rows: Int
    public let cellWidthPx: Int
    public let cellHeightPx: Int
    public let owner: String?
    public let desired: [DesiredSize]

    public var grid: TerminalGrid {
        TerminalGrid(
            cols: columns,
            rows: rows,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx
        )
    }
}

/// Control-plane lifecycle and ownership events emitted by `RexControlClient`.
public enum RexControlEvent: Equatable, Sendable {
    case resumed(clientId: String, apiRevision: UInt64)
    case restarted(clientId: String, apiRevision: UInt64)
    case disconnected(reason: String)
    case blockOwnerChanged(
        sessionId: String,
        blockId: String,
        owner: String?,
        previous: String?,
        reason: String?
    )
    case blockClosed(sessionId: String, blockId: String)
    case sessionDestroyed(sessionId: String)
}

/// Direct Unix-socket `rex.control.v1` actor scoped strictly to the terminal driver RPCs (§2.1).
///
/// RPC surface:
/// `session.attach`, `session.describe_block`, `session.own_block`, `session.disown_block`,
/// `data.connect`, `com.superlogical.terminal.{resize,write,format,modes,size}`, `client.reply`.
public actor RexControlClient: OwnershipTransport {
    private static let logger = Logger(
        subsystem: "dev.nathan.rex.wire", category: "RexControlClient")

    private static let unsupportedCallbackEvents: Set<String> = [
        "client_prompt_requested",
        "client_call_requested",
        "client_perform_requested",
    ]

    private static let orderedMethods: Set<String> = [
        "session.own_block",
        "session.disown_block",
    ]

    private struct PendingRPC {
        let method: String
        let continuation: CheckedContinuation<RPCResult, Error>
        let timeoutTask: Task<Void, Never>
    }

    private struct RPCResult: Sendable {
        let seq: ControlSeq
        let payload: JSONValue
    }

    private struct WriteQueueState {
        let sessionId: String
        var buffered = Data()
        var waiters: [CheckedContinuation<Int, Error>] = []
        var isDraining = false
        var totalWritten = 0
    }

    public let unixPath: String
    public let helloConfig: RexHelloConfig
    public let autoReconnect: Bool
    public let resumeWindow: Duration
    public let keepaliveInterval: Duration
    public let rpcTimeout: Duration
    public let maxRawWriteChunkBytes: Int

    private var socket: RexWebSocket?
    private var readerTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var connectInFlight: Task<RexControlWelcome, Error>?

    private var isStopped = false
    private var reconnectAttempt = 0

    private var clientId: String?
    private var serverApiRevision: UInt64 = UInt64(RexWireModule.apiRevision)
    private var maxMessageBytes: Int = RexWireModule.defaultMaxMessageBytes
    private var lastAppliedSeq: ControlSeq = 0

    // Retain `previousReconnectToken` until `welcome` is fully verified.
    private var reconnectToken: String?
    private var previousReconnectToken: String?
    private var disconnectedAt: ContinuousClock.Instant?

    private var nextRpcId: UInt64 = 1
    private var pendingRPCs: [String: PendingRPC] = [:]
    private var sequentialTail: Task<Void, Never>?

    private var attachedSessions: Set<String> = []
    private var attachInFlight: [String: Task<Void, Error>] = [:]
    private var writeQueues: [String: WriteQueueState] = [:]

    private var eventSubscribers: [UUID: AsyncStream<RexControlEvent>.Continuation] = [:]

    public init(
        unixPath: String,
        helloConfig: RexHelloConfig = RexHelloConfig(),
        autoReconnect: Bool = true,
        resumeWindow: Duration = .seconds(RexWireModule.defaultResumeWindowSeconds),
        keepaliveInterval: Duration = .seconds(RexWireModule.defaultKeepaliveIntervalSeconds),
        rpcTimeout: Duration = .seconds(10),
        maxRawWriteChunkBytes: Int = RexWireModule.defaultMaxRawWriteChunkBytes
    ) {
        self.unixPath = unixPath
        self.helloConfig = helloConfig
        self.autoReconnect = autoReconnect
        self.resumeWindow = resumeWindow
        self.keepaliveInterval = keepaliveInterval
        self.rpcTimeout = rpcTimeout
        self.maxRawWriteChunkBytes = max(1, min(maxRawWriteChunkBytes, 128 * 1_024))
    }

    public var isConnected: Bool {
        socket?.isOpen == true
    }

    public var currentClientId: String? {
        clientId
    }

    public var currentSeq: ControlSeq {
        lastAppliedSeq
    }

    public var currentMaxMessageBytes: Int {
        maxMessageBytes
    }

    public var currentApiRevision: UInt64 {
        serverApiRevision
    }

    /// Creates a live subscription stream for control lifecycle & `block_owner_changed` events.
    public func subscribeEvents() -> AsyncStream<RexControlEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            self.eventSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        eventSubscribers.removeValue(forKey: id)
    }

    private func broadcast(_ event: RexControlEvent) {
        for continuation in eventSubscribers.values {
            continuation.yield(event)
        }
    }

    // MARK: - Connection Lifecycle

    /// Ensures the control socket is connected (single-flight when called concurrently).
    @discardableResult
    public func ensureConnected() async throws -> RexControlWelcome? {
        if isConnected {
            return nil
        }
        return try await connect()
    }

    /// Connects (or reconnects with a valid `reconnect_token` within 55 s) to `/api/control`.
    @discardableResult
    public func connect() async throws -> RexControlWelcome {
        if let existing = connectInFlight {
            return try await existing.value
        }

        isStopped = false
        reconnectTask?.cancel()
        reconnectTask = nil

        let task = Task<RexControlWelcome, Error> {
            try await self.performConnect()
        }
        connectInFlight = task

        do {
            let welcome = try await task.value
            connectInFlight = nil
            return welcome
        } catch {
            connectInFlight = nil
            throw error
        }
    }

    private func performConnect() async throws -> RexControlWelcome {
        // Reset per-connection sequence counter on every socket open (fixes B5).
        lastAppliedSeq = 0

        let candidateToken = usableReconnectToken()
        let ws = try await RexWebSocket.connect(
            unixPath: unixPath,
            path: "/api/control",
            subprotocol: RexWireModule.controlProtocol,
            maxMessageBytes: maxMessageBytes,
            timeout: .seconds(5)
        )

        let helloData = try helloConfig.encodeHelloFrame(reconnectToken: candidateToken)
        if helloData.count >= RexWireModule.maxHelloWireBytes {
            ws.abort(reason: "hello exceeds 512 bytes")
            throw RexWireError.helloTooLarge(
                byteCount: helloData.count,
                limit: RexWireModule.maxHelloWireBytes
            )
        }

        // Preserve previous token until welcome is verified below.
        previousReconnectToken = candidateToken

        do {
            try await ws.sendText(helloData)
            let welcome = try await awaitWelcome(on: ws)

            // Verify exact protocol identity.
            guard welcome.protocolName == RexWireModule.controlProtocol else {
                ws.abort(reason: "unexpected control protocol")
                throw RexWireError.unexpectedProtocol(
                    expected: RexWireModule.controlProtocol,
                    actual: welcome.protocolName
                )
            }

            // Tear down any stale socket handle.
            readerTask?.cancel()
            keepaliveTask?.cancel()

            socket = ws
            reconnectAttempt = 0
            disconnectedAt = nil
            clientId = welcome.clientId
            serverApiRevision = welcome.apiServerRevision
            maxMessageBytes = max(65_536, welcome.maxMessageBytes)

            // Welcome is confirmed: rotate token and retire previous token.
            if let rotated = welcome.reconnectToken {
                reconnectToken = rotated
            }
            previousReconnectToken = nil

            if !welcome.resumed {
                attachedSessions.removeAll()
                for task in attachInFlight.values {
                    task.cancel()
                }
                attachInFlight.removeAll()
            }

            startReadLoop(ws: ws)
            startKeepaliveLoop(ws: ws)

            if welcome.resumed {
                broadcast(.resumed(clientId: welcome.clientId, apiRevision: welcome.apiRevision))
            } else {
                broadcast(.restarted(clientId: welcome.clientId, apiRevision: welcome.apiRevision))
            }

            return welcome
        } catch {
            // Keep `previousReconnectToken` intact as `reconnectToken` so retries within 55 s still resume.
            if let prev = previousReconnectToken {
                reconnectToken = prev
            }
            ws.abort(reason: error.localizedDescription)
            throw error
        }
    }

    private func awaitWelcome(on ws: RexWebSocket) async throws -> RexControlWelcome {
        var iterator = ws.events.makeAsyncIterator()

        let deadlineTask = Task {
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            ws.abort(reason: "hello handshake timed out")
        }
        defer { deadlineTask.cancel() }

        while let event = await iterator.next() {
            switch event {
            case .text(let data):
                ws.markInboundBytesDrained(data.count)
                let root = try RexWireJSON.decode(JSONValue.self, from: data)
                let typeName = root["type"]?.stringValue ?? ""

                if typeName == "welcome" {
                    let proto = root["protocol"]?.stringValue ?? ""
                    let limit =
                        root["limits"]?["max_message_bytes"]?.intValue
                        ?? RexWireModule.defaultMaxMessageBytes
                    guard let clientObj = root["client"]?.objectValue,
                        let id = clientObj["id"]?.stringValue,
                        !id.isEmpty
                    else {
                        throw RexWireError.invalidHandshake("welcome missing client.id")
                    }
                    let token = clientObj["reconnect_token"]?.stringValue
                    let resumed = clientObj["resumed"]?.boolValue ?? false
                    let apiRev =
                        root["api_revision"]?.uint64Value
                        ?? UInt64(RexWireModule.apiRevision)
                    let serverRev = root["api_server_revision"]?.uint64Value ?? apiRev

                    return RexControlWelcome(
                        protocolName: proto,
                        maxMessageBytes: limit,
                        clientId: id,
                        reconnectToken: token,
                        resumed: resumed,
                        apiRevision: apiRev,
                        apiServerRevision: serverRev
                    )
                }

                if typeName == "error" {
                    let message = root["message"]?.stringValue ?? "Rex handshake rejected"
                    let code = root["code"]?.stringValue ?? "handshake_rejected"
                    throw RexWireError.rpcFailed(code: code, message: message, status: nil)
                }

                throw RexWireError.invalidHandshake("Expected welcome frame, got '\(typeName)'")

            case .binary(let data):
                ws.markInboundBytesDrained(data.count)
                throw RexWireError.invalidHandshake(
                    "Unexpected binary frame during control handshake")

            case .pong:
                continue

            case .closed(let code, let reason, _):
                throw RexWireError.closed(code: code, reason: reason)
            }
        }

        throw RexWireError.closed(code: nil, reason: "Stream ended before welcome")
    }

    private func startReadLoop(ws: RexWebSocket) {
        readerTask = Task { [weak self] in
            for await event in ws.events {
                guard let self else { return }
                switch event {
                case .text(let data):
                    ws.markInboundBytesDrained(data.count)
                    await self.handleInboundText(data, from: ws)
                case .binary(let data):
                    ws.markInboundBytesDrained(data.count)
                case .pong:
                    break
                case .closed(let code, let reason, _):
                    let detail =
                        reason.isEmpty ? "closed (\(code.map(String.init) ?? "none"))" : reason
                    await self.handleSocketClosed(ws: ws, reason: detail)
                    return
                }
            }
            await self?.handleSocketClosed(ws: ws, reason: "eof")
        }
    }

    private func startKeepaliveLoop(ws: RexWebSocket) {
        let interval = keepaliveInterval
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, ws.isOpen else { return }
                do {
                    try await ws.sendPing()
                } catch {
                    await self?.handleSocketClosed(ws: ws, reason: "keepalive ping failed")
                    return
                }
            }
        }
    }

    /// Cleanly closes the control connection (`1000` by default) and stops auto-reconnect.
    public func close(code: UInt16 = 1000, reason: String = "shutdown") async {
        isStopped = true
        reconnectTask?.cancel()
        reconnectTask = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        readerTask?.cancel()
        readerTask = nil
        connectInFlight?.cancel()
        connectInFlight = nil

        let active = socket
        socket = nil
        attachedSessions.removeAll()
        rejectAllPending(RexWireError.closed(code: code, reason: reason))
        failAllWriteQueues(RexWireError.closed(code: code, reason: reason))

        if let active {
            await active.close(code: code, reason: reason)
        }
        broadcast(.disconnected(reason: reason))
    }

    /// Drops the socket abruptly without sending a close `1000` frame, preserving `reconnect_token`
    /// for resume within 55 seconds.
    public func dropForResume(reason: String = "transient drop") {
        guard let active = socket else { return }
        disconnectedAt = ContinuousClock.now
        active.abort(reason: reason)
    }

    private func usableReconnectToken() -> String? {
        guard let token = reconnectToken ?? previousReconnectToken else {
            return nil
        }
        if let droppedAt = disconnectedAt,
            droppedAt.duration(to: ContinuousClock.now) > resumeWindow
        {
            reconnectToken = nil
            previousReconnectToken = nil
            return nil
        }
        return token
    }

    private func handleSocketClosed(ws: RexWebSocket, reason: String) {
        guard socket === ws else { return }

        socket = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        readerTask?.cancel()
        readerTask = nil

        if disconnectedAt == nil {
            disconnectedAt = ContinuousClock.now
        }

        let err = RexWireError.closed(code: nil, reason: reason)
        rejectAllPending(err)
        failAllWriteQueues(err)
        broadcast(.disconnected(reason: reason))

        if !isStopped && autoReconnect {
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        guard !isStopped, reconnectTask == nil else { return }

        let shift = min(reconnectAttempt, 5)
        let baseMs = min(10_000, 250 * (1 << shift))
        reconnectAttempt += 1

        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(baseMs))
            guard let self, !Task.isCancelled else { return }
            await self.attemptScheduledReconnect()
        }
    }

    private func attemptScheduledReconnect() {
        reconnectTask = nil
        guard !isStopped else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.connect()
            } catch {
                await self.scheduleReconnectIfNeeded()
            }
        }
    }

    private func scheduleReconnectIfNeeded() {
        if !isStopped && autoReconnect && socket == nil {
            scheduleReconnect()
        }
    }

    // MARK: - Inbound Message Dispatch

    private func handleInboundText(_ data: Data, from ws: RexWebSocket) {
        guard socket === ws else { return }

        guard let root = try? RexWireJSON.decode(JSONValue.self, from: data) else {
            Self.logger.warning("Ignoring malformed JSON frame on rex.control.v1")
            return
        }

        let msgType = root["type"]?.stringValue ?? ""

        if msgType == "response" {
            guard let id = root["id"]?.stringValue,
                let entry = pendingRPCs.removeValue(forKey: id)
            else {
                return
            }
            entry.timeoutTask.cancel()

            if let errorObj = root["error"]?.objectValue {
                let code = errorObj["code"]?.stringValue ?? "internal"
                let message = errorObj["message"]?.stringValue ?? "Rex RPC \(entry.method) failed"
                let status = errorObj["status"]?.intValue
                entry.continuation.resume(
                    throwing: RexWireError.rpcFailed(code: code, message: message, status: status)
                )
                return
            }

            let seq = ControlSeq(root["seq"]?.uint64Value ?? 0)
            let payload = root["payload"] ?? .object([:])
            entry.continuation.resume(returning: RPCResult(seq: seq, payload: payload))
            return
        }

        if msgType == "event" {
            let seqRaw = root["seq"]?.uint64Value ?? 0
            if seqRaw > 0 {
                let expected = lastAppliedSeq.rawValue &+ 1
                if seqRaw > expected {
                    // Any seq gap is fatal on rex.control.v1 → abort and reconnect cleanly.
                    Self.logger.error(
                        "Control seq gap: expected \(expected), got \(seqRaw); reconnecting"
                    )
                    disconnectedAt = ContinuousClock.now
                    ws.abort(reason: "control seq gap \(expected) -> \(seqRaw)")
                    return
                }
                if seqRaw <= lastAppliedSeq.rawValue {
                    return
                }
                lastAppliedSeq = ControlSeq(seqRaw)
            }

            guard let outer = root["payload"]?.objectValue,
                let outerType = outer["type"]?.stringValue
            else {
                return
            }

            // Immediately answer unsupported app callbacks with `not_supported` via `client.reply`.
            if Self.unsupportedCallbackEvents.contains(outerType) {
                if let callId = outer["payload"]?["call_id"]?.stringValue, !callId.isEmpty {
                    Task { [weak self] in
                        try? await self?.clientReply(
                            callId: callId,
                            errorCode: "not_supported",
                            message:
                                "rex-cockpit direct terminal client does not handle \(outerType)"
                        )
                    }
                }
                return
            }

            if outerType == "session_destroyed" {
                if let sid = outer["payload"]?["session_id"]?.stringValue {
                    attachedSessions.remove(sid)
                    broadcast(.sessionDestroyed(sessionId: sid))
                }
                return
            }

            guard outerType == "session_event",
                let sessionPayload = outer["payload"]?.objectValue,
                let sessionId = sessionPayload["session_id"]?.stringValue,
                let innerEvent = sessionPayload["event"]?.objectValue,
                let innerType = innerEvent["type"]?.stringValue
            else {
                return
            }

            // Bridge owns the roster — explicitly ignore `session_view_changed`.
            if innerType == "session_view_changed" {
                return
            }

            let innerPayload = innerEvent["payload"]?.objectValue ?? [:]

            switch innerType {
            case "block_owner_changed":
                guard let blockId = innerPayload["block_id"]?.stringValue, !blockId.isEmpty else {
                    return
                }
                let owner = innerPayload["owner"]?.stringValue
                let previous = innerPayload["previous"]?.stringValue
                let reason = innerPayload["reason"]?.stringValue
                broadcast(
                    .blockOwnerChanged(
                        sessionId: sessionId,
                        blockId: blockId,
                        owner: owner,
                        previous: previous,
                        reason: reason
                    )
                )

            case "block_closed":
                if let blockId = innerPayload["block_id"]?.stringValue, !blockId.isEmpty {
                    broadcast(.blockClosed(sessionId: sessionId, blockId: blockId))
                }

            default:
                break
            }
        }
    }

    // MARK: - Scoped Terminal Driver RPCs (strictly ~10 RPCs)

    /// Lazily attaches to `sessionId` (single-flight; cached for the lifetime of the control session).
    public func ensureSessionAttached(_ sessionId: String) async throws {
        if attachedSessions.contains(sessionId) {
            return
        }
        if let inFlight = attachInFlight[sessionId] {
            return try await inFlight.value
        }

        let task = Task<Void, Error> {
            _ = try await self.sessionAttach(sessionId: sessionId)
        }
        attachInFlight[sessionId] = task

        do {
            try await task.value
            attachInFlight.removeValue(forKey: sessionId)
        } catch {
            attachInFlight.removeValue(forKey: sessionId)
            throw error
        }
    }

    @discardableResult
    public func sessionAttach(sessionId: String) async throws -> ControlSeq {
        let result = try await callRPC(
            method: "session.attach",
            payload: .object(["session_id": .string(sessionId)])
        )
        attachedSessions.insert(sessionId)
        return result.seq
    }

    public func describeBlock(sessionId: String, blockId: String) async throws
        -> RexBlockDescription
    {
        let result = try await callRPC(
            method: "session.describe_block",
            payload: .object([
                "session_id": .string(sessionId),
                "block_id": .string(blockId),
            ])
        )
        let blockObj = result.payload["block"]?.objectValue ?? result.payload.objectValue ?? [:]
        let refsRaw =
            blockObj["data_refs"]?.arrayValue
            ?? result.payload["data_refs"]?.arrayValue
            ?? []
        let refs: [RexBlockDescription.DataRef] = refsRaw.compactMap { item in
            guard let id = item["id"]?.stringValue ?? item["data_ref_id"]?.stringValue else {
                return nil
            }
            return RexBlockDescription.DataRef(
                id: id,
                subprotocol: item["subprotocol"]?.stringValue
            )
        }
        return RexBlockDescription(
            blockId: blockObj["block_id"]?.stringValue ?? blockId,
            flavor: blockObj["flavor"]?.stringValue,
            label: blockObj["label"]?.stringValue,
            owner: blockObj["owner"]?.stringValue,
            dataRefs: refs
        )
    }

    @discardableResult
    public func ownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs,
        mode: RexClaimMode
    ) async throws -> [String: String?] {
        let result = try await callRPC(
            method: "session.own_block",
            payload: .object([
                "session_id": .string(sessionId),
                "block_ids": .array(blockIds.array.map(JSONValue.string)),
                "mode": .string(mode.rawValue),
            ])
        )
        return parseOwnersResponse(result.payload)
    }

    @discardableResult
    public func disownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs
    ) async throws -> [String: String?] {
        let result = try await callRPC(
            method: "session.disown_block",
            payload: .object([
                "session_id": .string(sessionId),
                "block_ids": .array(blockIds.array.map(JSONValue.string)),
            ])
        )
        return parseOwnersResponse(result.payload)
    }

    /// Lists connected clients (`client.list`) so guest panes can name their owner.
    public func clientList() async throws -> [RexClientInfo] {
        let result = try await callRPC(method: "client.list", payload: .object([:]))
        let raw = result.payload["clients"]?.arrayValue ?? []
        return raw.compactMap { item in
            guard let clientId = item["client_id"]?.stringValue else {
                return nil
            }
            let info = item["info"]
            return RexClientInfo(
                clientId: clientId,
                name: info?["name"]?.stringValue,
                label: info?["label"]?.stringValue,
                platform: info?["platform"]?.stringValue
            )
        }
    }

    public func dataConnect(
        sessionId: String,
        blockId: String,
        dataRefId: String = RexWireModule.defaultDataRefId,
        subprotocol: String = RexWireModule.dataProtocol
    ) async throws -> RexDataTicket {
        let result = try await callRPC(
            method: "data.connect",
            payload: .object([
                "session_id": .string(sessionId),
                "block_id": .string(blockId),
                "data_ref_id": .string(dataRefId),
                "subprotocol": .string(subprotocol),
            ])
        )
        let encoded = try RexWireJSON.encodeData(result.payload)
        return try RexWireJSON.decode(RexDataTicket.self, from: encoded)
    }

    public func terminalResize(
        sessionId: String,
        blockId: String,
        grid: TerminalGrid
    ) async throws {
        guard grid.cols >= 1, grid.cols <= 65_535, grid.rows >= 1, grid.rows <= 65_535 else {
            throw RexWireError.invalidGrid(cols: grid.cols, rows: grid.rows)
        }

        var args: [String: JSONValue] = [
            "columns": .int(Int64(grid.cols)),
            "rows": .int(Int64(grid.rows)),
        ]
        // P6/P7 rule: send both pixel dims together or omit both.
        if grid.cellWidthPx > 0 && grid.cellHeightPx > 0 {
            args["cell_width_px"] = .int(Int64(grid.cellWidthPx))
            args["cell_height_px"] = .int(Int64(grid.cellHeightPx))
        }

        _ = try await callTerminalMethod(
            "resize",
            sessionId: sessionId,
            blockId: blockId,
            args: .object(args)
        )
    }

    /// Writes UTF-8 terminal bytes via `com.superlogical.terminal.write` (`{ data }` ONLY, no `encoding`).
    ///
    /// Serializes per block with coalescing while a write RPC is in flight and caps each raw chunk at
    /// `<= 128 KiB` (plus serialized JSON UTF-8 byte verification against `maxMessageBytes`).
    @discardableResult
    public func terminalWrite(
        sessionId: String,
        blockId: String,
        data: Data
    ) async throws -> Int {
        guard !data.isEmpty else { return 0 }

        return try await withCheckedThrowingContinuation { continuation in
            var queue = writeQueues[blockId] ?? WriteQueueState(sessionId: sessionId)
            queue.buffered.append(data)
            queue.waiters.append(continuation)
            let shouldStart = !queue.isDraining
            if shouldStart {
                queue.isDraining = true
            }
            writeQueues[blockId] = queue

            if shouldStart {
                Task { [weak self] in
                    await self?.drainWriteQueue(blockId: blockId)
                }
            }
        }
    }

    @discardableResult
    public func terminalWrite(
        sessionId: String,
        blockId: String,
        text: String
    ) async throws -> Int {
        try await terminalWrite(sessionId: sessionId, blockId: blockId, data: Data(text.utf8))
    }

    public func terminalFormat(
        sessionId: String,
        blockId: String,
        args: TerminalFormatArgs = TerminalFormatArgs()
    ) async throws -> TerminalFormatResult {
        let argsData = try RexWireJSON.encodeData(args)
        let argsValue = try RexWireJSON.decode(JSONValue.self, from: argsData)
        let result = try await callTerminalMethod(
            "format",
            sessionId: sessionId,
            blockId: blockId,
            args: argsValue
        )
        let payloadData = try RexWireJSON.encodeData(result.payload)
        return try RexWireJSON.decode(TerminalFormatResult.self, from: payloadData)
    }

    /// Calls `com.superlogical.terminal.format` (P5 schema), halving `max_bytes` on `too_large`.
    public func terminalFormatWithRetry(
        sessionId: String,
        blockId: String,
        initialMaxBytes: Int = RexWireModule.defaultFormatMaxBytes
    ) async throws -> TerminalFormatResult {
        var currentMax = min(RexWireModule.defaultFormatMaxBytes, max(1, initialMaxBytes))

        while true {
            do {
                return try await terminalFormat(
                    sessionId: sessionId,
                    blockId: blockId,
                    args: TerminalFormatArgs(maxBytes: currentMax)
                )
            } catch let error as RexWireError {
                if case .rpcFailed(let code, _, _) = error,
                    code == "too_large",
                    let next = TerminalFormatArgs.nextHalvedMaxBytes(from: currentMax)
                {
                    currentMax = next
                    continue
                }
                throw error
            }
        }
    }

    public func terminalModes(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalModesSnapshot {
        let result = try await callTerminalMethod(
            "modes",
            sessionId: sessionId,
            blockId: blockId,
            args: .object([:])
        )
        let payloadData = try RexWireJSON.encodeData(result.payload)
        return try RexWireJSON.decode(TerminalModesSnapshot.self, from: payloadData)
    }

    public func terminalSize(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalSizeResult {
        let result = try await callTerminalMethod(
            "size",
            sessionId: sessionId,
            blockId: blockId,
            args: .object([:])
        )
        let columns = result.payload["columns"]?.intValue ?? 80
        let rows = result.payload["rows"]?.intValue ?? 24
        let cellW = result.payload["cell_width_px"]?.intValue ?? 0
        let cellH = result.payload["cell_height_px"]?.intValue ?? 0
        let owner = result.payload["owner"]?.stringValue

        let desiredRaw = result.payload["desired"]?.arrayValue ?? []
        let desired: [TerminalSizeResult.DesiredSize] = desiredRaw.compactMap { item in
            guard
                let cid = item["client_id"]?.stringValue,
                let c = item["columns"]?.intValue,
                let r = item["rows"]?.intValue
            else {
                return nil
            }
            let updatedAt = item["updated_at"]?.stringValue.flatMap(Self.parseISO8601)
            return TerminalSizeResult.DesiredSize(
                clientId: cid,
                columns: c,
                rows: r,
                updatedAt: updatedAt
            )
        }

        return TerminalSizeResult(
            columns: columns,
            rows: rows,
            cellWidthPx: cellW,
            cellHeightPx: cellH,
            owner: owner,
            desired: desired
        )
    }

    public func clientReply(
        callId: String,
        errorCode: String,
        message: String
    ) async throws {
        // Replies intentionally bypass the ordered lane per rev-37 specification.
        _ = try await sendRawRPC(
            method: "client.reply",
            payload: .object([
                "call_id": .string(callId),
                "error": .object([
                    "code": .string(errorCode),
                    "message": .string(message),
                ]),
            ])
        )
    }

    // MARK: - Write Queue Coalescing & UTF-8 Safe Chunking

    private func drainWriteQueue(blockId: String) async {
        while true {
            guard var state = writeQueues[blockId] else { return }
            if state.buffered.isEmpty {
                let waiters = state.waiters
                let written = state.totalWritten
                writeQueues.removeValue(forKey: blockId)
                for waiter in waiters {
                    waiter.resume(returning: written)
                }
                return
            }

            let sessionId = state.sessionId
            let batchWaiters = state.waiters
            state.waiters.removeAll(keepingCapacity: true)

            let chunk = Self.takeUTF8SafePrefix(
                from: &state.buffered,
                maxRawBytes: maxRawWriteChunkBytes
            )
            writeQueues[blockId] = state

            do {
                let written = try await writeChunkFittingFrameLimit(
                    sessionId: sessionId,
                    blockId: blockId,
                    chunk: chunk
                )
                if var updated = writeQueues[blockId] {
                    updated.totalWritten += written
                    if updated.buffered.isEmpty {
                        let moreWaiters = updated.waiters
                        let total = updated.totalWritten
                        writeQueues.removeValue(forKey: blockId)
                        for waiter in batchWaiters { waiter.resume(returning: total) }
                        for waiter in moreWaiters { waiter.resume(returning: total) }
                        return
                    }
                    // Remaining buffered bytes existed before these waiters finished; resolve once empty.
                    updated.waiters.insert(contentsOf: batchWaiters, at: 0)
                    writeQueues[blockId] = updated
                } else {
                    for waiter in batchWaiters { waiter.resume(returning: written) }
                    return
                }
            } catch {
                let remainingWaiters = writeQueues.removeValue(forKey: blockId)?.waiters ?? []
                for waiter in batchWaiters { waiter.resume(throwing: error) }
                for waiter in remainingWaiters { waiter.resume(throwing: error) }
                return
            }
        }
    }

    private func writeChunkFittingFrameLimit(
        sessionId: String,
        blockId: String,
        chunk: Data
    ) async throws -> Int {
        var remaining = chunk
        var total = 0
        var targetBytes = remaining.count

        while !remaining.isEmpty {
            var slice = remaining
            let piece = Self.takeUTF8SafePrefix(from: &slice, maxRawBytes: targetBytes)
            let text = String(decoding: piece, as: UTF8.self)
            // P7: `terminal.write` takes `{ data }` ONLY — never send `encoding`.
            let payload: JSONValue = .object([
                "session_id": .string(sessionId),
                "block_id": .string(blockId),
                "args": .object(["data": .string(text)]),
            ])

            do {
                let res = try await sendRawRPC(
                    method: "com.superlogical.terminal.write",
                    payload: payload
                )
                total += res.payload["bytes_written"]?.intValue ?? piece.count
                remaining = slice
                targetBytes = remaining.count
            } catch RexWireError.messageTooLarge where targetBytes > 1_024 {
                targetBytes = max(1_024, targetBytes / 2)
            }
        }
        return total
    }

    static func takeUTF8SafePrefix(from buffer: inout Data, maxRawBytes: Int) -> Data {
        guard buffer.count > maxRawBytes else {
            let all = buffer
            buffer.removeAll(keepingCapacity: true)
            return all
        }

        let limit = max(1, maxRawBytes)
        var split = limit
        let start = buffer.startIndex

        // Never split in the middle of a multi-byte UTF-8 sequence when possible.
        var backed = 0
        while split > 1 && backed < 3 && (buffer[start + split] & 0xC0) == 0x80 {
            split -= 1
            backed += 1
        }

        let head = Data(buffer[start..<(start + split)])
        buffer = Data(buffer[(start + split)..<buffer.endIndex])
        return head
    }

    // MARK: - Low-Level RPC Transport

    private func callTerminalMethod(
        _ suffix: String,
        sessionId: String,
        blockId: String,
        args: JSONValue
    ) async throws -> RPCResult {
        try await callRPC(
            method: "com.superlogical.terminal.\(suffix)",
            payload: .object([
                "session_id": .string(sessionId),
                "block_id": .string(blockId),
                "args": args,
            ])
        )
    }

    private func callRPC(method: String, payload: JSONValue) async throws -> RPCResult {
        guard Self.orderedMethods.contains(method) else {
            return try await sendRawRPC(method: method, payload: payload)
        }

        let previous = sequentialTail
        let task = Task<RPCResult, Error> {
            await previous?.value
            return try await self.sendRawRPC(method: method, payload: payload)
        }
        sequentialTail = Task<Void, Never> {
            _ = try? await task.value
        }
        return try await task.value
    }

    /// Encodes an RPC request envelope and enforces the **JSON-escaped** UTF-8 wire byte limit.
    public static func encodeCheckedRPCFrame(
        id: String,
        method: String,
        payload: JSONValue,
        maxMessageBytes: Int
    ) throws -> Data {
        struct RequestEnvelope: Encodable {
            let type = "request"
            let id: String
            let method: String
            let payload: JSONValue
        }

        return try RexWireJSON.encodeCheckedText(
            RequestEnvelope(id: id, method: method, payload: payload),
            maxBytes: maxMessageBytes
        )
    }

    private func sendRawRPC(method: String, payload: JSONValue) async throws -> RPCResult {
        guard let ws = socket, ws.isOpen else {
            throw RexWireError.notConnected("Control socket is not connected")
        }

        let id = allocateRPCId()
        let frameData = try Self.encodeCheckedRPCFrame(
            id: id,
            method: method,
            payload: payload,
            maxMessageBytes: maxMessageBytes
        )

        let timeout = rpcTimeout
        return try await withCheckedThrowingContinuation { continuation in
            let timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return
                }
                await self?.expireRPC(id: id, method: method)
            }

            pendingRPCs[id] = PendingRPC(
                method: method,
                continuation: continuation,
                timeoutTask: timeoutTask
            )

            Task { [weak self] in
                do {
                    try await ws.sendText(frameData)
                } catch {
                    await self?.failRPC(id: id, error: error)
                }
            }
        }
    }

    private func allocateRPCId() -> String {
        while true {
            let candidate = String(nextRpcId)
            nextRpcId &+= 1
            if nextRpcId == 0 {
                nextRpcId = 1
            }
            if pendingRPCs[candidate] == nil {
                return candidate
            }
        }
    }

    private func expireRPC(id: String, method: String) {
        guard let entry = pendingRPCs.removeValue(forKey: id) else { return }
        entry.continuation.resume(throwing: RexWireError.timedOut("RPC \(method) timed out"))
    }

    private func failRPC(id: String, error: Error) {
        guard let entry = pendingRPCs.removeValue(forKey: id) else { return }
        entry.timeoutTask.cancel()
        entry.continuation.resume(throwing: error)
    }

    private func rejectAllPending(_ error: Error) {
        let entries = pendingRPCs
        pendingRPCs.removeAll()
        for entry in entries.values {
            entry.timeoutTask.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    private func failAllWriteQueues(_ error: Error) {
        let queues = writeQueues
        writeQueues.removeAll()
        for state in queues.values {
            for waiter in state.waiters {
                waiter.resume(throwing: error)
            }
        }
    }

    private func parseOwnersResponse(_ payload: JSONValue) -> [String: String?] {
        var owners: [String: String?] = [:]
        guard let blocks = payload["blocks"]?.arrayValue else { return owners }
        for item in blocks {
            guard let id = item["block_id"]?.stringValue else { continue }
            owners[id] = item["owner"]?.stringValue
        }
        return owners
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }
}
