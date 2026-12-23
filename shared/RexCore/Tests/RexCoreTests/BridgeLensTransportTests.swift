import Foundation
import Network
import RexCoreUI
import XCTest

@testable import RexCore

#if canImport(ImageIO)
    import ImageIO
#endif

// MARK: - Thread-Safe URLProtocol Stub

private final class LensStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let urlString: String
        let percentEncodedPath: String
        let queryItems: [URLQueryItem]
        let contentType: String?
        let body: Data
    }

    struct StubResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (RecordedRequest) -> StubResponse)?
    nonisolated(unsafe) private static var recorded: [RecordedRequest] = []

    static func install(_ block: @escaping @Sendable (RecordedRequest) -> StubResponse) {
        lock.lock()
        recorded = []
        handler = block
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        recorded = []
        handler = nil
        lock.unlock()
    }

    static func requests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "http://stub.local")!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let bodyData = Self.readBody(from: request)
        let rec = RecordedRequest(
            method: request.httpMethod ?? "GET",
            urlString: url.absoluteString,
            percentEncodedPath: components?.percentEncodedPath ?? "",
            queryItems: components?.queryItems ?? [],
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            body: bodyData
        )

        Self.lock.lock()
        Self.recorded.append(rec)
        let currentHandler = Self.handler
        Self.lock.unlock()

        let stub =
            currentHandler?(rec)
            ?? StubResponse(statusCode: 500, headers: [:], body: Data())

        var headers = stub.headers
        if headers["Content-Length"] == nil {
            headers["Content-Length"] = String(stub.body.count)
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return Data()
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - Tests

final class BridgeLensTransportTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:7460")!
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LensStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        LensStubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Route, Query Param, and Colon Percent-Encoding Tests

    func testLensReadRoutesAndColonPercentEncoding() async throws {
        let session = makeStubSession()
        let blockId = "block:019af8a0-2001-7000-8000-000000000001"
        let agentId = "cw.checkout3.verify:flows"
        let encodedBlock = "block%3A019af8a0-2001-7000-8000-000000000001"
        let encodedAgent = "cw.checkout3.verify%3Aflows"

        LensStubURLProtocol.install { req in
            switch req.percentEncodedPath {
            case "/api/blocks/\(encodedBlock)/lineage":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        """
                        {
                          "ok": true,
                          "protocolVersion": "rex-bridge.v1",
                          "blockId": "\(blockId)",
                          "etag": "W/\\"e1\\"",
                          "generatedAt": "2026-12-08T18:00:00Z",
                          "host": { "name": "my-mac" },
                          "root": null,
                          "runs": [],
                          "agents": [],
                          "previousAgents": [],
                          "truncated": false
                        }
                        """.utf8
                    )
                )

            case "/api/blocks/\(encodedBlock)/lineage/\(encodedAgent)/transcript":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        """
                        {
                          "ok": true,
                          "blockId": "\(blockId)",
                          "agentId": "\(agentId)",
                          "source": "claude",
                          "profilePath": null,
                          "sessionFile": null,
                          "hasMore": true,
                          "nextCursor": "512",
                          "totalTurns": 12,
                          "turns": []
                        }
                        """.utf8
                    )
                )

            case "/api/blocks/\(encodedBlock)/transcript":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        """
                        {
                          "ok": true,
                          "blockId": "\(blockId)",
                          "source": "claude",
                          "profilePath": null,
                          "sessionFile": null,
                          "hasMore": false,
                          "nextCursor": null,
                          "totalTurns": 0,
                          "turns": []
                        }
                        """.utf8
                    )
                )

            case "/api/blocks/\(encodedBlock)/commands":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        """
                        {
                          "ok": true,
                          "protocolVersion": "rex-bridge.v1",
                          "blockId": "\(blockId)",
                          "source": "claude",
                          "commands": [],
                          "hasMore": false,
                          "nextBefore": null
                        }
                        """.utf8
                    )
                )

            case "/api/blocks/\(encodedBlock)/diff":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        """
                        {
                          "ok": true,
                          "blockId": "\(blockId)",
                          "git": null,
                          "truncated": false,
                          "mode": "branch",
                          "files": []
                        }
                        """.utf8
                    )
                )

            default:
                return .init(statusCode: 404, headers: [:], body: Data())
            }
        }

        let lineage: LineageResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.lineage(blockId: blockId),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(lineage.etag, "W/\"e1\"")

        let stageTx: TranscriptResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.stageTranscript(
                blockId: blockId,
                agentId: agentId,
                before: "2048",
                limit: 150
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(stageTx.agentId, agentId)
        XCTAssertEqual(stageTx.nextCursor, "512")

        let rootTx: TranscriptResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.transcriptPage(blockId: blockId, before: "1024", limit: 60),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(rootTx.source, "claude")

        let cmds: CommandsResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.commands(
                blockId: blockId,
                agentId: "c.sub1",
                before: "cmd:9",
                limit: 500
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(cmds.commands.count, 0)

        let diff: DiffResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.extendedDiff(
                blockId: blockId,
                mode: "branch",
                base: "origin/main",
                path: "openai/blackbox_vector_export.py"
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(diff.mode, "branch")

        let recorded = LensStubURLProtocol.requests()
        XCTAssertEqual(recorded.count, 5)
        XCTAssertEqual(recorded[0].method, "GET")
        XCTAssertEqual(recorded[0].percentEncodedPath, "/api/blocks/\(encodedBlock)/lineage")
        // Verify limit clamped to 100 for stage transcript
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: recorded[1].queryItems.map { ($0.name, $0.value ?? "") }),
            ["limit": "100", "before": "2048"]
        )
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: recorded[2].queryItems.map { ($0.name, $0.value ?? "") }),
            ["limit": "60", "before": "1024"]
        )
        // Verify limit clamped to 200 for commands
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: recorded[3].queryItems.map { ($0.name, $0.value ?? "") }),
            ["limit": "200", "agentId": "c.sub1", "before": "cmd:9"]
        )
        XCTAssertEqual(
            Dictionary(
                uniqueKeysWithValues: recorded[4].queryItems.map { ($0.name, $0.value ?? "") }),
            [
                "mode": "branch",
                "base": "origin/main",
                "path": "openai/blackbox_vector_export.py",
            ]
        )
    }

    // MARK: - §5.6 Lifecycle Routes & Bodies

    func testLifecycleRoutesAndJSONBodies() async throws {
        let session = makeStubSession()
        let sid = "session:019af8a0-1000"
        let wid = "window:019af8a0-1010"
        let bid = "block:019af8a0-2001"
        let eSid = "session%3A019af8a0-1000"
        let eWid = "window%3A019af8a0-1010"
        let eBid = "block%3A019af8a0-2001"

        LensStubURLProtocol.install { req in
            switch req.percentEncodedPath {
            case "/api/sessions/\(eSid)/rename":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"sessionId":"\#(sid)","label":"alpha"}"#.utf8)
                )
            case "/api/sessions/\(eSid)/windows/\(eWid)/rename":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"{"ok":true,"sessionId":"\#(sid)","windowId":"\#(wid)","label":"beta"}"#
                            .utf8)
                )
            case "/api/blocks/\(eBid)/rename":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"blockId":"\#(bid)","label":"gamma"}"#.utf8)
                )
            case "/api/sessions/\(eSid)/focus":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"{"ok":true,"sessionId":"\#(sid)","windowId":"\#(wid)","blockId":"\#(bid)"}"#
                            .utf8)
                )
            case "/api/sessions/\(eSid)/windows/\(eWid)/focus":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"sessionId":"\#(sid)","windowId":"\#(wid)"}"#.utf8)
                )
            case "/api/blocks/\(eBid)/focus":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"sessionId":"\#(sid)","blockId":"\#(bid)"}"#.utf8)
                )
            case "/api/sessions/\(eSid)/destroy":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"sessionId":"\#(sid)","undoableForSecs":45}"#.utf8)
                )
            case "/api/sessions/\(eSid)/windows/\(eWid)/close":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(
                        #"{"ok":true,"sessionId":"\#(sid)","windowId":"\#(wid)","undoableForSecs":30}"#
                            .utf8)
                )
            case "/api/undo-close":
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"ok":true,"restored":{"sessionId":"\#(sid)","count":1}}"#.utf8)
                )
            default:
                return .init(statusCode: 404, headers: [:], body: Data())
            }
        }

        let r1: RenameSessionResponse = try await LensEndpointBuilder.executeJSON(
            try LensEndpointBuilder.renameSession(sessionId: sid, label: "alpha", encoder: encoder),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(r1.label, "alpha")

        let r2: RenameWindowResponse = try await LensEndpointBuilder.executeJSON(
            try LensEndpointBuilder.renameWindow(
                sessionId: sid, windowId: wid, label: "beta", encoder: encoder
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(r2.label, "beta")

        let r3: RenameBlockResponse = try await LensEndpointBuilder.executeJSON(
            try LensEndpointBuilder.renameBlock(blockId: bid, label: "gamma", encoder: encoder),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(r3.label, "gamma")

        let f1: FocusSessionResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.focusSession(sessionId: sid),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(f1.blockId, bid)

        let f2: FocusWindowResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.focusWindow(sessionId: sid, windowId: wid),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(f2.windowId, wid)

        let f3: FocusBlockResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.focusBlock(blockId: bid),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(f3.blockId, bid)

        let d1: DestroySessionResponse = try await LensEndpointBuilder.executeJSON(
            try LensEndpointBuilder.destroySession(
                sessionId: sid, confirmed: true, undoableForSecs: 45, encoder: encoder
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(d1.undoableForSecs, 45)

        let c1: CloseWindowResponse = try await LensEndpointBuilder.executeJSON(
            try LensEndpointBuilder.closeWindow(
                sessionId: sid, windowId: wid, confirmed: false, undoableForSecs: 30,
                encoder: encoder
            ),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(c1.undoableForSecs, 30)

        let u1: UndoCloseResponse = try await LensEndpointBuilder.executeJSON(
            LensEndpointBuilder.undoClose(),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertTrue(u1.ok)

        let recorded = LensStubURLProtocol.requests()
        XCTAssertEqual(recorded.count, 9)
        for req in recorded {
            XCTAssertEqual(req.method, "POST")
            XCTAssertEqual(req.contentType, "application/json")
        }

        let destroyBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: recorded[6].body) as? [String: Any]
        )
        XCTAssertEqual(destroyBody["confirmed"] as? Bool, true)
        XCTAssertEqual(destroyBody["undoableForSecs"] as? Int, 45)
        XCTAssertEqual(String(data: recorded[8].body, encoding: .utf8), "{}")
    }

    func testLifecycleConfirmRequiredErrorEnvelope() async {
        let session = makeStubSession()
        LensStubURLProtocol.install { _ in
            .init(
                statusCode: 409,
                headers: ["Content-Type": "application/json"],
                body: Data(
                    #"{"ok":false,"error":{"code":"confirm_required","message":"Active pane is working","retryable":false,"details":null}}"#
                        .utf8
                )
            )
        }

        do {
            let _: DestroySessionResponse = try await LensEndpointBuilder.executeJSON(
                try LensEndpointBuilder.destroySession(
                    sessionId: "session:1", confirmed: false, undoableForSecs: nil, encoder: encoder
                ),
                baseURL: baseURL,
                session: session,
                decoder: decoder
            )
            XCTFail("Expected 409 confirm_required error")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.statusCode, 409)
            XCTAssertEqual(err.code, "confirm_required")
            XCTAssertFalse(err.retryable)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    // MARK: - §5.3 Media MIME Validation & 16 MiB Cap

    func testMediaValidationRejectsSVGNon200AndOver16MiB() async throws {
        let session = makeStubSession()
        let blockId = "block:019af8a0-2001"
        let exact16MiB = Data(repeating: 0x41, count: LensMediaPolicy.maxMediaBytes)
        let over16MiB = Data(repeating: 0x41, count: LensMediaPolicy.maxMediaBytes + 1)

        LensStubURLProtocol.install { req in
            if req.percentEncodedPath.hasSuffix("/ok-png") {
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "image/png; charset=binary"],
                    body: Data([0x89, 0x50, 0x4E, 0x47])
                )
            }
            if req.percentEncodedPath.hasSuffix("/svg-attack") {
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "image/svg+xml"],
                    body: Data("<svg onload=alert(1)/>".utf8)
                )
            }
            if req.percentEncodedPath.hasSuffix("/exact-cap") {
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "text/plain; charset=utf-8"],
                    body: exact16MiB
                )
            }
            if req.percentEncodedPath.hasSuffix("/over-cap") {
                return .init(
                    statusCode: 200,
                    headers: ["Content-Type": "image/png"],
                    body: over16MiB
                )
            }
            if req.percentEncodedPath.hasSuffix("/partial-206") {
                return .init(
                    statusCode: 206,
                    headers: ["Content-Type": "image/png"],
                    body: Data([0x01])
                )
            }
            return .init(
                statusCode: 404,
                headers: ["Content-Type": "application/json"],
                body: Data(
                    #"{"ok":false,"error":{"code":"media_gone","message":"Rewritten file","retryable":false,"details":null}}"#
                        .utf8
                )
            )
        }

        let ok = try await LensEndpointBuilder.executeMedia(
            LensEndpointBuilder.media(blockId: blockId, mediaId: "ok-png"),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(ok.mimeType, "image/png")
        XCTAssertEqual(ok.data.count, 4)

        let cap = try await LensEndpointBuilder.executeMedia(
            LensEndpointBuilder.media(blockId: blockId, mediaId: "exact-cap"),
            baseURL: baseURL,
            session: session,
            decoder: decoder
        )
        XCTAssertEqual(cap.mimeType, "text/plain")
        XCTAssertEqual(cap.data.count, LensMediaPolicy.maxMediaBytes)

        do {
            _ = try await LensEndpointBuilder.executeMedia(
                LensEndpointBuilder.media(blockId: blockId, mediaId: "svg-attack"),
                baseURL: baseURL,
                session: session,
                decoder: decoder
            )
            XCTFail("Expected SVG rejection")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.statusCode, 415)
            XCTAssertEqual(err.code, "unsupported_media_type")
        }

        do {
            _ = try await LensEndpointBuilder.executeMedia(
                LensEndpointBuilder.media(blockId: blockId, mediaId: "over-cap"),
                baseURL: baseURL,
                session: session,
                decoder: decoder
            )
            XCTFail("Expected 16 MiB cap rejection")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.statusCode, 413)
            XCTAssertEqual(err.code, "media_too_large")
        }

        do {
            _ = try await LensEndpointBuilder.executeMedia(
                LensEndpointBuilder.media(blockId: blockId, mediaId: "partial-206"),
                baseURL: baseURL,
                session: session,
                decoder: decoder
            )
            XCTFail("Expected strict HTTP 200 check")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.statusCode, 206)
        }

        do {
            _ = try await LensEndpointBuilder.executeMedia(
                LensEndpointBuilder.media(blockId: blockId, mediaId: "missing"),
                baseURL: baseURL,
                session: session,
                decoder: decoder
            )
            XCTFail("Expected 404 media_gone")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.statusCode, 404)
            XCTAssertEqual(err.code, "media_gone")
        }
    }

    // MARK: - Live Loopback End-to-End Check Against BridgeTransport Actor

    func testBridgeTransportExtensionOverLocalLoopback() async throws {
        let server = try LoopbackHTTPStub()
        defer { server.stop() }
        let port = try await server.start()

        let transport = BridgeTransport(
            baseURLString: "http://127.0.0.1:\(port)",
            platformTag: "macos",
            clientName: "rex-mac-test"
        )
        let blockId = "block:019af8a0-2001-7000-8000-000000000001"

        let lineage = try await transport.fetchLineage(blockId: blockId)
        XCTAssertEqual(lineage.host.name, "my-mac")
        XCTAssertEqual(lineage.blockId, blockId)

        let renamed = try await transport.renameBlock(blockId: blockId, label: "Lens QA")
        XCTAssertEqual(renamed.label, "Lens QA")

        let media = try await transport.fetchMediaData(
            blockId: blockId,
            mediaId: DemoLensDataProvider.sampleDashboardMediaID
        )
        XCTAssertEqual(media.mimeType, "image/png")
        XCTAssertEqual(
            Array(media.data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let lastPaths = server.capturedTargets()
        XCTAssertTrue(
            lastPaths.contains(
                "GET /api/blocks/block%3A019af8a0-2001-7000-8000-000000000001/lineage")
        )
        XCTAssertTrue(
            lastPaths.contains(
                "POST /api/blocks/block%3A019af8a0-2001-7000-8000-000000000001/rename")
        )
    }

    // MARK: - DemoLensDataProvider & Programmatic PNG Validity

    func testDemoLensDataProviderAndRealPNGDecoding() async throws {
        let demo = DemoLensDataProvider()
        let blockId = "block:019af8a0-2001-7000-8000-000000000001"

        let lineage = try await demo.fetchLineage(blockId: blockId)
        XCTAssertEqual(lineage.runs.count, 2)
        XCTAssertEqual(lineage.runs[0].name, "checkout-train-3")
        XCTAssertEqual(lineage.runs[0].phases.map(\.title), ["Review", "Fix", "Merge", "Verify"])
        XCTAssertEqual(lineage.runs[0].phases.map(\.total), [5, 1, 2, 3])
        let verifyPlays = try XCTUnwrap(
            lineage.runs[0].phases[3].stages.first { $0.label == "verify:flows" }
        )
        XCTAssertEqual(verifyPlays.verdict, "pass-with-defects")

        // Shell pane stays honest & empty
        let shellLineage = try await demo.fetchLineage(
            blockId: "block:019af8a0-2004-7000-8000-000000000004"
        )
        XCTAssertTrue(shellLineage.runs.isEmpty)
        XCTAssertTrue(shellLineage.agents.isEmpty)

        // Programmatic PNG has valid signature and decodes cleanly in ImageIO
        let png = try await demo.fetchMediaData(
            blockId: blockId,
            mediaId: DemoLensDataProvider.sampleDashboardMediaID
        )
        XCTAssertEqual(png.mimeType, "image/png")
        XCTAssertEqual(Array(png.data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        #if canImport(ImageIO)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(png.data as CFData, nil))
            let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(cgImage.width, 640)
            XCTAssertEqual(cgImage.height, 360)
        #endif

        let overflow = try await demo.fetchMediaData(
            blockId: blockId,
            mediaId: DemoLensDataProvider.sampleOverflowMediaID
        )
        XCTAssertEqual(overflow.mimeType, "text/plain")
        XCTAssertTrue(String(decoding: overflow.data, as: UTF8.self).contains("80 passed"))

        let branchDiff = try await demo.fetchExtendedDiff(
            blockId: blockId,
            mode: "branch",
            base: "origin/main"
        )
        XCTAssertEqual(branchDiff.mode, "branch")
        XCTAssertEqual(branchDiff.files.first?.path, "openai/blackbox_vector_export.py")
        XCTAssertNotNil(branchDiff.files.first?.fileId)
        XCTAssertNotNil(branchDiff.files.first?.patchHash)

        let workingDiff = try await demo.fetchExtendedDiff(blockId: blockId, mode: "working")
        XCTAssertEqual(workingDiff.mode, "working")
        XCTAssertLessThan(workingDiff.files.count, branchDiff.files.count)
    }

    // MARK: - §3.5 CSS Custom Property Parity Across All 4 Themes

    func testLensCSSVariablesMatchRexThemeAcrossAllThemes() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RexCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // RexCore
            .deletingLastPathComponent()  // shared
            .deletingLastPathComponent()  // repo root

        let cssURL = repoRoot.appendingPathComponent("macos/RexMac/Lens/web/lens.css")
        let css = try String(contentsOf: cssURL, encoding: .utf8)

        let regex = try NSRegularExpression(pattern: #"--rex-[a-z0-9-]+"#)
        let matches = regex.matches(in: css, range: NSRange(css.startIndex..., in: css))
        let referencedVars = Set(
            matches.compactMap { match -> String? in
                Range(match.range, in: css).map { String(css[$0]) }
            }
        )
        XCTAssertFalse(referencedVars.isEmpty, "Expected lens.css to reference --rex-* variables")

        for themeID in RexThemeID.allCases {
            let theme = RexTheme.resolve(themeID)
            let provided = theme.cssVariables
            for (key, value) in provided {
                XCTAssertTrue(
                    RexTheme.isValidCSSHex(value),
                    "Theme \(themeID.rawValue) key \(key) has non-hex value '\(value)'"
                )
            }
            let missing = referencedVars.subtracting(provided.keys).sorted()
            XCTAssertTrue(
                missing.isEmpty,
                "Theme \(themeID.rawValue) is missing CSS vars referenced by lens.css: \(missing)"
            )
        }
    }

    // MARK: - §3.4 Zero Dangerous Web Sinks Static Guard

    func testLensWebBundleContainsZeroDangerousSinks() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let webDir = repoRoot.appendingPathComponent("macos/RexMac/Lens/web")
        let files = ["index.html", "lens.css", "lens.js"]
        let forbidden = [
            "innerHTML",
            "outerHTML",
            "insertAdjacentHTML",
            "document.write",
            "eval(",
            "new Function",
            ".focus(",
        ]

        for name in files {
            let content = try String(
                contentsOf: webDir.appendingPathComponent(name),
                encoding: .utf8
            )
            for needle in forbidden {
                XCTAssertFalse(
                    content.contains(needle),
                    "Forbidden token '\(needle)' found in macos/RexMac/Lens/web/\(name)"
                )
            }
        }
    }
}

// MARK: - Minimal Loopback HTTP Stub (`NWListener` on 127.0.0.1:0)

private final class LoopbackHTTPStub: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "rex.test.loopback")
    private let lock = NSLock()
    private var targets: [String] = []
    private let samplePNG = DemoPNGGenerator.makeVerificationCardPNG(width: 64, height: 48)

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 0)
        self.listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        return try await withCheckedThrowingContinuation { cont in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let port = self?.listener.port?.rawValue, resumed.claim() {
                        cont.resume(returning: port)
                    }
                case .failed(let err):
                    if resumed.claim() {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    func capturedTargets() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return targets
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else {
                conn.cancel()
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            let firstLine = text.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.count > 0 ? String(parts[0]) : "GET"
            let path = parts.count > 1 ? String(parts[1]) : "/"
            let target = "\(method) \(path)"

            self.lock.lock()
            self.targets.append(target)
            self.lock.unlock()

            let (contentType, body): (String, Data)
            if path.hasSuffix("/lineage") {
                contentType = "application/json"
                body = Data(
                    #"{"ok":true,"protocolVersion":"rex-bridge.v1","blockId":"block:019af8a0-2001-7000-8000-000000000001","etag":"W/\"lb1\"","generatedAt":"2026-12-08T18:00:00Z","host":{"name":"my-mac"},"root":null,"runs":[],"agents":[],"previousAgents":[],"truncated":false}"#
                        .utf8
                )
            } else if path.hasSuffix("/rename") {
                contentType = "application/json"
                body = Data(
                    #"{"ok":true,"blockId":"block:019af8a0-2001-7000-8000-000000000001","label":"Lens QA"}"#
                        .utf8
                )
            } else if path.contains("/media/") {
                contentType = "image/png"
                body = self.samplePNG
            } else {
                contentType = "application/json"
                body = Data(#"{"ok":false}"#.utf8)
            }

            let head =
                "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var wire = Data(head.utf8)
            wire.append(body)
            conn.send(
                content: wire,
                completion: .contentProcessed { _ in
                    conn.cancel()
                }
            )
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flag { return false }
        flag = true
        return true
    }
}
