import Foundation

// MARK: - §5.6 Lifecycle Response Models

public struct RenameSessionResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let label: String

    public init(ok: Bool = true, sessionId: String, label: String) {
        self.ok = ok
        self.sessionId = sessionId
        self.label = label
    }
}

public struct RenameWindowResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let windowId: String
    public let label: String

    public init(ok: Bool = true, sessionId: String, windowId: String, label: String) {
        self.ok = ok
        self.sessionId = sessionId
        self.windowId = windowId
        self.label = label
    }
}

public struct RenameBlockResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let label: String

    public init(ok: Bool = true, blockId: String, label: String) {
        self.ok = ok
        self.blockId = blockId
        self.label = label
    }
}

public struct FocusSessionResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let windowId: String?
    public let blockId: String?

    public init(
        ok: Bool = true,
        sessionId: String,
        windowId: String? = nil,
        blockId: String? = nil
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.windowId = windowId
        self.blockId = blockId
    }
}

public struct FocusWindowResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let windowId: String

    public init(ok: Bool = true, sessionId: String, windowId: String) {
        self.ok = ok
        self.sessionId = sessionId
        self.windowId = windowId
    }
}

public struct FocusBlockResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String?
    public let blockId: String

    public init(ok: Bool = true, sessionId: String? = nil, blockId: String) {
        self.ok = ok
        self.sessionId = sessionId
        self.blockId = blockId
    }
}

public struct DestroySessionResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let undoableForSecs: Int?

    public init(ok: Bool = true, sessionId: String, undoableForSecs: Int? = nil) {
        self.ok = ok
        self.sessionId = sessionId
        self.undoableForSecs = undoableForSecs
    }
}

public struct CloseWindowResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let windowId: String
    public let undoableForSecs: Int?

    public init(
        ok: Bool = true,
        sessionId: String,
        windowId: String,
        undoableForSecs: Int? = nil
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.windowId = windowId
        self.undoableForSecs = undoableForSecs
    }
}

public struct UndoCloseResponse: Codable, Equatable, Sendable {
    public let ok: Bool

    public init(ok: Bool = true) {
        self.ok = ok
    }
}

// MARK: - Media Payload Limits & Validation

public enum LensMediaPolicy {
    /// Hard response cap mandated by Mythos §5.3.
    public static let maxMediaBytes = 16 * 1024 * 1024

    /// Allowed MIME types served via `GET /api/blocks/:blockId/media/:mediaId`.
    /// SVG is explicitly excluded to prevent script execution vectors.
    public static let allowedMIMETypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/webp",
        "image/gif",
        "text/plain",
    ]

    public static func normalizeMIMEType(_ raw: String?) -> String {
        guard let raw else {
            return ""
        }
        let head = raw.split(separator: ";", maxSplits: 1).first ?? ""
        return head.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func isAllowedMIMEType(_ normalized: String) -> Bool {
        allowedMIMETypes.contains(normalized)
    }

    public static func isImageMIMEType(_ normalized: String) -> Bool {
        normalized == "image/png"
            || normalized == "image/jpeg"
            || normalized == "image/webp"
            || normalized == "image/gif"
    }
}

// MARK: - LensDataProviding Protocol

public protocol LensDataProviding: Sendable {
    func fetchLineage(blockId: String) async throws -> LineageResponse

    func fetchTranscriptPage(
        blockId: String,
        before: String?,
        limit: Int
    ) async throws -> TranscriptResponse

    func fetchStageTranscript(
        blockId: String,
        agentId: String,
        before: String?,
        limit: Int
    ) async throws -> TranscriptResponse

    func fetchMediaData(
        blockId: String,
        mediaId: String
    ) async throws -> (data: Data, mimeType: String)

    func fetchCommands(
        blockId: String,
        agentId: String?,
        before: String?,
        limit: Int
    ) async throws -> CommandsResponse

    func fetchExtendedDiff(
        blockId: String,
        mode: String,
        base: String?,
        path: String?
    ) async throws -> DiffResponse

    func subscribeLineage(blockId: String) async
    func unsubscribeLineage(blockId: String) async
    func subscribeStageTranscript(blockId: String, agentId: String) async
}

extension LensDataProviding {
    public func fetchTranscriptPage(
        blockId: String,
        before: String? = nil,
        limit: Int = 60
    ) async throws -> TranscriptResponse {
        try await fetchTranscriptPage(blockId: blockId, before: before, limit: limit)
    }

    public func fetchStageTranscript(
        blockId: String,
        agentId: String,
        before: String? = nil,
        limit: Int = 60
    ) async throws -> TranscriptResponse {
        try await fetchStageTranscript(
            blockId: blockId,
            agentId: agentId,
            before: before,
            limit: limit
        )
    }

    public func fetchCommands(
        blockId: String,
        agentId: String? = nil,
        before: String? = nil,
        limit: Int = 100
    ) async throws -> CommandsResponse {
        try await fetchCommands(
            blockId: blockId,
            agentId: agentId,
            before: before,
            limit: limit
        )
    }

    public func fetchExtendedDiff(
        blockId: String,
        mode: String = "working",
        base: String? = nil,
        path: String? = nil
    ) async throws -> DiffResponse {
        try await fetchExtendedDiff(blockId: blockId, mode: mode, base: base, path: path)
    }

    public func subscribeLineage(blockId: String) async {}
    public func unsubscribeLineage(blockId: String) async {}
    public func subscribeStageTranscript(blockId: String, agentId: String) async {}
}

// MARK: - Internal Request Specification & Media Fetcher (testable via URLProtocol)

struct LensRequestSpec: Equatable, Sendable {
    let method: String
    let path: String
    let query: [URLQueryItem]
    let body: Data?

    init(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
    }

    func buildURLRequest(baseURL: URL) throws -> URLRequest {
        let fullString = baseURL.absoluteString + path
        guard var components = URLComponents(string: fullString) else {
            throw RexAPIError.network("Malformed URL: \(fullString)")
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw RexAPIError.network("Invalid URL components for \(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }
}

enum LensEndpointBuilder {
    static func lineage(blockId: String) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        return LensRequestSpec(method: "GET", path: "/api/blocks/\(encodedBlock)/lineage")
    }

    static func transcriptPage(
        blockId: String,
        before: String?,
        limit: Int
    ) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let clampedLimit = max(1, min(100, limit))
        var query = [URLQueryItem(name: "limit", value: String(clampedLimit))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        return LensRequestSpec(
            method: "GET",
            path: "/api/blocks/\(encodedBlock)/transcript",
            query: query
        )
    }

    static func stageTranscript(
        blockId: String,
        agentId: String,
        before: String?,
        limit: Int
    ) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let encodedAgent = TransportURLHelper.encodePathSegment(agentId)
        let clampedLimit = max(1, min(100, limit))
        var query = [URLQueryItem(name: "limit", value: String(clampedLimit))]
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        return LensRequestSpec(
            method: "GET",
            path: "/api/blocks/\(encodedBlock)/lineage/\(encodedAgent)/transcript",
            query: query
        )
    }

    static func media(blockId: String, mediaId: String) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let encodedMedia = TransportURLHelper.encodePathSegment(mediaId)
        return LensRequestSpec(
            method: "GET",
            path: "/api/blocks/\(encodedBlock)/media/\(encodedMedia)"
        )
    }

    static func commands(
        blockId: String,
        agentId: String?,
        before: String?,
        limit: Int
    ) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let clampedLimit = max(1, min(200, limit))
        var query = [URLQueryItem(name: "limit", value: String(clampedLimit))]
        if let agentId, !agentId.isEmpty {
            query.append(URLQueryItem(name: "agentId", value: agentId))
        }
        if let before, !before.isEmpty {
            query.append(URLQueryItem(name: "before", value: before))
        }
        return LensRequestSpec(
            method: "GET",
            path: "/api/blocks/\(encodedBlock)/commands",
            query: query
        )
    }

    static func extendedDiff(
        blockId: String,
        mode: String,
        base: String?,
        path: String?
    ) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        var query = [URLQueryItem(name: "mode", value: mode)]
        if let base, !base.isEmpty {
            query.append(URLQueryItem(name: "base", value: base))
        }
        if let path, !path.isEmpty {
            query.append(URLQueryItem(name: "path", value: path))
        }
        return LensRequestSpec(
            method: "GET",
            path: "/api/blocks/\(encodedBlock)/diff",
            query: query
        )
    }

    static func renameSession(
        sessionId: String,
        label: String,
        encoder: JSONEncoder
    ) throws -> LensRequestSpec {
        struct Body: Encodable { let label: String }
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        let body = try encoder.encode(Body(label: label))
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/rename",
            body: body
        )
    }

    static func renameWindow(
        sessionId: String,
        windowId: String,
        label: String,
        encoder: JSONEncoder
    ) throws -> LensRequestSpec {
        struct Body: Encodable { let label: String }
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        let encodedWindow = TransportURLHelper.encodePathSegment(windowId)
        let body = try encoder.encode(Body(label: label))
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/windows/\(encodedWindow)/rename",
            body: body
        )
    }

    static func renameBlock(
        blockId: String,
        label: String,
        encoder: JSONEncoder
    ) throws -> LensRequestSpec {
        struct Body: Encodable { let label: String }
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        let body = try encoder.encode(Body(label: label))
        return LensRequestSpec(
            method: "POST",
            path: "/api/blocks/\(encodedBlock)/rename",
            body: body
        )
    }

    static func focusSession(sessionId: String) -> LensRequestSpec {
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/focus",
            body: Data("{}".utf8)
        )
    }

    static func focusWindow(sessionId: String, windowId: String) -> LensRequestSpec {
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        let encodedWindow = TransportURLHelper.encodePathSegment(windowId)
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/windows/\(encodedWindow)/focus",
            body: Data("{}".utf8)
        )
    }

    static func focusBlock(blockId: String) -> LensRequestSpec {
        let encodedBlock = TransportURLHelper.encodePathSegment(blockId)
        return LensRequestSpec(
            method: "POST",
            path: "/api/blocks/\(encodedBlock)/focus",
            body: Data("{}".utf8)
        )
    }

    static func destroySession(
        sessionId: String,
        confirmed: Bool?,
        undoableForSecs: Int?,
        encoder: JSONEncoder
    ) throws -> LensRequestSpec {
        struct Body: Encodable {
            let confirmed: Bool?
            let undoableForSecs: Int?
        }
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        let body = try encoder.encode(
            Body(confirmed: confirmed, undoableForSecs: undoableForSecs)
        )
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/destroy",
            body: body
        )
    }

    static func closeWindow(
        sessionId: String,
        windowId: String,
        confirmed: Bool?,
        undoableForSecs: Int?,
        encoder: JSONEncoder
    ) throws -> LensRequestSpec {
        struct Body: Encodable {
            let confirmed: Bool?
            let undoableForSecs: Int?
        }
        let encodedSession = TransportURLHelper.encodePathSegment(sessionId)
        let encodedWindow = TransportURLHelper.encodePathSegment(windowId)
        let body = try encoder.encode(
            Body(confirmed: confirmed, undoableForSecs: undoableForSecs)
        )
        return LensRequestSpec(
            method: "POST",
            path: "/api/sessions/\(encodedSession)/windows/\(encodedWindow)/close",
            body: body
        )
    }

    static func undoClose() -> LensRequestSpec {
        LensRequestSpec(
            method: "POST",
            path: "/api/undo-close",
            body: Data("{}".utf8)
        )
    }

    static func executeJSON<T: Decodable>(
        _ spec: LensRequestSpec,
        baseURL: URL,
        session: URLSession,
        decoder: JSONDecoder
    ) async throws -> T {
        let urlRequest = try spec.buildURLRequest(baseURL: baseURL)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw RexAPIError.network(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw decodeError(status: status, data: data, decoder: decoder)
        }

        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw RexAPIError(
                statusCode: status,
                code: "decode_error",
                message: "Failed to decode \(spec.path): \(error.localizedDescription)",
                retryable: false,
                draftPreview: nil
            )
        }
    }

    static func executeMedia(
        _ spec: LensRequestSpec,
        baseURL: URL,
        session: URLSession,
        decoder: JSONDecoder,
        maxBytes: Int = LensMediaPolicy.maxMediaBytes
    ) async throws -> (data: Data, mimeType: String) {
        let urlRequest = try spec.buildURLRequest(baseURL: baseURL)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch {
            throw RexAPIError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw RexAPIError.network("Expected HTTP response for media request.")
        }

        guard http.statusCode == 200 else {
            throw decodeError(status: http.statusCode, data: data, decoder: decoder)
        }

        let rawContentType = http.value(forHTTPHeaderField: "Content-Type")
        let mimeType = LensMediaPolicy.normalizeMIMEType(rawContentType)
        guard LensMediaPolicy.isAllowedMIMEType(mimeType) else {
            throw RexAPIError(
                statusCode: 415,
                code: "unsupported_media_type",
                message: "Disallowed media Content-Type '\(rawContentType ?? "")'.",
                retryable: false,
                draftPreview: nil
            )
        }

        if http.expectedContentLength > Int64(maxBytes) || data.count > maxBytes {
            throw RexAPIError(
                statusCode: 413,
                code: "media_too_large",
                message: "Media payload exceeds the \(maxBytes) byte cap.",
                retryable: false,
                draftPreview: nil
            )
        }

        return (data: data, mimeType: mimeType)
    }

    private static func decodeError(
        status: Int,
        data: Data,
        decoder: JSONDecoder
    ) -> RexAPIError {
        if let envelope = try? decoder.decode(BridgeErrorEnvelope.self, from: data) {
            return RexAPIError(
                statusCode: status,
                code: envelope.error.code,
                message: envelope.error.message,
                retryable: envelope.error.retryable,
                draftPreview: envelope.error.details?.draftPreview
            )
        }
        return RexAPIError(
            statusCode: status,
            code: "http_\(status)",
            message: "Bridge returned HTTP \(status).",
            retryable: status >= 500 || status == 429,
            draftPreview: nil
        )
    }
}

// MARK: - BridgeTransport + Lens & Lifecycle

extension BridgeTransport: LensDataProviding {
    private func perform<T: Decodable>(_ spec: LensRequestSpec) async throws -> T {
        try await request(
            method: spec.method,
            path: spec.path,
            query: spec.query,
            body: spec.body
        )
    }

    // MARK: §5.1 Lineage

    public func fetchLineage(blockId: String) async throws -> LineageResponse {
        try await perform(LensEndpointBuilder.lineage(blockId: blockId))
    }

    // MARK: §5.2 & §5.7 Transcript Pagination & Stage Transcript

    public func fetchTranscriptPage(
        blockId: String,
        before: String? = nil,
        limit: Int = 60
    ) async throws -> TranscriptResponse {
        try await perform(
            LensEndpointBuilder.transcriptPage(
                blockId: blockId,
                before: before,
                limit: limit
            )
        )
    }

    public func fetchStageTranscript(
        blockId: String,
        agentId: String,
        before: String? = nil,
        limit: Int = 60
    ) async throws -> TranscriptResponse {
        try await perform(
            LensEndpointBuilder.stageTranscript(
                blockId: blockId,
                agentId: agentId,
                before: before,
                limit: limit
            )
        )
    }

    // MARK: §5.3 Media

    public func fetchMediaData(
        blockId: String,
        mediaId: String
    ) async throws -> (data: Data, mimeType: String) {
        try await LensEndpointBuilder.executeMedia(
            LensEndpointBuilder.media(blockId: blockId, mediaId: mediaId),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
    }

    // MARK: §5.4 Commands

    public func fetchCommands(
        blockId: String,
        agentId: String? = nil,
        before: String? = nil,
        limit: Int = 100
    ) async throws -> CommandsResponse {
        try await perform(
            LensEndpointBuilder.commands(
                blockId: blockId,
                agentId: agentId,
                before: before,
                limit: limit
            )
        )
    }

    // MARK: §5.5 Extended Diff

    public func fetchExtendedDiff(
        blockId: String,
        mode: String = "working",
        base: String? = nil,
        path: String? = nil
    ) async throws -> DiffResponse {
        try await perform(
            LensEndpointBuilder.extendedDiff(
                blockId: blockId,
                mode: mode,
                base: base,
                path: path
            )
        )
    }

    // MARK: §5.6 Lifecycle

    public func renameSession(
        sessionId: String,
        label: String
    ) async throws -> RenameSessionResponse {
        let spec = try LensEndpointBuilder.renameSession(
            sessionId: sessionId,
            label: label,
            encoder: encoder
        )
        return try await perform(spec)
    }

    public func renameWindow(
        sessionId: String,
        windowId: String,
        label: String
    ) async throws -> RenameWindowResponse {
        let spec = try LensEndpointBuilder.renameWindow(
            sessionId: sessionId,
            windowId: windowId,
            label: label,
            encoder: encoder
        )
        return try await perform(spec)
    }

    public func renameBlock(
        blockId: String,
        label: String
    ) async throws -> RenameBlockResponse {
        let spec = try LensEndpointBuilder.renameBlock(
            blockId: blockId,
            label: label,
            encoder: encoder
        )
        return try await perform(spec)
    }

    public func focusSession(sessionId: String) async throws -> FocusSessionResponse {
        try await perform(LensEndpointBuilder.focusSession(sessionId: sessionId))
    }

    public func focusWindow(
        sessionId: String,
        windowId: String
    ) async throws -> FocusWindowResponse {
        try await perform(
            LensEndpointBuilder.focusWindow(sessionId: sessionId, windowId: windowId)
        )
    }

    public func focusBlock(blockId: String) async throws -> FocusBlockResponse {
        try await perform(LensEndpointBuilder.focusBlock(blockId: blockId))
    }

    public func destroySession(
        sessionId: String,
        confirmed: Bool? = nil,
        undoableForSecs: Int? = nil
    ) async throws -> DestroySessionResponse {
        let spec = try LensEndpointBuilder.destroySession(
            sessionId: sessionId,
            confirmed: confirmed,
            undoableForSecs: undoableForSecs,
            encoder: encoder
        )
        return try await perform(spec)
    }

    public func closeWindow(
        sessionId: String,
        windowId: String,
        confirmed: Bool? = nil,
        undoableForSecs: Int? = nil
    ) async throws -> CloseWindowResponse {
        let spec = try LensEndpointBuilder.closeWindow(
            sessionId: sessionId,
            windowId: windowId,
            confirmed: confirmed,
            undoableForSecs: undoableForSecs,
            encoder: encoder
        )
        return try await perform(spec)
    }

    public func undoClose() async throws -> UndoCloseResponse {
        try await perform(LensEndpointBuilder.undoClose())
    }

    // MARK: WebSocket Subscriptions

    public func subscribeLineage(blockId: String) async {
        await sendJSONFrame(["t": "subscribe_lineage", "blockId": blockId])
    }

    public func unsubscribeLineage(blockId: String) async {
        await sendJSONFrame(["t": "unsubscribe_lineage", "blockId": blockId])
    }

    public func subscribeStageTranscript(blockId: String, agentId: String) async {
        await sendJSONFrame([
            "t": "subscribe_transcript",
            "blockId": blockId,
            "agentId": agentId,
        ])
    }
}

// MARK: - DemoOfflineTransport Media & Lens Provider

public struct DemoLensDataProvider: LensDataProviding, Sendable {
    private static let shellBlockIDs: Set<String> = [
        "block:019af8a0-2003-7000-8000-000000000003",
        "block:019af8a0-2004-7000-8000-000000000004",
        "block:019af8a0-2007-7000-8000-000000000007",
    ]

    private static let agyBlockID = "block:019af8a0-2008-7000-8000-000000000008"
    private static let codexBlockID = "block:019af8a0-2002-7000-8000-000000000002"

    public static let sampleDashboardMediaID = "demo_img_verify_plays.a1b2c3d4e5f6"
    public static let sampleMatrixMediaID = "demo_img_identity_grid.f6e5d4c3b2a1"
    public static let sampleOverflowMediaID = "demo_txt_full_test_log.0123456789ab"

    public init() {}

    public func fetchLineage(blockId: String) async throws -> LineageResponse {
        if Self.shellBlockIDs.contains(blockId) {
            return LineageResponse(
                blockId: blockId,
                etag: "W/\"demo-shell-empty\"",
                generatedAt: "2026-12-08T18:40:00.000Z",
                host: LineageHost(name: "my-mac"),
                root: nil,
                runs: [],
                agents: [],
                previousAgents: [],
                truncated: false
            )
        }

        if blockId == Self.agyBlockID {
            return makeAgySwarmLineage(blockId: blockId)
        }

        return makeCheckoutTrainLineage(blockId: blockId)
    }

    public func fetchTranscriptPage(
        blockId: String,
        before: String?,
        limit: Int
    ) async throws -> TranscriptResponse {
        if Self.shellBlockIDs.contains(blockId) {
            return TranscriptResponse(
                ok: true,
                blockId: blockId,
                source: "none",
                profilePath: nil,
                sessionFile: nil,
                hasMore: false,
                nextCursor: nil,
                totalTurns: 0,
                turns: []
            )
        }

        let allTurns = makeDemoRootTurns(blockId: blockId)
        return sliceTranscript(
            blockId: blockId,
            agentId: nil,
            source: blockId == Self.codexBlockID
                ? "codex"
                : (blockId == Self.agyBlockID ? "agy" : "claude"),
            allTurns: allTurns,
            before: before,
            limit: limit
        )
    }

    public func fetchStageTranscript(
        blockId: String,
        agentId: String,
        before: String?,
        limit: Int
    ) async throws -> TranscriptResponse {
        let turns = makeDemoStageTurns(blockId: blockId, agentId: agentId)
        return sliceTranscript(
            blockId: blockId,
            agentId: agentId,
            source: agentId.hasPrefix("g.")
                ? "agy"
                : (agentId.hasPrefix("x.") ? "codex" : "claude"),
            allTurns: turns,
            before: before,
            limit: limit
        )
    }

    public func fetchMediaData(
        blockId: String,
        mediaId: String
    ) async throws -> (data: Data, mimeType: String) {
        switch mediaId {
        case Self.sampleDashboardMediaID:
            return (
                data: DemoPNGGenerator.makeVerificationCardPNG(width: 640, height: 360, variant: 0),
                mimeType: "image/png"
            )
        case Self.sampleMatrixMediaID:
            return (
                data: DemoPNGGenerator.makeVerificationCardPNG(width: 560, height: 315, variant: 1),
                mimeType: "image/png"
            )
        case Self.sampleOverflowMediaID:
            let lines = (1...80).map { idx in
                let ms = 12 + (idx * 17) % 140
                return
                    "[\(String(format: "%02d", idx))/80] PASS verify_totals_case_\(idx) (\(ms)ms) — hash=sha256:\(String(format: "%08x", idx * 2_654_435_761 & 0xFFFF_FFFF))"
            }
            let text =
                "=== Full bun test verification transcript (\(blockId)) ===\n"
                + lines.joined(separator: "\n")
                + "\n\nSummary: 80 passed, 0 failed, 0 skipped (4.21s)\n"
            return (data: Data(text.utf8), mimeType: "text/plain")
        default:
            throw RexAPIError(
                statusCode: 404,
                code: "media_gone",
                message: "Demo media '\(mediaId)' not found.",
                retryable: false,
                draftPreview: nil
            )
        }
    }

    public func fetchCommands(
        blockId: String,
        agentId: String?,
        before: String?,
        limit: Int
    ) async throws -> CommandsResponse {
        if Self.shellBlockIDs.contains(blockId) {
            return CommandsResponse(
                blockId: blockId,
                source: "none",
                commands: [],
                hasMore: false,
                nextBefore: nil
            )
        }

        var commands = makeDemoCommands()
        if let agentId, !agentId.isEmpty {
            commands = commands.filter { $0.agentId == agentId }
        }
        if let before, let cut = commands.firstIndex(where: { $0.id == before }) {
            commands = Array(commands[..<cut])
        }
        let clamped = max(1, min(200, limit))
        let hasMore = commands.count > clamped
        let slice = hasMore ? Array(commands.suffix(clamped)) : commands
        return CommandsResponse(
            blockId: blockId,
            source: "claude",
            commands: slice,
            hasMore: hasMore,
            nextBefore: hasMore ? slice.first?.id : nil
        )
    }

    public func fetchExtendedDiff(
        blockId: String,
        mode: String,
        base: String?,
        path: String?
    ) async throws -> DiffResponse {
        let resolvedBase = (base?.isEmpty == false ? base! : "origin/main")
        let isBranch = mode == "branch"
        var files = isBranch ? makeDemoBranchDiffFiles() : makeDemoWorkingDiffFiles()
        if let path, !path.isEmpty {
            files = files.filter { $0.path == path }
        }

        let totalAdded = files.reduce(0) { $0 + ($1.additions ?? $1.added) }
        let totalRemoved = files.reduce(0) { $0 + ($1.deletions ?? $1.removed) }
        let headBranch = isBranch ? "cleanup" : "feat/guarded-send"

        return DiffResponse(
            ok: true,
            blockId: blockId,
            git: GitInfo(
                repo: "sba-agentic",
                rootPath: "/Users/dev/Developer/proj/sba-agentic",
                branch: headBranch,
                upstream: "origin/\(headBranch)",
                ahead: isBranch ? 4 : 1,
                behind: 0,
                dirty: true,
                stagedCount: 1,
                unstagedCount: files.count,
                untrackedCount: 1,
                added: totalAdded,
                removed: totalRemoved
            ),
            truncated: false,
            files: files,
            mode: isBranch ? "branch" : "working",
            base: DiffBranchBase(
                ref: resolvedBase,
                sha: "534f37e9",
                mergeBaseSha: "534f37e9"
            ),
            head: DiffBranchHead(
                branch: headBranch,
                sha: "9e5bfa91"
            ),
            bases: ["origin/main", "main", "HEAD~5"],
            stats: DiffStats(
                filesChanged: files.count,
                additions: totalAdded,
                deletions: totalRemoved
            )
        )
    }

    // MARK: - Private Builders

    private func sliceTranscript(
        blockId: String,
        agentId: String?,
        source: String,
        allTurns: [TranscriptTurn],
        before: String?,
        limit: Int
    ) -> TranscriptResponse {
        let clamped = max(1, min(100, limit))
        let endIndex: Int
        if let before,
            let idx = allTurns.firstIndex(where: {
                $0.byteCursor == before || $0.turnId == before
            })
        {
            endIndex = idx
        } else {
            endIndex = allTurns.count
        }
        let startIndex = max(0, endIndex - clamped)
        let page = Array(allTurns[startIndex..<endIndex])
        let hasMore = startIndex > 0
        let oldestCursor = page.first?.byteCursor ?? page.first?.turnId
        let newestCursor = page.last?.byteCursor ?? page.last?.turnId
        return TranscriptResponse(
            ok: true,
            blockId: blockId,
            source: source,
            profilePath: "~/.claude",
            sessionFile: "/Users/dev/.claude/projects/demo/session.jsonl",
            hasMore: hasMore,
            nextCursor: hasMore ? oldestCursor : nil,
            totalTurns: allTurns.count,
            turns: page,
            agentId: agentId,
            cursor: TranscriptCursor(
                oldest: oldestCursor,
                newest: newestCursor,
                fileSize: Int64(allTurns.count * 2048),
                generation: "demo-gen-1"
            )
        )
    }

    private func makeCheckoutTrainLineage(blockId: String) -> LineageResponse {
        let reviewStages: [LineageStage] = [
            LineageStage(
                agentId: "cw.checkout3.review-cart",
                label: "review:cart",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"summary":"Cart is mergeable. The diff against checkout-3d-8 passes contrast and load budget."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:12:00.000Z",
                durationMs: 41_200,
                toolCalls: 14,
                tokens: 34_800,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.review-refunds",
                label: "review:refunds",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"summary":"Refunds is mergeable. I re-ran the wrong-total probe across 200 seeds."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:12:01.000Z",
                durationMs: 53_400,
                toolCalls: 19,
                tokens: 46_200,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.review-tips",
                label: "review:tips",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"summary":"Tips is mergeable. I re-ran both tools on the help text and verified the tips."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:12:02.000Z",
                durationMs: 38_700,
                toolCalls: 12,
                tokens: 29_400,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.review-history",
                label: "review:history",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"summary":"History is mergeable. I re-ran everything on the fixed log fixture."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:12:03.000Z",
                durationMs: 47_900,
                toolCalls: 16,
                tokens: 38_100,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.review-express",
                label: "review:express",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"summary":"Everything the builder reported reproduces: fixed 1 stale cursor check."}"#,
                model: "claude-sonnet-5-5",
                startedAt: "2026-12-08T13:12:04.000Z",
                durationMs: 28_100,
                toolCalls: 11,
                tokens: 21_500,
                hasTranscript: true
            ),
        ]

        let fixStages: [LineageStage] = [
            LineageStage(
                agentId: "cw.checkout3.fix-express-1",
                label: "fix:express:1",
                status: "done",
                verdict: "done",
                summary:
                    #"{"status":"done","summary":"Fixed the one listed issue with zero side effects on express checkout."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:13:05.000Z",
                durationMs: 64_500,
                toolCalls: 23,
                tokens: 51_900,
                hasTranscript: true
            )
        ]

        let mergeStages: [LineageStage] = [
            LineageStage(
                agentId: "cw.checkout3.merge-a",
                label: "merge:A",
                status: "done",
                verdict: "done",
                summary:
                    #"{"status":"done","merged":["dump","refunds","tips","cart"]}"#,
                model: "claude-sonnet-5-5",
                startedAt: "2026-12-08T13:14:20.000Z",
                durationMs: 31_000,
                toolCalls: 9,
                tokens: 18_300,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.merge-b",
                label: "merge:B",
                status: "done",
                verdict: "done",
                summary:
                    #"{"status":"done","merged":["dump","refunds","tips","cart","history","express"]}"#,
                model: "claude-sonnet-5-5",
                startedAt: "2026-12-08T13:14:55.000Z",
                durationMs: 34_800,
                toolCalls: 10,
                tokens: 20_600,
                hasTranscript: true
            ),
        ]

        let verifyStages: [LineageStage] = [
            LineageStage(
                agentId: "cw.checkout3.verify-flows",
                label: "verify:flows",
                status: "done",
                verdict: "pass-with-defects",
                summary:
                    #"{"verdict":"pass-with-defects","summary":"I drove the real page over 40 flows; minor tooltip clip at 1280w."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:15:40.000Z",
                durationMs: 135_000,
                toolCalls: 73,
                tokens: 112_400,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.verify-totals",
                label: "verify:totals",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"verdict":"pass","summary":"All five totals hold on checkout-train-3 with deterministic hashes."}"#,
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:15:42.000Z",
                durationMs: 82_300,
                toolCalls: 31,
                tokens: 68_700,
                hasTranscript: true
            ),
            LineageStage(
                agentId: "cw.checkout3.verify-smoke",
                label: "verify:smoke",
                status: "done",
                verdict: "pass",
                summary:
                    #"{"verdict":"pass","summary":"Cold launch, resume token, and screenshot probes all green."}"#,
                model: "claude-sonnet-5-5",
                startedAt: "2026-12-08T13:15:44.000Z",
                durationMs: 29_400,
                toolCalls: 15,
                tokens: 24_900,
                hasTranscript: true
            ),
        ]

        let primaryRun = LineageRun(
            runId: "checkout-train-3",
            kind: "claude-workflow",
            name: "checkout-train-3",
            summary: "11 stages completed · 1 pass-with-defects (verify:flows)",
            status: "completed",
            startedAt: "2026-12-08T13:12:00.000Z",
            durationMs: 19_440_000,
            agentCount: 11,
            totalTokens: 466_800,
            totalToolCalls: 233,
            phases: [
                LineagePhase(
                    index: 0,
                    title: "Review",
                    detail: "Parallel branch audits",
                    done: 5,
                    total: 5,
                    status: "completed",
                    stages: reviewStages
                ),
                LineagePhase(
                    index: 1,
                    title: "Fix",
                    detail: "Targeted express patch",
                    done: 1,
                    total: 1,
                    status: "completed",
                    stages: fixStages
                ),
                LineagePhase(
                    index: 2,
                    title: "Merge",
                    detail: "Train merge candidates",
                    done: 2,
                    total: 2,
                    status: "completed",
                    stages: mergeStages
                ),
                LineagePhase(
                    index: 3,
                    title: "Verify",
                    detail: "End-to-end Playwright + totals suite",
                    done: 3,
                    total: 3,
                    status: "completed",
                    stages: verifyStages
                ),
            ]
        )

        let secondaryRun = LineageRun(
            runId: "checkout-train-3b",
            kind: "claude-workflow",
            name: "checkout-train-3b",
            summary: "Follow-up tooltip padding pass",
            status: "running",
            startedAt: "2026-12-08T15:45:00.000Z",
            durationMs: 10_440_000,
            agentCount: 2,
            totalTokens: 84_200,
            totalToolCalls: 41,
            phases: [
                LineagePhase(
                    index: 0,
                    title: "Verify",
                    detail: "Viewport regression re-check",
                    done: 1,
                    total: 2,
                    status: "running",
                    stages: [
                        LineageStage(
                            agentId: "cw.checkout3b.verify-layout",
                            label: "verify:layout-1280",
                            status: "done",
                            verdict: "pass",
                            summary:
                                #"{"verdict":"pass","summary":"Tooltip stays 12px inside viewport right edge."}"#,
                            model: "claude-opus-5-5",
                            startedAt: "2026-12-08T15:45:05.000Z",
                            durationMs: 44_100,
                            toolCalls: 19,
                            tokens: 42_000,
                            hasTranscript: true
                        ),
                        LineageStage(
                            agentId: "cw.checkout3b.verify-flows",
                            label: "verify:flows-recheck",
                            status: "running",
                            verdict: nil,
                            summary: "Driving flow 27/40 on 1280×800 page…",
                            model: "claude-opus-5-5",
                            startedAt: "2026-12-08T15:46:00.000Z",
                            durationMs: 61_000,
                            toolCalls: 22,
                            tokens: 42_200,
                            hasTranscript: true
                        ),
                    ]
                )
            ]
        )

        let agents: [LineageAgent] = [
            LineageAgent(
                agentId: "c.survey-resume",
                parentAgentId: nil,
                depth: 0,
                source: "claude",
                kind: "claude-agent",
                label: "Survey checkout resume state",
                agentType: "Explore",
                status: "done",
                summary: "Mapped 3 checkpoint files under worktrees/acme/checkout-night-1207",
                model: "claude-sonnet-5-5",
                startedAt: "2026-12-08T18:34:00.000Z",
                durationMs: 120_000,
                toolCalls: 18,
                tokens: 26_400,
                turnId: "turn:demo-2",
                hasTranscript: true
            ),
            LineageAgent(
                agentId: "x.codex-bench",
                parentAgentId: "c.survey-resume",
                depth: 1,
                source: "codex",
                kind: "codex-thread",
                label: "Verify order load throughput",
                agentType: "worker",
                status: "done",
                summary: "200 orders loaded in 1.42s (p99 4.8ms)",
                model: "gpt-5.3-codex",
                startedAt: "2026-12-08T18:35:00.000Z",
                durationMs: 37_500,
                toolCalls: 6,
                tokens: 14_100,
                turnId: "turn:demo-2",
                hasTranscript: true
            ),
        ]

        let previous: [LineageEpoch] = [
            LineageEpoch(
                epochId: "ep-checkout-3d",
                source: "claude",
                sessionId: "sess-checkout-3d-8",
                title: "checkout-3d-8 baseline build",
                startedAt: "2026-12-08T08:10:00.000Z",
                endedAt: "2026-12-08T13:10:00.000Z",
                current: false
            ),
            LineageEpoch(
                epochId: "ep-checkout-3",
                source: "claude",
                sessionId: "sess-checkout-train-3",
                title: "checkout-train-3 overnight verification",
                startedAt: "2026-12-08T13:12:00.000Z",
                endedAt: nil,
                current: true
            ),
        ]

        return LineageResponse(
            blockId: blockId,
            etag: "W/\"demo-checkout-train-3-v1\"",
            generatedAt: "2026-12-08T18:40:00.000Z",
            host: LineageHost(name: "my-mac"),
            root: LineageRoot(
                source: "claude",
                sessionId: "sess-checkout-train-3",
                title: "checkout-train-3 build train",
                cwd: "/Users/dev/Developer/worktrees/acme/checkout-night-1207",
                model: "claude-opus-5-5",
                startedAt: "2026-12-08T13:12:00.000Z",
                profile: "~/.claude"
            ),
            runs: [primaryRun, secondaryRun],
            agents: agents,
            previousAgents: previous,
            truncated: false
        )
    }

    private func makeAgySwarmLineage(blockId: String) -> LineageResponse {
        let run = LineageRun(
            runId: "agy-swarm-nightly",
            kind: "agy-swarm",
            name: "agy-swarm",
            summary: "Cross-repo health sweep across 3 workers",
            status: "completed",
            startedAt: "2026-12-08T17:00:00.000Z",
            durationMs: 245_000,
            agentCount: 3,
            totalTokens: 192_000,
            totalToolCalls: 64,
            phases: [
                LineagePhase(
                    index: 0,
                    title: "Sweep",
                    detail: "Parallel repository audits",
                    done: 3,
                    total: 3,
                    status: "completed",
                    stages: [
                        LineageStage(
                            agentId: "g.swarm.git-drift",
                            label: "sweep:git-drift",
                            status: "done",
                            verdict: "pass",
                            summary: #"{"verdict":"pass","dirtyRepos":0,"unpushed":1}"#,
                            model: "gemini-4-neon",
                            startedAt: "2026-12-08T17:00:02.000Z",
                            durationMs: 42_000,
                            toolCalls: 21,
                            tokens: 61_000,
                            hasTranscript: true
                        ),
                        LineageStage(
                            agentId: "g.swarm.ci-red",
                            label: "sweep:ci-status",
                            status: "done",
                            verdict: "pass-with-defects",
                            summary: #"{"verdict":"pass-with-defects","flakySuites":["ios-sim"]}"#,
                            model: "gemini-4-neon",
                            startedAt: "2026-12-08T17:00:03.000Z",
                            durationMs: 88_000,
                            toolCalls: 24,
                            tokens: 72_000,
                            hasTranscript: true
                        ),
                        LineageStage(
                            agentId: "g.swarm.deps",
                            label: "sweep:outdated-deps",
                            status: "done",
                            verdict: "pass",
                            summary: #"{"verdict":"pass","criticalAdvisories":0}"#,
                            model: "gemini-4-neon",
                            startedAt: "2026-12-08T17:00:04.000Z",
                            durationMs: 51_000,
                            toolCalls: 19,
                            tokens: 59_000,
                            hasTranscript: true
                        ),
                    ]
                )
            ]
        )
        return LineageResponse(
            blockId: blockId,
            etag: "W/\"demo-agy-swarm-v1\"",
            generatedAt: "2026-12-08T18:40:00.000Z",
            host: LineageHost(name: "my-mac"),
            root: LineageRoot(
                source: "agy",
                sessionId: "conv-nightly-health",
                title: "Nightly Repo Health Swarm",
                cwd: "/Users/dev/Developer/proj/cockpit",
                model: "gemini-4-neon",
                startedAt: "2026-12-08T17:00:00.000Z",
                profile: "~/.gemini"
            ),
            runs: [run],
            agents: [
                LineageAgent(
                    agentId: "g.sub.digest",
                    parentAgentId: nil,
                    depth: 0,
                    source: "agy",
                    kind: "agy-subagent",
                    label: "Compile Obsidian health digest",
                    agentType: "summarizer",
                    status: "done",
                    summary: "Filed nightly summary with 0 critical issues.",
                    model: "gemini-4-neon",
                    startedAt: "2026-12-08T17:03:00.000Z",
                    durationMs: 18_400,
                    toolCalls: 5,
                    tokens: 12_800,
                    turnId: "turn:demo-3",
                    hasTranscript: true
                )
            ],
            previousAgents: [],
            truncated: false
        )
    }

    private func makeDemoRootTurns(blockId: String) -> [TranscriptTurn] {
        let encBlock = TransportURLHelper.encodePathSegment(blockId)
        let img1 = ImageAttachment(
            mediaId: Self.sampleDashboardMediaID,
            url: "/api/blocks/\(encBlock)/media/\(Self.sampleDashboardMediaID)",
            mimeType: "image/png",
            byteSize: 230_940,
            width: 640,
            height: 360,
            label: "verify-flows-1280w.png",
            origin: "tool",
            toolCallId: "tool:demo-shot-1"
        )
        let img2 = ImageAttachment(
            mediaId: Self.sampleMatrixMediaID,
            url: "/api/blocks/\(encBlock)/media/\(Self.sampleMatrixMediaID)",
            mimeType: "image/png",
            byteSize: 176_820,
            width: 560,
            height: 315,
            label: "totals-matrix-check.png",
            origin: "tool",
            toolCallId: "tool:demo-shot-1"
        )

        return [
            TranscriptTurn(
                turnId: "turn:demo-1",
                blockId: blockId,
                role: "user",
                text:
                    "Kick off the `checkout-train-3` review + verify train against `origin/main` and attach visual proof of the checkout check.",
                timestamp: "2026-12-08T18:18:10.000Z",
                streaming: false,
                model: nil,
                tools: [],
                durationMs: nil,
                byteCursor: "0"
            ),
            TranscriptTurn(
                turnId: "turn:demo-2",
                blockId: blockId,
                role: "assistant",
                text: """
                    Launched parallel **Review (5/5)**, **Fix (1/1)**, **Merge (2/2)**, and **Verify (3/3)** phases.

                    ### Highlights
                    - All five review lanes (`cart`, `refunds`, `tips`, `history`, `express`) cleared after `fix:express:1`.
                    - `verify:totals` passed all 5 deterministic hashes across 80 checks.
                    - `verify:flows` returned `pass-with-defects`: tooltip clips by `4px` on `1280×800` viewports.

                    ```swift
                    let clampedX = min(max(anchor.x, padding), viewport.width - tooltipWidth - padding)
                    ```

                    Inspect the captured verification frames below (click any thumbnail for native Quick Look):
                    """,
                timestamp: "2026-12-08T18:22:41.000Z",
                streaming: false,
                model: "claude-opus-5-5",
                tools: [
                    TranscriptToolCall(
                        toolId: "tool:demo-test-1",
                        name: "Bash",
                        summary: "bun test verify/totals.test.ts --seeds 200",
                        status: "ok",
                        outputPreview:
                            "[01/80] PASS verify_totals_case_1 (29ms)\n[02/80] PASS verify_totals_case_2 (46ms)\n... 78 more lines (click Load full output)",
                        outputMediaId: Self.sampleOverflowMediaID,
                        exitCode: 0,
                        durationMs: 4210,
                        agentId: "cw.checkout3.verify-totals"
                    ),
                    TranscriptToolCall(
                        toolId: "tool:demo-shot-1",
                        name: "Playwright",
                        summary: "capture verification screenshots (1280×800)",
                        status: "ok",
                        outputPreview:
                            "Saved verify-flows-1280w.png (640×360 preview) and totals-matrix-check.png (560×315 preview).",
                        images: [img2],
                        exitCode: 0,
                        durationMs: 1840,
                        agentId: "cw.checkout3.verify-flows"
                    ),
                ],
                durationMs: 18_420,
                images: [img1, img2],
                handoffs: [
                    "cw.checkout3.review-express",
                    "cw.checkout3.fix-express-1",
                    "cw.checkout3.verify-flows",
                ],
                byteCursor: "2048"
            ),
            TranscriptTurn(
                turnId: "turn:demo-3",
                blockId: blockId,
                role: "user",
                text:
                    "Open `openai/blackbox_vector_export.py` diff and mark off verified files once ready.",
                timestamp: "2026-12-08T18:26:05.000Z",
                streaming: false,
                model: nil,
                tools: [],
                durationMs: nil,
                byteCursor: "4096"
            ),
            TranscriptTurn(
                turnId: "turn:demo-4",
                blockId: blockId,
                role: "assistant",
                text: """
                    Ready in the **Changes** tab (`cleanup ⊶ origin/main`). Viewed checkboxes are keyed by `fileId:patchHash`, so any subsequent edit automatically resets the checkmark.

                    > Tip: Press `Cmd+E` to expand the lens rack as an overlay without resizing the terminal PTY.

                    Reference docs: [protocol spec](https://example.com/rex-bridge-v1)
                    """,
                timestamp: "2026-12-08T18:26:19.000Z",
                streaming: false,
                model: "claude-opus-5-5",
                tools: [],
                durationMs: 1420,
                byteCursor: "6144"
            ),
        ]
    }

    private func makeDemoStageTurns(blockId: String, agentId: String) -> [TranscriptTurn] {
        let encBlock = TransportURLHelper.encodePathSegment(blockId)
        let img = ImageAttachment(
            mediaId: Self.sampleDashboardMediaID,
            url: "/api/blocks/\(encBlock)/media/\(Self.sampleDashboardMediaID)",
            mimeType: "image/png",
            byteSize: 230_940,
            width: 640,
            height: 360,
            label: "\(agentId)-frame.png",
            origin: "tool",
            toolCallId: "tool:stage-shot"
        )
        let isDefect = agentId.contains("verify-flows") || agentId.contains("ci-red")
        let verdictJSON =
            isDefect
            ? #"{"verdict":"pass-with-defects","summary":"Tooltip clips by 4px on 1280w page; checkout & state transitions pass."}"#
            : #"{"verdict":"pass","summary":"All assertions passed cleanly against merge-base 534f37e9."}"#

        return [
            TranscriptTurn(
                turnId: "turn:\(agentId):1",
                blockId: blockId,
                role: "user",
                text: "Execute stage `\(agentId)` and emit a compact JSON verdict.",
                timestamp: "2026-12-08T13:15:40.000Z",
                streaming: false,
                model: nil,
                tools: [],
                durationMs: nil,
                byteCursor: "0"
            ),
            TranscriptTurn(
                turnId: "turn:\(agentId):2",
                blockId: blockId,
                role: "assistant",
                text: """
                    Completed deterministic checks for `\(agentId)`.

                    ```json
                    \(verdictJSON)
                    ```
                    """,
                timestamp: "2026-12-08T13:17:55.000Z",
                streaming: false,
                model: agentId.hasPrefix("g.") ? "gemini-4-neon" : "claude-opus-5-5",
                tools: [
                    TranscriptToolCall(
                        toolId: "tool:stage-run-\(agentId)",
                        name: "Bash",
                        summary: "scripts/verify-stage.sh \(agentId)",
                        status: "ok",
                        outputPreview: "40/40 flows executed · 0 crashes · 1 layout warning",
                        outputMediaId: Self.sampleOverflowMediaID,
                        exitCode: 0,
                        durationMs: 12_340,
                        agentId: agentId
                    )
                ],
                durationMs: 13_900,
                images: isDefect ? [img] : nil,
                byteCursor: "1024"
            ),
        ]
    }

    private func makeDemoCommands() -> [CommandRecord] {
        [
            CommandRecord(
                id: "cmd:1",
                turnId: "turn:demo-1",
                agentId: "cw.checkout3.review-cart",
                tool: "Bash",
                command: "git merge-base origin/main HEAD",
                description: "Resolve branch merge base",
                cwd: "/Users/dev/Developer/proj/sba-agentic",
                startedAt: "2026-12-08T18:18:14.000Z",
                durationMs: 42,
                exitCode: 0,
                status: "ok",
                outputPreview: "534f37e9b8214402a91cd3f17d55e1098a77b204"
            ),
            CommandRecord(
                id: "cmd:2",
                turnId: "turn:demo-2",
                agentId: "cw.checkout3.review-express",
                tool: "Bash",
                command: "bun test bridge/src/express-checkout.test.ts",
                description: "Reproduce stale cursor issue",
                cwd: "/Users/dev/Developer/proj/sba-agentic",
                startedAt: "2026-12-08T18:19:02.000Z",
                durationMs: 814,
                exitCode: 1,
                status: "error",
                outputPreview:
                    "FAIL expected cursor generation 'gen-2' to return 409 cursor_stale, received 200"
            ),
            CommandRecord(
                id: "cmd:3",
                turnId: "turn:demo-2",
                agentId: "cw.checkout3.fix-express-1",
                tool: "Bash",
                command: "bun test bridge/src/express-checkout.test.ts",
                description: "Re-run after cursor generation guard",
                cwd: "/Users/dev/Developer/proj/sba-agentic",
                startedAt: "2026-12-08T18:20:41.000Z",
                durationMs: 690,
                exitCode: 0,
                status: "ok",
                outputPreview: "18 pass, 0 fail (690ms)"
            ),
            CommandRecord(
                id: "cmd:4",
                turnId: "turn:demo-2",
                agentId: "cw.checkout3.verify-totals",
                tool: "Bash",
                command: "bun test verify/totals.test.ts --seeds 200",
                description: "Run 80 order-total checks across 200 seeds",
                cwd: "/Users/dev/Developer/proj/sba-agentic",
                startedAt: "2026-12-08T18:21:10.000Z",
                durationMs: 4210,
                exitCode: 0,
                status: "ok",
                outputPreview: "80 pass, 0 fail — full output truncated (click to load)",
                outputMediaId: Self.sampleOverflowMediaID,
                truncated: true
            ),
            CommandRecord(
                id: "cmd:5",
                turnId: "turn:demo-4",
                agentId: "cw.checkout3b.verify-flows",
                tool: "Bash",
                command: "npx playwright test e2e/flows.spec.ts --project=chromium",
                description: "Drive 1280×800 verification pass",
                cwd: "/Users/dev/Developer/proj/sba-agentic",
                startedAt: "2026-12-08T18:39:12.000Z",
                durationMs: nil,
                exitCode: nil,
                status: "running",
                background: true,
                outputPreview: "Running flow 27/40 on viewport 1280×800…"
            ),
        ]
    }

    private func makeDemoBranchDiffFiles() -> [DiffFile] {
        [
            DiffFile(
                path: "openai/blackbox_vector_export.py",
                status: "added",
                added: 24,
                removed: 0,
                binary: false,
                patch: """
                    @@ -0,0 +1,24 @@
                    +import hashlib
                    +import subprocess
                    +import tempfile
                    +from pathlib import Path
                    +
                    +from openai import OpenAI
                    +
                    +repo = Path("/Users/dev/Developer/proj/sba-agentic")
                    +
                    +# Keep this object alive while the uploader runs.
                    +export_tmp = tempfile.TemporaryDirectory(prefix="blackbox-export-")
                    +export_dir = Path(export_tmp.name)
                    +
                    +extensions = {
                    +    ".java",
                    +    ".ts",
                    +    ".tsx",
                    +    ".js",
                    +    ".mjs",
                    +    ".py",
                    +    ".sh",
                    +    ".swift",
                    +}
                    +client = OpenAI()
                    """,
                fileId: "file:blackbox-export-py",
                patchHash: "sha256:9b14e0a81c22f4d1",
                additions: 24,
                deletions: 0
            ),
            DiffFile(
                path: "bridge/src/media.ts",
                status: "modified",
                added: 9,
                removed: 4,
                binary: false,
                patch: """
                    @@ -44,10 +44,15 @@ export function sniffAllowedMime(bytes: Uint8Array, kind: number): string | nul
                       if (kind === 4) {
                         return 'text/plain; charset=utf-8';
                       }
                    -  if (bytes.length < 4) return null;
                    -  if (bytes[0] === 0x3c) {
                    -    return 'image/svg+xml';
                    -  }
                    +  if (bytes.length < 12) {
                    +    return null;
                    +  }
                    +  // Never serve SVG payloads through the media proxy.
                    +  if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) {
                    +    return 'image/png';
                    +  }
                    +  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
                    +    return 'image/jpeg';
                    +  }
                       return detectWebpOrGif(bytes);
                     }
                    """,
                fileId: "file:bridge-media-ts",
                patchHash: "sha256:4a71c22e90b305af",
                additions: 9,
                deletions: 4
            ),
            DiffFile(
                path: "macos/RexMac/Lens/LensRackView.swift",
                status: "modified",
                added: 7,
                removed: 2,
                binary: false,
                patch: """
                    @@ -18,8 +18,13 @@ struct LensRackHeader: View {
                         HStack(spacing: 6) {
                             ForEach(tabs) { tab in
                    -            Text(tab.title)
                    -                .padding(.horizontal, 8)
                    +            LensTabPill(
                    +                tab: tab,
                    +                isActive: tab == activeTab,
                    +                onSelect: { select(tab) },
                    +                onClose: { close(tab) }
                    +            )
                    +            .focusable(false)
                             }
                         }
                     }
                    """,
                fileId: "file:lens-rack-swift",
                patchHash: "sha256:c0ffee12ab34de56",
                additions: 7,
                deletions: 2
            ),
        ]
    }

    private func makeDemoWorkingDiffFiles() -> [DiffFile] {
        Array(makeDemoBranchDiffFiles().prefix(2))
    }
}

// MARK: - Pure-Swift Programmatic PNG Generator (Zero UIKit/AppKit/CoreGraphics Dependency)

public enum DemoPNGGenerator {
    /// Generates a real, standards-compliant RGB PNG rendered purely in Swift bytes so
    /// offline Demo Mode displays genuine inline `<img>` verification screenshots.
    public static func makeVerificationCardPNG(
        width: Int = 320,
        height: Int = 180,
        variant: Int = 0
    ) -> Data {
        let w = max(16, min(1024, width))
        let h = max(16, min(1024, height))

        let stride = 1 + w * 3
        var raw = Data(capacity: stride * h)

        for y in 0..<h {
            // Filter type 0 (None)
            raw.append(0)
            for x in 0..<w {
                let (r, g, b) = pixel(x: x, y: y, width: w, height: h, variant: variant)
                raw.append(r)
                raw.append(g)
                raw.append(b)
            }
        }

        let zlibStream = makeStoredZlib(raw)

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        var ihdr = Data(capacity: 13)
        ihdr.appendBigEndian(UInt32(w))
        ihdr.appendBigEndian(UInt32(h))
        ihdr.append(contentsOf: [8, 2, 0, 0, 0])  // 8-bit RGB, deflate, standard filter, non-interlaced
        appendChunk(to: &png, type: "IHDR", payload: ihdr)
        appendChunk(to: &png, type: "IDAT", payload: zlibStream)
        appendChunk(to: &png, type: "IEND", payload: Data())

        return png
    }

    private static func pixel(
        x: Int,
        y: Int,
        width w: Int,
        height h: Int,
        variant: Int
    ) -> (UInt8, UInt8, UInt8) {
        // Outer dark card frame
        if x == 0 || y == 0 || x == w - 1 || y == h - 1 {
            return (0x3A, 0x3A, 0x41)
        }

        let headerH = max(24, h / 8)
        if y < headerH {
            // Subtle window dots on left
            let cy = headerH / 2
            let radSq = 16
            let dy = y - cy
            if (x - 18) * (x - 18) + dy * dy <= radSq { return (0xE5, 0x53, 0x4B) }
            if (x - 32) * (x - 32) + dy * dy <= radSq { return (0xD6, 0xB2, 0x5E) }
            if (x - 46) * (x - 46) + dy * dy <= radSq { return (0x9B, 0xBF, 0x7F) }
            if y == headerH - 1 { return (0x29, 0x29, 0x2E) }
            return (0x1F, 0x1F, 0x23)
        }

        let pad = max(12, w / 24)
        let inBody = x >= pad && x < w - pad && y >= headerH + pad && y < h - pad

        if variant == 0 {
            // Verification chart & lane status cards
            let splitY = headerH + (h - headerH) * 58 / 100
            if inBody && y < splitY - 6 {
                // Dark chart surface with subtle grid + pass bars
                if x == pad || x == w - pad - 1 || y == headerH + pad || y == splitY - 7 {
                    return (0x2F, 0x35, 0x42)
                }
                let innerW = max(1, w - pad * 2)
                let innerH = max(1, splitY - 6 - (headerH + pad))
                let rx = x - pad
                let ry = y - (headerH + pad)
                let colCount = 12
                let colW = max(4, innerW / colCount)
                let colIdx = min(colCount - 1, rx / colW)
                let localX = rx % colW
                let fillFrac = [78, 86, 92, 88, 95, 70, 91, 96, 89, 62, 94, 90][colIdx]
                let barTop = innerH * (100 - fillFrac) / 100
                if localX >= 4 && localX < colW - 4 && ry >= barTop && ry < innerH - 4 {
                    if colIdx == 9 {
                        return (0xD6, 0xB2, 0x5E)  // amber pass-with-defects bar
                    }
                    return (0x9B, 0xBF, 0x7F)  // sage pass bar
                }
                if ry % max(10, innerH / 4) == 0 || rx % colW == 0 {
                    return (0x1E, 0x22, 0x2A)
                }
                return (0x14, 0x16, 0x1B)
            }
            if inBody && y >= splitY + 6 {
                // Bottom 3 phase tiles
                let tileGap = 10
                let innerW = max(1, w - pad * 2)
                let tileW = max(1, (innerW - tileGap * 2) / 3)
                let rx = x - pad
                let tileIdx = rx / (tileW + tileGap)
                let localX = rx % (tileW + tileGap)
                if tileIdx < 3 && localX < tileW {
                    if localX < 3 {
                        switch tileIdx {
                        case 0: return (0x9B, 0xBF, 0x7F)
                        case 1: return (0x5B, 0x9D, 0xFF)
                        default: return (0xD6, 0xB2, 0x5E)
                        }
                    }
                    let ry = y - (splitY + 6)
                    if ry >= 12 && ry <= 16 && localX >= 12 && localX < tileW * 65 / 100 {
                        return (0xD4, 0xD4, 0xD8)
                    }
                    if ry >= 24 && ry <= 27 && localX >= 12 && localX < tileW * 45 / 100 {
                        return (0x6A, 0x6A, 0x75)
                    }
                    return (0x1D, 0x1E, 0x24)
                }
            }
        } else {
            // Identity verification matrix heatmap (variant 1)
            if inBody {
                let cols = 10
                let rows = 5
                let innerW = max(1, w - pad * 2)
                let innerH = max(1, h - pad - (headerH + pad))
                let cellW = max(4, innerW / cols)
                let cellH = max(4, innerH / rows)
                let rx = x - pad
                let ry = y - (headerH + pad)
                let cx = rx / cellW
                let cy = ry / cellH
                let lx = rx % cellW
                let ly = ry % cellH
                if cx < cols && cy < rows && lx >= 3 && lx < cellW - 3 && ly >= 3
                    && ly < cellH - 3
                {
                    let shade = (cx * 7 + cy * 13) % 4
                    switch shade {
                    case 0: return (0x4D, 0x7A, 0x56)
                    case 1: return (0x6B, 0x99, 0x65)
                    case 2: return (0x9B, 0xBF, 0x7F)
                    default: return (0x5B, 0x9D, 0xFF)
                    }
                }
                return (0x13, 0x15, 0x1A)
            }
        }

        // Subtle vertical gradient background
        let grad = UInt8(min(28, 15 + (y * 10) / max(1, h)))
        return (grad, grad, UInt8(min(34, Int(grad) + 3)))
    }

    /// Wraps raw scanlines in a valid RFC 1950 zlib stream using uncompressed DEFLATE blocks.
    private static func makeStoredZlib(_ input: Data) -> Data {
        let maxBlock = 65_535
        var out = Data(capacity: input.count + (input.count / maxBlock + 1) * 5 + 6)
        // CMF = 0x78 (deflate, 32K window), FLG = 0x01 (check bits so (0x78*256+0x01)%31 == 0)
        out.append(contentsOf: [0x78, 0x01])

        var offset = 0
        let total = input.count
        while offset < total || total == 0 {
            let remaining = total - offset
            let chunkLen = min(maxBlock, remaining)
            let isFinal = (offset + chunkLen) >= total
            out.append(isFinal ? 0x01 : 0x00)
            let len = UInt16(chunkLen)
            let nlen = ~len
            out.append(UInt8(len & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(nlen & 0xFF))
            out.append(UInt8((nlen >> 8) & 0xFF))
            if chunkLen > 0 {
                out.append(input[offset..<(offset + chunkLen)])
            }
            offset += chunkLen
            if total == 0 {
                break
            }
        }

        out.appendBigEndian(adler32(input))
        return out
    }

    private static func appendChunk(to data: inout Data, type: String, payload: Data) {
        let typeBytes = Data(type.utf8)
        precondition(typeBytes.count == 4)
        data.appendBigEndian(UInt32(payload.count))
        data.append(typeBytes)
        data.append(payload)
        var crcInput = Data(capacity: 4 + payload.count)
        crcInput.append(typeBytes)
        crcInput.append(payload)
        data.appendBigEndian(crc32(crcInput))
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { idx -> UInt32 in
            var c = UInt32(idx)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let tableIndex = Int((c ^ UInt32(byte)) & 0xFF)
            c = crcTable[tableIndex] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    private static func adler32(_ data: Data) -> UInt32 {
        let mod: UInt32 = 65_521
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        for byte in data {
            s1 = (s1 + UInt32(byte)) % mod
            s2 = (s2 + s1) % mod
        }
        return (s2 << 16) | s1
    }
}

extension Data {
    fileprivate mutating func appendBigEndian(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
