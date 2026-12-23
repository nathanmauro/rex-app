import Foundation
import RexCore

/// HTTP + SSE client for `rex-bridge` Bosun LiveKit v2 proxy endpoints (`/api/voice/*`).
/// Keeps daemon bearer tokens strictly on the Mac (`rex-bridge` proxies to `127.0.0.1:7496`).
public actor BosunRealtimeClient {
    public enum SSEEvent: Sendable {
        case place(VoicePlaceState)
        case caption(VoiceCaptionSegment)
        case warning(VoiceWarning)
    }

    private let baseURL: URL
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// Matches live `bosun/realtime/server.mjs` identity allowlist verbatim.
    public static func isValidDeviceID(_ device: String) -> Bool {
        let pattern = #"^(?:(?:pixel|ipad|mac)-(?:web|flick|app)|test-[a-z0-9-]{1,24})$"#
        return device.range(of: pattern, options: .regularExpression) != nil
    }

    public static let allowedKinds: Set<String> = ["web", "flick", "ipad", "mac", "android"]

    public init(baseURLString: String) {
        self.baseURL = TransportURLHelper.normalizedBaseURL(baseURLString)
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: config)
    }

    public func fetchPlace() async throws -> VoicePlaceState {
        let url = baseURL.appendingPathComponent("api/voice/place")
        let (data, response) = try await session.data(from: url)
        try assertOK(response, data: data)
        return try decoder.decode(VoicePlaceState.self, from: data)
    }

    public func fetchToken(device: String, kind: String) async throws -> VoiceTokenResponse {
        guard Self.isValidDeviceID(device) else {
            throw RexAPIError(
                statusCode: 400,
                code: "invalid_request",
                message: "Voice device ID '\(device)' violates Bosun allowlist.",
                retryable: false,
                draftPreview: nil
            )
        }
        guard Self.allowedKinds.contains(kind) else {
            throw RexAPIError(
                statusCode: 400,
                code: "invalid_request",
                message: "Voice kind '\(kind)' is not allowed.",
                retryable: false,
                draftPreview: nil
            )
        }
        var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/voice/token"),
            resolvingAgainstBaseURL: false
        )!
        comps.queryItems = [
            URLQueryItem(name: "device", value: device),
            URLQueryItem(name: "kind", value: kind),
        ]
        let (data, response) = try await session.data(from: comps.url!)
        try assertOK(response, data: data)
        return try decoder.decode(VoiceTokenResponse.self, from: data)
    }

    /// Invoked ONLY on explicit user tap (`Talk here` / PTT). Never on launch or foreground!
    public func claim() async throws -> VoiceClaimResponse {
        let url = baseURL.appendingPathComponent("api/voice/claim")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        let (data, response) = try await session.data(for: req)
        try assertOK(response, data: data)
        return try decoder.decode(VoiceClaimResponse.self, from: data)
    }

    public func attach(
        mode: VoiceMode,
        sessionId: String?,
        blockId: String?,
        take: Bool = false,
        expect: String? = nil
    ) async throws -> VoiceAttachResponse {
        struct Body: Encodable {
            let mode: String
            let sessionId: String?
            let blockId: String?
            let take: Bool
            let expect: String?
        }
        let url = baseURL.appendingPathComponent("api/voice/attach")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(
            Body(
                mode: mode.rawValue,
                sessionId: sessionId,
                blockId: blockId,
                take: take,
                expect: expect
            )
        )
        let (data, response) = try await session.data(for: req)
        try assertOK(response, data: data)
        return try decoder.decode(VoiceAttachResponse.self, from: data)
    }

    public func stopAgent(blockId: String?, confirmed: Bool) async throws -> VoiceStopAgentResponse
    {
        struct Body: Encodable {
            let blockId: String?
            let confirmed: Bool
        }
        let url = baseURL.appendingPathComponent("api/voice/stop-agent")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(Body(blockId: blockId, confirmed: confirmed))
        let (data, response) = try await session.data(for: req)
        try assertOK(response, data: data)
        return try decoder.decode(VoiceStopAgentResponse.self, from: data)
    }

    public func dictateAudio(_ audioBytes: Data, mimeType: String = "audio/m4a") async throws
        -> DictateResponse
    {
        let url = baseURL.appendingPathComponent("api/voice/dictate")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        req.httpBody = audioBytes
        let (data, response) = try await session.data(for: req)
        try assertOK(response, data: data)
        return try decoder.decode(DictateResponse.self, from: data)
    }

    /// Streams `GET /api/voice/events` SSE until cancelled.
    public nonisolated func eventStream() -> AsyncStream<SSEEvent> {
        let url = baseURL.appendingPathComponent("api/voice/events")
        let session = self.session
        return AsyncStream { continuation in
            let task = Task {
                var req = URLRequest(url: url)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.timeoutInterval = 300
                do {
                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse,
                        (200..<300).contains(http.statusCode)
                    else {
                        continuation.finish()
                        return
                    }
                    let decoder = JSONDecoder()
                    var currentEvent = ""
                    var dataLines: [String] = []

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        if line.isEmpty {
                            let payload = dataLines.joined(separator: "\n")
                            if let data = payload.data(using: .utf8) {
                                switch currentEvent {
                                case "voice_place":
                                    if let p = try? decoder.decode(VoicePlaceState.self, from: data)
                                    {
                                        continuation.yield(.place(p))
                                    }
                                case "voice_caption":
                                    if let c = try? decoder.decode(
                                        VoiceCaptionSegment.self, from: data)
                                    {
                                        continuation.yield(.caption(c))
                                    }
                                case "voice_warning":
                                    if let w = try? decoder.decode(VoiceWarning.self, from: data) {
                                        continuation.yield(.warning(w))
                                    }
                                default:
                                    break
                                }
                            }
                            currentEvent = ""
                            dataLines.removeAll(keepingCapacity: true)
                        } else if line.hasPrefix("event:") {
                            currentEvent = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                        }
                    }
                } catch {
                    // Closed or cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func assertOK(_ response: URLResponse, data: Data) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let env = try? decoder.decode(BridgeErrorEnvelope.self, from: data) {
                throw RexAPIError(
                    statusCode: status,
                    code: env.error.code,
                    message: env.error.message,
                    retryable: env.error.retryable,
                    draftPreview: env.error.details?.draftPreview
                )
            }
            throw RexAPIError(
                statusCode: status,
                code: "bosun_unavailable",
                message: "Bosun voice endpoint returned HTTP \(status).",
                retryable: status >= 500,
                draftPreview: nil
            )
        }
    }
}
