import Foundation

public typealias BinaryStreamHandler = @Sendable (Data) -> Void
public typealias TerminalControlEventHandler = @Sendable (RexTransportEvent) -> Void

public enum ConnectionHealth: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(rttMs: Int?)
    case reconnecting(attempt: Int)
    case authDenied(code: String, message: String)
    case unreachable(message: String)
}

public enum RexTransportEvent: Sendable {
    case connectionChanged(ConnectionHealth)
    case snapshot(StateSnapshot)
    case blockUpsert(
        revision: UInt64,
        block: BlockSummary,
        attentionCount: Int,
        counts: StateCounts
    )
    case blockRemoved(
        revision: UInt64,
        blockId: String,
        sessionId: String,
        windowId: String,
        attentionCount: Int,
        counts: StateCounts
    )
    case sessionsChanged(revision: UInt64, sessions: [SessionGroup])
    case metaUpdated(revision: UInt64, blockId: String, meta: BlockMeta)
    case terminalReady(
        blockId: String,
        streamId: UInt8,
        cols: Int,
        rows: Int,
        mode2004: Bool,
        altScreen: Bool,
        ownerClientId: String?,
        reset: Bool,
        historyLines: Int? = nil,
        hasMoreHistory: Bool? = nil
    )
    case terminalData(blockId: String, streamId: UInt8, payload: Data)
    case terminalMeta(
        blockId: String,
        streamId: UInt8,
        cols: Int?,
        rows: Int?,
        mode2004: Bool?,
        altScreen: Bool?,
        ownerClientId: String?,
        exitCode: Int?
    )
    case terminalClosed(blockId: String, streamId: UInt8, reason: String?)
    case terminalError(blockId: String, streamId: UInt8, message: String)
    case focusChanged(ActiveFocusState)
    case transcriptAppend(blockId: String, turns: [TranscriptTurn])
    case transcriptUpdate(blockId: String, turn: TranscriptTurn)
    case voicePlace(VoicePlaceState)
    case voiceCaption(VoiceCaptionSegment)
    case voiceWarning(VoiceWarning)
    case protocolError(code: String, message: String)
}

public protocol RexTransport: Sendable {
    var mode: TransportMode { get }
    var displayEndpoint: String { get }
    var events: AsyncStream<RexTransportEvent> { get }

    func connect() async
    func disconnect() async
    func handleForegroundWake() async

    func fetchHealth() async throws -> HealthResponse
    func fetchState() async throws -> StateSnapshot
    func fetchFocus() async throws -> ActiveFocusState?
    func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse
    func updateBlockMeta(
        blockId: String,
        pinned: Bool?,
        muted: Bool?,
        unread: Bool?
    ) async throws -> MetaUpdateResponse

    func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse
    func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws -> ScreenResponse

    func sendMessage(blockId: String, request: SendRequest) async throws -> SendResponse
    func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws -> KeyResponse
    func answerPrompt(
        blockId: String,
        request: PromptAnswerRequest
    ) async throws -> PromptAnswerResponse

    func ownBlock(
        blockId: String,
        take: Bool,
        cols: Int?,
        rows: Int?
    ) async throws -> OwnBlockResponse
    func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse

    func fetchDiff(blockId: String) async throws -> DiffResponse
    func focusOnMac(blockId: String) async throws -> FocusMacResponse
    func fetchActions(query: String) async throws -> ActionsResponse
    func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse

    func createSession(label: String?, cwd: String?, preset: AgentKind) async throws
        -> WorkspaceCreateResponse
    func createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind,
        backend: String?,
        machine: String?
    ) async throws -> WorkspaceCreateResponse
    func createWindow(sessionId: String, label: String?, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    func splitBlock(blockId: String, direction: String, cwd: String?, preset: AgentKind)
        async throws -> WorkspaceCreateResponse
    func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse

    func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse

    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?
    ) async
    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?,
        history: Int?
    ) async
    func unsubscribeTerminal(blockId: String, streamId: UInt8) async
    func sendTerminalRawInput(blockId: String, data: String) async
    func sendTerminalRawInput(blockId: String, data: String?, bytesB64: String?) async
    func registerBinaryStreamHandler(_ handler: @escaping BinaryStreamHandler, for streamId: UInt8)
        async
    func unregisterBinaryStreamHandler(for streamId: UInt8) async
    func setTerminalControlHandler(_ handler: TerminalControlEventHandler?) async
    func sendSubscribeFocus(backends: [String]) async
    func sendUnsubscribeFocus() async

    func subscribeTranscript(blockId: String) async
    func unsubscribeTranscript(blockId: String) async
    func subscribeVoice() async
    func unsubscribeVoice() async

    /// Copies a local file next to the block's terminal; see `BlockFileUploadRequest`.
    func uploadBlockFile(
        blockId: String,
        fileURL: URL,
        fileName: String,
        contentType: String,
        progress: @escaping BlockFileUploader.ProgressHandler
    ) async throws -> BlockFileUploadResponse
}

extension RexTransport {
    public func fetchFocus() async throws -> ActiveFocusState? {
        nil
    }

    public func createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind,
        backend: String?,
        machine: String?
    ) async throws -> WorkspaceCreateResponse {
        try await createSession(label: label, cwd: cwd, preset: preset)
    }

    public func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?,
        history: Int?
    ) async {
        await subscribeTerminal(
            blockId: blockId,
            streamId: streamId,
            fitMode: fitMode,
            cols: cols,
            rows: rows
        )
    }

    public func sendTerminalRawInput(blockId: String, data: String?, bytesB64: String?) async {
        if let data {
            await sendTerminalRawInput(blockId: blockId, data: data)
        }
    }

    public func registerBinaryStreamHandler(
        _ handler: @escaping BinaryStreamHandler,
        for streamId: UInt8
    ) async {}

    public func unregisterBinaryStreamHandler(for streamId: UInt8) async {}

    public func setTerminalControlHandler(_ handler: TerminalControlEventHandler?) async {}

    public func sendSubscribeFocus(backends: [String]) async {}

    public func sendUnsubscribeFocus() async {}

    public func uploadBlockFile(
        blockId: String,
        fileURL: URL,
        fileName: String,
        contentType: String,
        progress: @escaping BlockFileUploader.ProgressHandler
    ) async throws -> BlockFileUploadResponse {
        throw RexAPIError(
            statusCode: 0,
            code: "unsupported",
            message: "This connection cannot upload files.",
            retryable: false,
            draftPreview: nil
        )
    }
}

public enum TransportURLHelper {
    public static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/:?#[]@!$&'()*+,;=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    public static func normalizedBaseURL(_ raw: String) -> URL {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if !trimmed.hasPrefix("http://") && !trimmed.hasPrefix("https://") {
            trimmed = "http://" + trimmed
        }
        return URL(string: trimmed) ?? URL(string: "http://127.0.0.1:7460")!
    }

    /// `host:port` for messages about a base URL. A wrong port is a common reason a bridge
    /// cannot be reached, so an error that names only the host hides the thing to check.
    public static func hostAndPort(of base: URL) -> String {
        guard let host = base.host else {
            return base.absoluteString
        }
        guard let port = base.port else {
            return host
        }
        return "\(host):\(port)"
    }

    public static func webSocketURL(fromBase base: URL, path: String) -> URL {
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) ?? URLComponents()
        if comps.scheme == "https" {
            comps.scheme = "wss"
        } else if comps.scheme == "http" {
            comps.scheme = "ws"
        }
        let basePath = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + path
        return comps.url ?? base
    }
}
