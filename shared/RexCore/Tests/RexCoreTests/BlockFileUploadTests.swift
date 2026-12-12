import Foundation
import XCTest

@testable import RexCore

// MARK: - URLProtocol Stub

private final class UploadStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Recorded: Sendable {
        let method: String
        let url: URL
        let contentType: String?
    }

    struct Reply: Sendable {
        let statusCode: Int
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply(statusCode: 500, body: Data())
    nonisolated(unsafe) private static var recorded: [Recorded] = []

    static func install(_ next: Reply) {
        lock.lock()
        defer { lock.unlock() }
        reply = next
        recorded = []
    }

    static func requests() -> [Recorded] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "http://stub.local")!
        let entry = Recorded(
            method: request.httpMethod ?? "GET",
            url: url,
            contentType: request.value(forHTTPHeaderField: "Content-Type")
        )

        Self.lock.lock()
        Self.recorded.append(entry)
        let current = Self.reply
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: url,
            statusCode: current.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: current.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Tests

final class BlockFileUploadTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:7460")!

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func writeTempFile(named name: String, bytes: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("block-file-upload-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 0x5A, count: bytes).write(to: url)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return url
    }

    private func makeBlock(supportsGuestTyping: Bool?) -> BlockSummary {
        BlockSummary(
            blockId: "herdr:t3d0",
            sessionId: "herdr:s1",
            windowId: "herdr:w1",
            sessionLabel: "rex-app",
            windowLabel: "main",
            title: "claude",
            agent: .claude,
            agentApp: "claude",
            state: .idle,
            blockedKind: nil,
            progress: nil,
            lastWords: "",
            cwd: "/tmp",
            repo: nil,
            branch: nil,
            dirty: false,
            diffAdded: 0,
            diffRemoved: 0,
            ports: [],
            hasTranscript: false,
            transcriptProfile: nil,
            voiceAttached: false,
            lastExit: nil,
            mode2004: true,
            cols: 80,
            rows: 24,
            ownerClientId: nil,
            pinned: false,
            muted: false,
            unread: false,
            unreadCount: 0,
            updatedAt: "2026-12-10T00:00:00Z",
            prompt: nil,
            elevatedChildStatus: false,
            flavor: "terminal",
            backend: "herdr",
            supportsGuestTyping: supportsGuestTyping
        )
    }

    // MARK: Request building

    func testRequestUsesSendStylePathEncodingAndRawBodyHeaders() throws {
        let request = try BlockFileUploadRequest.make(
            baseURL: baseURL,
            blockId: "herdr:t3d0",
            fileName: "IMG_0012.png",
            contentType: "image/png"
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString,
            "http://127.0.0.1:7460/api/blocks/herdr%3At3d0/files?name=IMG_0012.png"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertGreaterThanOrEqual(request.timeoutInterval, 120)
        XCTAssertNil(request.httpBody, "Body is streamed from the file, never inlined")
    }

    func testFileNamesWithSpacesUnicodeSlashesAndPlusArePercentEncoded() throws {
        let cases: [(String, String)] = [
            ("my photo.jpg", "my%20photo.jpg"),
            ("résumé 📄.pdf", "r%C3%A9sum%C3%A9%20%F0%9F%93%84.pdf"),
            ("a/b\\c.txt", "a%2Fb%5Cc.txt"),
            ("1+1=2&x?.md", "1%2B1%3D2%26x%3F.md"),
            ("#hash%.log", "%23hash%25.log"),
        ]

        for (name, expected) in cases {
            let request = try BlockFileUploadRequest.make(
                baseURL: baseURL,
                blockId: "block:019af8a0-2001-7000-8000-000000000001",
                fileName: name,
                contentType: "application/octet-stream"
            )
            let query = try XCTUnwrap(request.url?.query(percentEncoded: true))
            XCTAssertEqual(query, "name=\(expected)", "encoding of \(name)")

            let components = try XCTUnwrap(
                URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)
            )
            XCTAssertEqual(components.queryItems?.first?.value, name, "round trip of \(name)")
            XCTAssertEqual(
                components.percentEncodedPath,
                "/api/blocks/block%3A019af8a0-2001-7000-8000-000000000001/files"
            )
        }
    }

    func testContentTypeFromExtensionFallsBackToOctetStream() {
        XCTAssertEqual(BlockFileUploadPolicy.contentType(forFileName: "a.png"), "image/png")
        XCTAssertEqual(BlockFileUploadPolicy.contentType(forFileName: "a.JPG"), "image/jpeg")
        XCTAssertEqual(BlockFileUploadPolicy.contentType(forFileName: "a.pdf"), "application/pdf")
        XCTAssertEqual(
            BlockFileUploadPolicy.contentType(forFileName: "Makefile"),
            "application/octet-stream"
        )
        XCTAssertEqual(
            BlockFileUploadPolicy.contentType(forFileName: "x.zzzunknown"),
            "application/octet-stream"
        )
    }

    // MARK: Response decoding and error mapping

    func testDecodesSuccessReply() throws {
        let body = Data(
            #"{"ok":true,"blockId":"herdr:t3d0","name":"IMG_0012-1.png","bytes":123456,"path":"/Users/dev/.local/state/herdr-core/default/files/t3d0/IMG_0012-1.png"}"#
                .utf8
        )
        let reply = try BlockFileUploadRequest.decodeResponse(statusCode: 200, data: body)

        XCTAssertEqual(reply.blockId, "herdr:t3d0")
        XCTAssertEqual(reply.name, "IMG_0012-1.png")
        XCTAssertEqual(reply.bytes, 123_456)
        XCTAssertEqual(
            reply.path,
            "/Users/dev/.local/state/herdr-core/default/files/t3d0/IMG_0012-1.png"
        )
    }

    func testErrorEnvelopesMapToCodesAndShortReasons() {
        let cases: [(Int, String, String)] = [
            (400, "invalid_request", "Bridge rejected it"),
            (404, "not_found", "Session is gone"),
            (413, "payload_too_large", "Too large (64 MB max)"),
            (502, "rex_unavailable", "Mac could not save it"),
        ]

        for (status, code, reason) in cases {
            let body = Data(
                #"{"ok":false,"error":{"code":"\#(code)","message":"m","retryable":false,"details":null}}"#
                    .utf8
            )
            XCTAssertThrowsError(
                try BlockFileUploadRequest.decodeResponse(statusCode: status, data: body)
            ) { error in
                let apiError = error as? RexAPIError
                XCTAssertEqual(apiError?.statusCode, status)
                XCTAssertEqual(apiError?.code, code)
                XCTAssertEqual(BlockFileUploadPolicy.failureReason(for: error), reason)
            }
        }
    }

    func testBareHTTPErrorsAndBadBodiesStillMap() {
        XCTAssertThrowsError(
            try BlockFileUploadRequest.decodeResponse(statusCode: 413, data: Data("too big".utf8))
        ) { error in
            XCTAssertEqual((error as? RexAPIError)?.code, "payload_too_large")
        }

        XCTAssertThrowsError(
            try BlockFileUploadRequest.decodeResponse(statusCode: 503, data: Data())
        ) { error in
            XCTAssertEqual((error as? RexAPIError)?.code, "http_503")
            XCTAssertEqual((error as? RexAPIError)?.retryable, true)
            XCTAssertEqual(BlockFileUploadPolicy.failureReason(for: error), "Bridge error")
        }

        XCTAssertThrowsError(
            try BlockFileUploadRequest.decodeResponse(statusCode: 200, data: Data("{}".utf8))
        ) { error in
            XCTAssertEqual((error as? RexAPIError)?.code, "decode_error")
        }
    }

    func testTransportErrorMapping() {
        let cancelled = BlockFileUploader.mapTransportError(URLError(.cancelled))
        XCTAssertTrue(cancelled is CancellationError)

        let timedOut = BlockFileUploader.mapTransportError(URLError(.timedOut))
        XCTAssertEqual((timedOut as? RexAPIError)?.code, "timed_out")
        XCTAssertEqual(BlockFileUploadPolicy.failureReason(for: timedOut), "Timed out")

        let offline = BlockFileUploader.mapTransportError(URLError(.notConnectedToInternet))
        XCTAssertEqual((offline as? RexAPIError)?.code, "network_error")
    }

    // MARK: End to end through URLSession

    func testUploadStreamsFileAndDecodesReply() async throws {
        UploadStubURLProtocol.install(
            .init(
                statusCode: 200,
                body: Data(
                    #"{"ok":true,"blockId":"herdr:t3d0","name":"notes.txt","bytes":2048,"path":"/tmp/files/t3d0/notes.txt"}"#
                        .utf8
                )
            )
        )
        let fileURL = try writeTempFile(named: "notes.txt", bytes: 2048)
        let uploader = BlockFileUploader(baseURL: baseURL, session: makeStubSession())

        let reply = try await uploader.upload(
            blockId: "herdr:t3d0",
            fileURL: fileURL,
            fileName: "notes.txt",
            contentType: "text/plain",
            progress: { _ in }
        )

        XCTAssertEqual(reply.path, "/tmp/files/t3d0/notes.txt")
        let recorded = UploadStubURLProtocol.requests()
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.method, "POST")
        XCTAssertEqual(recorded.first?.contentType, "text/plain")
        XCTAssertEqual(
            recorded.first?.url.absoluteString,
            "http://127.0.0.1:7460/api/blocks/herdr%3At3d0/files?name=notes.txt"
        )
    }

    func testOversizedFileFailsBeforeAnyRequest() async throws {
        UploadStubURLProtocol.install(.init(statusCode: 200, body: Data()))
        let fileURL = try writeTempFile(
            named: "big.bin",
            bytes: BlockFileUploadPolicy.maxBytes + 1
        )
        let uploader = BlockFileUploader(baseURL: baseURL, session: makeStubSession())

        do {
            _ = try await uploader.upload(
                blockId: "herdr:t3d0",
                fileURL: fileURL,
                fileName: "big.bin",
                contentType: "application/octet-stream",
                progress: { _ in }
            )
            XCTFail("Expected payload_too_large")
        } catch let error as RexAPIError {
            XCTAssertEqual(error.code, "payload_too_large")
        }
        XCTAssertTrue(UploadStubURLProtocol.requests().isEmpty)
    }

    // MARK: Capability gating

    func testAttachIsOfferedOnlyWithCapabilityOrDemoAndInputAllowed() {
        let typable = makeBlock(supportsGuestTyping: nil)
        let herdrTypable = makeBlock(supportsGuestTyping: true)
        let readOnly = makeBlock(supportsGuestTyping: false)
        let withCap = ["lens", BlockFileUploadPolicy.capability]

        XCTAssertTrue(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .bridge,
                capabilities: withCap,
                block: typable
            )
        )
        XCTAssertTrue(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .bridge,
                capabilities: withCap,
                block: herdrTypable
            )
        )
        XCTAssertFalse(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .bridge,
                capabilities: ["lens"],
                block: typable
            )
        )
        XCTAssertFalse(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .bridge, capabilities: nil, block: typable)
        )
        XCTAssertFalse(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .bridge,
                capabilities: withCap,
                block: readOnly
            )
        )
        XCTAssertTrue(
            BlockFileUploadPolicy.isAttachAvailable(mode: .demo, capabilities: nil, block: typable)
        )
        XCTAssertFalse(
            BlockFileUploadPolicy.isAttachAvailable(
                mode: .direct,
                capabilities: withCap,
                block: typable
            )
        )
    }

    func testDemoTransportAdvertisesAndFakesUploads() async throws {
        let demo = DemoOfflineTransport()
        let health = try await demo.fetchHealth()
        XCTAssertTrue(
            BlockFileUploadPolicy.bridgeSupportsUploads(capabilities: health.capabilities))

        let fileURL = try writeTempFile(named: "shot.png", bytes: 64)
        let fractions = FractionLog()
        let reply = try await demo.uploadBlockFile(
            blockId: "herdr:t3d0",
            fileURL: fileURL,
            fileName: "shot.png",
            contentType: "image/png",
            progress: { fractions.append($0) }
        )

        XCTAssertEqual(reply.path, "/demo/files/shot.png")
        XCTAssertEqual(reply.bytes, 64)
        XCTAssertEqual(fractions.values.last, 1)
    }

    // MARK: Draft editing

    func testInsertAddsSeparatorOnlyAfterAWord() {
        XCTAssertEqual(ComposerDraftEditor.inserting(token: "/p/a.png", into: ""), "/p/a.png ")
        XCTAssertEqual(
            ComposerDraftEditor.inserting(token: "/p/a.png", into: "look"),
            "look /p/a.png "
        )
        XCTAssertEqual(
            ComposerDraftEditor.inserting(token: "/p/a.png", into: "look "),
            "look /p/a.png "
        )
        XCTAssertEqual(
            ComposerDraftEditor.inserting(token: "/p/a.png", into: "look\n"),
            "look\n/p/a.png "
        )
    }

    func testRemoveTakesOutTheTokenAndOneSpaceOnly() {
        let draft = ComposerDraftEditor.inserting(token: "/p/a.png", into: "look at")
        XCTAssertEqual(ComposerDraftEditor.removing(token: "/p/a.png", from: draft), "look at ")

        let edited = "compare /p/a.png with /p/b.png please"
        XCTAssertEqual(
            ComposerDraftEditor.removing(token: "/p/a.png", from: edited),
            "compare with /p/b.png please"
        )
        XCTAssertEqual(
            ComposerDraftEditor.removing(token: "/p/b.png", from: "x /p/b.png"),
            "x"
        )
    }

    func testRemoveIgnoresPartialMatchesAndMissingTokens() {
        XCTAssertEqual(
            ComposerDraftEditor.removing(token: "/p/a.png", from: "/p/a.png.bak only"),
            "/p/a.png.bak only"
        )
        XCTAssertEqual(
            ComposerDraftEditor.removing(token: "/p/a.png", from: "Nathan deleted it"),
            "Nathan deleted it"
        )
    }

    func testTokenEscapesSpacesLikeTerminalDragAndDrop() {
        XCTAssertEqual(ComposerDraftEditor.token(forPath: "/p/a.png"), "/p/a.png")
        XCTAssertEqual(
            ComposerDraftEditor.token(forPath: "/p/My File (1).png"),
            #"/p/My\ File\ \(1\).png"#
        )

        let token = ComposerDraftEditor.token(forPath: "/p/My File.png")
        let draft = ComposerDraftEditor.inserting(token: token, into: "see")
        XCTAssertEqual(ComposerDraftEditor.removing(token: token, from: draft), "see ")
    }

    // MARK: Naming

    /// iOS and Android read the same cases, so the two composers cannot drift apart again.
    func testTokenMatchesSharedDraftPathVectors() throws {
        struct VectorFile: Decodable {
            struct Vector: Decodable {
                let name: String
                let path: String
                let token: String
            }

            let vectors: [Vector]
        }

        let vectorURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RexCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // RexCore
            .deletingLastPathComponent()  // shared
            .appendingPathComponent("wire-vectors/draft-path-token.json")
        guard FileManager.default.fileExists(atPath: vectorURL.path) else {
            throw XCTSkip("shared/wire-vectors/draft-path-token.json not present in checkout")
        }

        let file = try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: vectorURL))
        XCTAssertEqual(file.vectors.count, 8)

        for vector in file.vectors {
            XCTAssertEqual(
                ComposerDraftEditor.token(forPath: vector.path),
                vector.token,
                vector.name
            )
        }
    }

    func testDraftEditsReplayOntoAnotherBase() {
        let insert = ComposerDraftEdit.insert(token: "/p/a.png")
        let remove = ComposerDraftEdit.remove(token: "/p/a.png")

        // Dictation's base is the draft from before the spoken words.
        let rebased = insert.applied(to: "fix this")
        XCTAssertEqual(rebased, "fix this /p/a.png ")
        XCTAssertEqual(remove.applied(to: rebased), "fix this ")
        XCTAssertEqual(remove.applied(to: "never had it"), "never had it")
    }

    func testPickedPhotoNamesKeepOriginalsAndReplaceGeneratedOnes() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let date = Date(timeIntervalSince1970: 1_796_000_000)

        XCTAssertEqual(
            AttachmentNaming.pickedPhotoName(receivedName: "IMG_0012.jpeg", date: date),
            "IMG_0012.jpeg"
        )
        XCTAssertEqual(
            AttachmentNaming.pickedPhotoName(
                receivedName: "3F2504E0-4F89-11D3-9A0C-0305E82C3301.jpeg",
                date: date,
                timeZone: utc
            ),
            "photo-20261130-005320.jpg"
        )
        XCTAssertEqual(
            AttachmentNaming.pickedPhotoName(receivedName: nil, date: date, timeZone: utc),
            "photo-20261130-005320.jpg"
        )
        XCTAssertEqual(
            AttachmentNaming.pickedPhotoName(
                receivedName: "a1b2c3d4e5f60718293a.mov",
                date: date,
                timeZone: utc
            ),
            "photo-20261130-005320.mov"
        )
    }
}

private final class FractionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []

    var values: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func append(_ value: Double) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(value)
    }
}
