import CryptoKit
import Foundation
import Network
import os

/// Inbound events emitted by `RexWebSocket` on its decoupled read loop.
public enum RexWebSocketEvent: Sendable {
    case text(Data)
    case binary(Data)
    case pong(Data)
    case closed(code: UInt16?, reason: String, clean: Bool)
}

/// Uncompressed RFC 6455 client WebSocket over `NWConnection(to: .unix(path:), using: .tcp)`.
///
/// Design guarantees:
/// - Offers NO `Sec-WebSocket-Extensions` header, so server frames (including `<512 B` `hello`)
///   are strictly uncompressed.
/// - Socket read loop runs on a dedicated serial `DispatchQueue` and **never** awaits UI rendering,
///   preventing backpressure stalls against Rex Server's 1 MiB per-client limit.
/// - Tracks approximate queued inbound payload bytes via `pendingInboundBytes` so `RexDataStream`
///   can shed epochs past 8 MiB without pausing socket reads.
/// - Replies to server `ping` frames immediately with a masked `pong` directly on the I/O queue.
public final class RexWebSocket: @unchecked Sendable {
    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    private static let maxHandshakeHeaderBytes = 16_384
    private static let readChunkSize = 65_536

    public let negotiatedProtocol: String?
    public let events: AsyncStream<RexWebSocketEvent>

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let continuation: AsyncStream<RexWebSocketEvent>.Continuation
    private let stateLock = OSAllocatedUnfairLock(initialState: SocketState())
    private var codec: WSFrameCodec

    private struct SocketState: Sendable {
        var isClosed = false
        var closeSent = false
        var closeReceived = false
        var closeCode: UInt16?
        var closeReason = ""
        var pendingInboundBytes = 0
        var lastInboundBinaryAt: ContinuousClock.Instant?
    }

    public var isOpen: Bool {
        stateLock.withLock { !$0.isClosed && !$0.closeSent }
    }

    /// Approximate unread payload bytes currently buffered in `events`.
    public var pendingInboundBytes: Int {
        stateLock.withLock { $0.pendingInboundBytes }
    }

    /// Timestamp when the most recent binary message was decoded on the socket I/O queue.
    public var lastInboundBinaryAt: ContinuousClock.Instant? {
        stateLock.withLock { $0.lastInboundBinaryAt }
    }

    /// Marks `count` inbound bytes as drained by the consumer.
    public func markInboundBytesDrained(_ count: Int) {
        guard count > 0 else { return }
        stateLock.withLock { state in
            state.pendingInboundBytes = max(0, state.pendingInboundBytes - count)
        }
    }

    private init(
        connection: NWConnection,
        queue: DispatchQueue,
        negotiatedProtocol: String?,
        leftover: Data,
        maxMessageBytes: Int
    ) {
        self.connection = connection
        self.queue = queue
        self.negotiatedProtocol = negotiatedProtocol
        self.codec = WSFrameCodec(maxMessageBytes: maxMessageBytes)

        var streamContinuation: AsyncStream<RexWebSocketEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { continuation in
            streamContinuation = continuation
        }
        self.continuation = streamContinuation

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let error):
                self.finish(code: nil, reason: error.localizedDescription, clean: false)
            case .cancelled:
                self.finish(code: nil, reason: "cancelled", clean: false)
            default:
                break
            }
        }

        queue.async { [weak self] in
            guard let self else { return }
            if !leftover.isEmpty {
                self.processIncoming(leftover)
            }
            self.scheduleNextReceive()
        }
    }

    /// Opens an RFC 6455 WebSocket connection over a Unix domain socket.
    public static func connect(
        unixPath: String,
        path: String,
        subprotocol: String,
        maxMessageBytes: Int = WSFrameCodec.defaultMaxMessageBytes,
        timeout: Duration = .seconds(5)
    ) async throws -> RexWebSocket {
        let keyData = try WSFrameCodec.generateRandomBytes(count: 16)
        let key = keyData.base64EncodedString()
        let expectedAccept = computeAcceptKey(for: key)

        let queue = DispatchQueue(
            label: "dev.nathan.rex.wire.ws.\(UUID().uuidString.prefix(8))",
            qos: .userInitiated
        )
        let endpoint = NWEndpoint.unix(path: unixPath)
        let parameters = NWParameters.tcp
        let connection = NWConnection(to: endpoint, using: parameters)

        let requestText = [
            "GET \(path) HTTP/1.1",
            "Host: localhost",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(key)",
            "Sec-WebSocket-Version: 13",
            "Sec-WebSocket-Protocol: \(subprotocol)",
            "",
            "",
        ].joined(separator: "\r\n")
        let requestData = Data(requestText.utf8)

        let timeoutNanos = max(
            1_000_000,
            Int64(timeout.components.seconds) * 1_000_000_000
                + timeout.components.attoseconds / 1_000_000_000
        )

        return try await withCheckedThrowingContinuation { continuation in
            let runner = UpgradeHandshake(
                connection: connection,
                queue: queue,
                requestData: requestData,
                expectedAccept: expectedAccept,
                subprotocol: subprotocol,
                path: path,
                maxMessageBytes: maxMessageBytes,
                timeoutNanos: timeoutNanos,
                continuation: continuation
            )
            runner.start()
        }
    }

    private final class UpgradeHandshake: @unchecked Sendable {
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let requestData: Data
        private let expectedAccept: String
        private let subprotocol: String
        private let path: String
        private let maxMessageBytes: Int
        private let timeoutNanos: Int64
        private let continuation: CheckedContinuation<RexWebSocket, Error>
        private let timer: DispatchSourceTimer

        private var settled = false
        private var headerBuffer = Data()

        init(
            connection: NWConnection,
            queue: DispatchQueue,
            requestData: Data,
            expectedAccept: String,
            subprotocol: String,
            path: String,
            maxMessageBytes: Int,
            timeoutNanos: Int64,
            continuation: CheckedContinuation<RexWebSocket, Error>
        ) {
            self.connection = connection
            self.queue = queue
            self.requestData = requestData
            self.expectedAccept = expectedAccept
            self.subprotocol = subprotocol
            self.path = path
            self.maxMessageBytes = maxMessageBytes
            self.timeoutNanos = timeoutNanos
            self.continuation = continuation
            self.timer = DispatchSource.makeTimerSource(queue: queue)
        }

        func start() {
            timer.schedule(deadline: .now() + .nanoseconds(Int(min(timeoutNanos, Int64(Int.max)))))
            timer.setEventHandler { [self] in
                fail(RexWireError.timedOut("WebSocket upgrade timed out for \(path)"))
            }
            timer.resume()

            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    connection.send(
                        content: requestData,
                        completion: .contentProcessed { [self] sendError in
                            if let sendError {
                                fail(RexWireError.notConnected(sendError.localizedDescription))
                                return
                            }
                            readNext()
                        }
                    )
                case .waiting(let error):
                    fail(RexWireError.notConnected(error.localizedDescription))
                case .failed(let error):
                    fail(RexWireError.notConnected(error.localizedDescription))
                case .cancelled:
                    fail(RexWireError.notConnected("Connection cancelled during handshake"))
                default:
                    break
                }
            }

            connection.start(queue: queue)
        }

        private func readNext() {
            guard !settled else { return }
            connection.receive(
                minimumIncompleteLength: 1,
                maximumLength: 4_096
            ) { [self] content, _, isComplete, error in
                guard !settled else { return }

                if let content, !content.isEmpty {
                    headerBuffer.append(content)
                    if let boundary = headerBuffer.range(of: Data("\r\n\r\n".utf8)) {
                        let headerSlice = headerBuffer[
                            headerBuffer.startIndex..<boundary.lowerBound]
                        let leftover = Data(
                            headerBuffer[boundary.upperBound..<headerBuffer.endIndex])
                        do {
                            let negotiated = try RexWebSocket.validateUpgradeResponse(
                                headerData: Data(headerSlice),
                                expectedAccept: expectedAccept,
                                requestedProtocol: subprotocol
                            )
                            succeed(protocolName: negotiated, leftover: leftover)
                        } catch {
                            fail(error)
                        }
                        return
                    }
                    if headerBuffer.count > RexWebSocket.maxHandshakeHeaderBytes {
                        fail(
                            RexWireError.invalidHandshake(
                                "Upgrade response headers exceed 16 KiB"
                            )
                        )
                        return
                    }
                }

                if let error {
                    fail(RexWireError.notConnected(error.localizedDescription))
                    return
                }

                if isComplete {
                    fail(RexWireError.invalidHandshake("EOF before HTTP 101 upgrade completed"))
                    return
                }

                readNext()
            }
        }

        private func fail(_ error: Error) {
            guard !settled else { return }
            settled = true
            timer.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            continuation.resume(throwing: error)
        }

        private func succeed(protocolName: String?, leftover: Data) {
            guard !settled else { return }
            settled = true
            timer.cancel()
            let socket = RexWebSocket(
                connection: connection,
                queue: queue,
                negotiatedProtocol: protocolName,
                leftover: leftover,
                maxMessageBytes: maxMessageBytes
            )
            continuation.resume(returning: socket)
        }
    }

    // MARK: - Outbound Operations

    public func sendText(_ utf8Data: Data) async throws {
        let frame = try WSFrameCodec.encodeText(utf8Data)
        try await sendRawFrame(frame)
    }

    public func sendText(_ string: String) async throws {
        try await sendText(Data(string.utf8))
    }

    public func sendBinary(_ data: Data) async throws {
        let frame = try WSFrameCodec.encodeBinary(data)
        try await sendRawFrame(frame)
    }

    public func sendPing(_ payload: Data = Data()) async throws {
        let frame = try WSFrameCodec.encodePing(payload)
        try await sendRawFrame(frame)
    }

    /// Sends a masked RFC 6455 close frame (e.g. `1000` explicit close, `1001` transient drop)
    /// and waits for transmission before cancelling the underlying connection.
    public func close(code: UInt16 = 1000, reason: String = "") async {
        let shouldSend = stateLock.withLock { state -> Bool in
            if state.isClosed || state.closeSent {
                return false
            }
            state.closeSent = true
            state.closeCode = state.closeCode ?? code
            if state.closeReason.isEmpty {
                state.closeReason = reason
            }
            return true
        }

        if shouldSend, let frame = try? WSFrameCodec.encodeClose(code: code, reason: reason) {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let timer = DispatchSource.makeTimerSource(queue: queue)

                let complete: @Sendable () -> Void = {
                    let first = resumed.withLock { flag in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    guard first else { return }
                    timer.cancel()
                    done.resume()
                }

                timer.schedule(deadline: .now() + .milliseconds(300))
                timer.setEventHandler { complete() }
                timer.resume()

                connection.send(
                    content: frame,
                    completion: .contentProcessed { _ in
                        complete()
                    }
                )
            }
        }

        finish(code: code, reason: reason, clean: true)
    }

    /// Immediately destroys the underlying Unix socket without sending a close frame.
    /// Used for protocol error teardown and simulating abrupt drops in RESUME tests.
    public func abort(reason: String = "aborted") {
        finish(code: nil, reason: reason, clean: false)
    }

    private func sendRawFrame(_ frame: Data) async throws {
        guard isOpen else {
            throw RexWireError.closed(code: nil, reason: "WebSocket is closed")
        }

        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(
                content: frame,
                completion: .contentProcessed { error in
                    if let error {
                        done.resume(
                            throwing: RexWireError.closed(
                                code: nil, reason: error.localizedDescription))
                    } else {
                        done.resume()
                    }
                }
            )
        }
    }

    // MARK: - Dedicated Serial Read Loop (runs strictly on `queue`)

    private func scheduleNextReceive() {
        let closed = stateLock.withLock { $0.isClosed }
        guard !closed else { return }

        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: Self.readChunkSize
        ) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let content, !content.isEmpty {
                self.processIncoming(content)
            }

            if let error {
                self.finish(code: nil, reason: error.localizedDescription, clean: false)
                return
            }

            if isComplete {
                let (code, reason, clean) = self.stateLock.withLock { state in
                    (state.closeCode, state.closeReason, state.closeReceived && state.closeSent)
                }
                self.finish(code: code, reason: reason.isEmpty ? "eof" : reason, clean: clean)
                return
            }

            self.scheduleNextReceive()
        }
    }

    private func processIncoming(_ chunk: Data) {
        let closed = stateLock.withLock { $0.isClosed }
        guard !closed else { return }

        do {
            let messages = try codec.decode(chunk)
            for message in messages {
                switch message {
                case .text(let data):
                    stateLock.withLock { $0.pendingInboundBytes += data.count }
                    continuation.yield(.text(data))

                case .binary(let data):
                    let receivedAt = ContinuousClock.now
                    stateLock.withLock { state in
                        state.pendingInboundBytes += data.count
                        state.lastInboundBinaryAt = receivedAt
                    }
                    continuation.yield(.binary(data))

                case .ping(let payload):
                    // Immediate RFC 6455 pong directly on the I/O queue (never waits on UI/actors).
                    if let pong = try? WSFrameCodec.encodePong(payload) {
                        connection.send(content: pong, completion: .contentProcessed { _ in })
                    }

                case .pong(let payload):
                    continuation.yield(.pong(payload))

                case .close(let code, let reason):
                    let shouldEchoClose = stateLock.withLock { state -> Bool in
                        state.closeReceived = true
                        state.closeCode = code
                        state.closeReason = reason
                        if state.closeSent {
                            return false
                        }
                        state.closeSent = true
                        return true
                    }

                    if shouldEchoClose, let reply = try? WSFrameCodec.encodeClose(code: code) {
                        connection.send(
                            content: reply,
                            completion: .contentProcessed { [weak self] _ in
                                self?.finish(code: code, reason: reason, clean: true)
                            }
                        )
                    } else {
                        finish(code: code, reason: reason, clean: true)
                    }
                    return
                }
            }
        } catch let frameError as WSFrameError {
            let closeCode: UInt16
            if case .messageTooLarge = frameError {
                closeCode = 1009
            } else {
                closeCode = 1002
            }
            if let frame = try? WSFrameCodec.encodeClose(code: closeCode) {
                connection.send(content: frame, completion: .contentProcessed { _ in })
            }
            finish(code: closeCode, reason: "\(frameError)", clean: false)
        } catch {
            finish(code: 1002, reason: error.localizedDescription, clean: false)
        }
    }

    private func finish(code: UInt16?, reason: String, clean: Bool) {
        let resolved: (code: UInt16?, reason: String, clean: Bool)? = stateLock.withLock { state in
            if state.isClosed {
                return nil
            }
            state.isClosed = true
            let finalCode = state.closeCode ?? code
            let finalReason = state.closeReason.isEmpty ? reason : state.closeReason
            let finalClean = clean || (state.closeReceived && state.closeSent)
            return (finalCode, finalReason, finalClean)
        }

        guard let resolved else { return }

        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.yield(
            .closed(code: resolved.code, reason: resolved.reason, clean: resolved.clean))
        continuation.finish()
    }

    // MARK: - HTTP Upgrade Helpers

    static func computeAcceptKey(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + wsGUID).utf8))
        return Data(digest).base64EncodedString()
    }

    static func validateUpgradeResponse(
        headerData: Data,
        expectedAccept: String,
        requestedProtocol: String
    ) throws -> String? {
        guard let text = String(data: headerData, encoding: .isoLatin1) else {
            throw RexWireError.invalidHandshake("Non-Latin1 HTTP upgrade response")
        }

        let lines = text.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw RexWireError.invalidHandshake("Empty HTTP upgrade response")
        }

        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard
            statusParts.count >= 2,
            statusParts[0].hasPrefix("HTTP/1."),
            statusParts[1] == "101"
        else {
            throw RexWireError.invalidHandshake("Expected HTTP 101, got '\(statusLine)'")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        guard headers["upgrade"]?.lowercased() == "websocket" else {
            throw RexWireError.invalidHandshake("Missing or invalid Upgrade header")
        }

        guard let conn = headers["connection"]?.lowercased(), conn.contains("upgrade") else {
            throw RexWireError.invalidHandshake("Missing or invalid Connection header")
        }

        guard headers["sec-websocket-accept"] == expectedAccept else {
            throw RexWireError.invalidHandshake("Sec-WebSocket-Accept mismatch")
        }

        if let negotiated = headers["sec-websocket-protocol"], negotiated != requestedProtocol {
            throw RexWireError.unexpectedProtocol(expected: requestedProtocol, actual: negotiated)
        }

        return headers["sec-websocket-protocol"]
    }
}
