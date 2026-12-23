import Foundation
import RexCore
import RexTerminalKit
import XCTest

@testable import RexWire

// MARK: - Deterministic PRNG for Random Chunk-Partition Invariance

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound + 1)
        return range.lowerBound + Int(next() % span)
    }
}

// MARK: - Mock Ownership Transport

private actor MockOwnershipTransport: OwnershipTransport {
    enum RecordedCall: Equatable, Sendable {
        case resize(sessionId: String, blockId: String, grid: TerminalGrid)
        case own(sessionId: String, blockIds: [String], mode: RexClaimMode)
        case disown(sessionId: String, blockIds: [String])
    }

    var currentClientId: String?
    private(set) var calls: [RecordedCall] = []
    var nextOwnerMap: [String: String?] = [:]

    init(clientId: String? = "client:mac-self") {
        self.currentClientId = clientId
    }

    func setClientId(_ id: String?) {
        currentClientId = id
    }

    func setNextOwners(_ map: [String: String?]) {
        nextOwnerMap = map
    }

    func resetCalls() {
        calls.removeAll()
    }

    func terminalResize(sessionId: String, blockId: String, grid: TerminalGrid) async throws {
        calls.append(.resize(sessionId: sessionId, blockId: blockId, grid: grid))
    }

    func ownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs,
        mode: RexClaimMode
    ) async throws -> [String: String?] {
        calls.append(.own(sessionId: sessionId, blockIds: blockIds.array, mode: mode))
        return nextOwnerMap
    }

    func disownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs
    ) async throws -> [String: String?] {
        calls.append(.disown(sessionId: sessionId, blockIds: blockIds.array))
        return nextOwnerMap
    }
}

// MARK: - Golden Framer Vector Schema

private struct GoldenVectorFile: Decodable {
    let schemaVersion: Int
    let defaultMaxApcBytes: Int
    let vectors: [GoldenVector]
}

private struct GoldenVector: Decodable {
    let name: String
    let nonces: [String]
    let initialPhase: String
    let maxApcBytes: Int?
    let inputBase64: String
    let partitions: [[Int]]
    let expected: Expected

    struct Expected: Decodable {
        let phase: String
        let bytesConsumed: String
        let sawGhostsnpMagic: Bool
        let vtBase64: String
        let events: [JSONValue]
        let protocolViolation: Bool
    }
}

// MARK: - Test Suite

final class RexWireTests: XCTestCase {
    // MARK: 1. Handshake Binary Codec & Reject Codes

    func testDataHandshakeWelcomeAndExactRejectCodes() throws {
        // Verify exact rev-37 reject codes — especially 0x04 = rateLimited and 0x06 = internalError!
        let expectedMap: [(UInt8, RexDataRejectReason)] = [
            (0x01, .badOrExpiredTicketOrToken),
            (0x02, .duplicateStream),
            (0x03, .closedOrUndercount),
            (0x04, .rateLimited),
            (0x05, .malformedOrOvercount),
            (0x06, .internalError),
            (0x07, .wrongSubprotocol),
        ]

        for (code, expectedReason) in expectedMap {
            let decoded = try RexDataHandshakeCodec.decode(Data([0x82, code]))
            XCTAssertEqual(decoded, .reject(RexDataReject(reasonCode: code)))
            if case .reject(let reject) = decoded {
                XCTAssertEqual(reject.reason, expectedReason, "Mismatch for reject code 0x\(code)")
            }
        }

        // Verify 32-byte WELCOME decoding (token + 3B reserved + u32le ttl + u64le nonce).
        let token = Data(0..<16)
        let ttl: UInt32 = 60_000
        let nonce: UInt64 = 0xDB71_1850_1D09_AD18

        var welcomeBytes = Data([0x81])
        welcomeBytes.append(token)
        welcomeBytes.append(contentsOf: [0x00, 0x00, 0x00])
        var ttlLE = ttl.littleEndian
        withUnsafeBytes(of: &ttlLE) { welcomeBytes.append(contentsOf: $0) }
        var nonceLE = nonce.littleEndian
        withUnsafeBytes(of: &nonceLE) { welcomeBytes.append(contentsOf: $0) }
        XCTAssertEqual(welcomeBytes.count, 32)

        let decodedWelcome = try RexDataHandshakeCodec.decode(welcomeBytes)
        XCTAssertEqual(
            decodedWelcome,
            .welcome(RexDataWelcome(reconnectToken: token, resumeTtlMs: ttl, channelNonce: nonce))
        )

        // Chunk-invariant 1-byte feeding with coalesced post-WELCOME trailing bytes.
        var streamDecoder = RexDataHandshakeDecoder()
        let trailingPayload = Data("GHOSTSNP\u{01}\u{02}".utf8)
        let combined = welcomeBytes + trailingPayload
        var gotResult: (RexDataHandshake, Data)?
        for idx in 0..<combined.count {
            let byte = Data([combined[idx]])
            if gotResult == nil, let res = try streamDecoder.feed(byte) {
                let remaining = Data(combined[(idx + 1)...])
                gotResult = (res.handshake, res.trailing + remaining)
                break
            }
        }
        XCTAssertEqual(gotResult?.0, decodedWelcome)
        XCTAssertEqual(gotResult?.1, trailingPayload)

        // Zero channel_nonce must be rejected.
        var zeroNonceWelcome = welcomeBytes.prefix(24)
        zeroNonceWelcome.append(contentsOf: [UInt8](repeating: 0, count: 8))
        XCTAssertThrowsError(try RexDataHandshakeCodec.decode(Data(zeroNonceWelcome)))

        // HELLO (17 B) and RESUME (25 B) encoders + base64url ticket decoding.
        let b64url = token.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let decodedTicket = try RexDataHandshakeCodec.decodeBase64UrlTicket(b64url)
        XCTAssertEqual(decodedTicket, token)

        let hello = try RexDataHandshakeCodec.encodeHello(ticket: token)
        XCTAssertEqual(hello.count, 17)
        XCTAssertEqual(hello[0], 0x01)
        XCTAssertEqual(Data(hello[1..<17]), token)

        let resumeOffset: UInt64 = 0x0102_0304_0506_0708
        let resume = try RexDataHandshakeCodec.encodeResume(
            reconnectToken: token,
            bytesConsumed: resumeOffset
        )
        XCTAssertEqual(resume.count, 25)
        XCTAssertEqual(resume[0], 0x02)
        XCTAssertEqual(Data(resume[1..<17]), token)
        XCTAssertEqual(Array(resume[17..<25]), [0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
    }

    // MARK: 2. Shared Golden Framer Vectors (14 Vectors across All Partitions)

    func testSharedGoldenFramerVectorsAcrossPartitions() throws {
        let worktreeVectorURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RexCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // RexCore
            .deletingLastPathComponent()  // shared
            .appendingPathComponent("wire-vectors/terminal-framer.json")

        let mainRepoFallbackURL = URL(
            fileURLWithPath:
                "/Users/dev/Developer/proj/rex-app/shared/wire-vectors/terminal-framer.json"
        )

        let vectorURL: URL
        if FileManager.default.fileExists(atPath: worktreeVectorURL.path) {
            vectorURL = worktreeVectorURL
        } else if FileManager.default.fileExists(atPath: mainRepoFallbackURL.path) {
            vectorURL = mainRepoFallbackURL
        } else {
            throw XCTSkip("shared/wire-vectors/terminal-framer.json not present in checkout")
        }

        let rawData = try Data(contentsOf: vectorURL)
        let file = try JSONDecoder().decode(GoldenVectorFile.self, from: rawData)
        XCTAssertEqual(file.vectors.count, 14)

        var rng = SplitMix64(seed: 0xC0FFEE_2026)

        for vector in file.vectors {
            let input = try XCTUnwrap(Data(base64Encoded: vector.inputBase64), vector.name)
            let expectedVT = try XCTUnwrap(
                Data(base64Encoded: vector.expected.vtBase64), vector.name)
            let expectedBytes = try XCTUnwrap(UInt64(vector.expected.bytesConsumed), vector.name)
            let nonces = Set(try vector.nonces.map { try XCTUnwrap(UInt64($0)) })
            let initialPhase: TerminalStreamFramer.Phase =
                vector.initialPhase == "live" ? .live : .seeking
            let maxApc = vector.maxApcBytes ?? file.defaultMaxApcBytes

            var partitionPlans: [[Int]] =
                [
                    [max(1, input.count)],  // single shot
                    [1],
                    [2],
                    [3],
                    [7],
                ] + vector.partitions

            // Add 10 random partitions per vector.
            for _ in 0..<10 {
                var sizes: [Int] = []
                var remaining = input.count
                while remaining > 0 {
                    let step = rng.nextInt(in: 1...max(1, min(19, remaining)))
                    sizes.append(step)
                    remaining -= step
                }
                partitionPlans.append(sizes)
            }

            for plan in partitionPlans {
                var framer = TerminalStreamFramer(
                    nonces: nonces,
                    initialPhase: initialPhase,
                    maxApcBytes: maxApc
                )
                var actualVT = Data()
                var actualAPCs: [RexTerminalAPC] = []
                var sawViolationOutput = false

                for chunk in splitRepeating(input, sizes: plan) {
                    for out in framer.feed(chunk) {
                        switch out {
                        case .vt(let data):
                            actualVT.append(data)
                        case .apc(let apc):
                            actualAPCs.append(apc)
                        case .protocolViolation:
                            sawViolationOutput = true
                        case .snapshot:
                            XCTFail("Unexpected snapshot output when captureSnapshot=false")
                        }
                    }
                }

                XCTAssertEqual(framer.phase.rawValue, vector.expected.phase, vector.name)
                XCTAssertEqual(framer.bytesConsumed, expectedBytes, vector.name)
                XCTAssertEqual(
                    framer.sawGhostsnpMagic, vector.expected.sawGhostsnpMagic, vector.name)
                XCTAssertEqual(actualVT, expectedVT, vector.name)
                XCTAssertEqual(
                    framer.protocolViolation, vector.expected.protocolViolation, vector.name)
                XCTAssertEqual(sawViolationOutput, vector.expected.protocolViolation, vector.name)
                XCTAssertEqual(actualAPCs.count, vector.expected.events.count, vector.name)

                for (apc, expectedJSON) in zip(actualAPCs, vector.expected.events) {
                    let expectedType = expectedJSON["type"]?.stringValue
                    switch apc {
                    case .resize(let r):
                        XCTAssertEqual(expectedType, "resize", vector.name)
                        XCTAssertEqual(r.cols, expectedJSON["cols"]?.intValue, vector.name)
                        XCTAssertEqual(r.rows, expectedJSON["rows"]?.intValue, vector.name)
                        XCTAssertEqual(
                            r.cellWidthPx, expectedJSON["cell_width_px"]?.intValue, vector.name)
                        XCTAssertEqual(
                            r.cellHeightPx, expectedJSON["cell_height_px"]?.intValue, vector.name)
                        XCTAssertEqual(r.owner, expectedJSON["owner"]?.stringValue, vector.name)
                    case .theme(let t):
                        XCTAssertEqual(expectedType, "theme", vector.name)
                        XCTAssertEqual(t.scheme, expectedJSON["scheme"]?.stringValue, vector.name)
                        if let expectedPad = expectedJSON["pad"]?.stringValue {
                            let parsedRaw = try JSONDecoder().decode(
                                JSONValue.self, from: t.rawJSON)
                            XCTAssertEqual(parsedRaw["pad"]?.stringValue, expectedPad, vector.name)
                        }
                    case .childExited(let exitCode):
                        XCTAssertEqual(expectedType, "child_exited", vector.name)
                        XCTAssertEqual(exitCode, expectedJSON["exit_code"]?.intValue, vector.name)
                    }
                }
            }
        }
    }

    // MARK: 3. Adversarial Framer & 50-Seed Random Chunk Invariance

    func testFramerRandomPartitionInvariance50SeedsAndAdversarialGhostsnp() {
        let nonce: UInt64 = 15_824_208_515_206_123_344
        let wrongNonce: UInt64 = 15_824_208_515_206_123_345

        var snapshotPrefix = Data("GHOSTSNP".utf8)
        // Adversarial binary content: bare ESC _, partial ESC _ rex1, right prefix + wrong nonce,
        // huge unauthenticated fake APC > MAX_APC_BYTES (must NOT charge cap before auth!).
        snapshotPrefix.append(contentsOf: [0x1B, 0x5F, 0x00, 0xFF, 0x1B, 0x5F, 0x1B, 0x5F])
        snapshotPrefix.append(Data("\u{1B}_rex1".utf8))
        snapshotPrefix.append(Data("\u{1B}_rex1;\(wrongNonce);".utf8))
        snapshotPrefix.append(Data(repeating: 0x41, count: 80_000))  // > 65,536 B unauthenticated!
        // Unterminated candidate right before the real authenticated resize APC:
        snapshotPrefix.append(
            Data("\u{1B}_rex1;0\(nonce);{\"type\":\"resize\",\"cols\":1,\"rows\":1}".utf8))
        snapshotPrefix.append(Data("\u{1B}_rex1;\(nonce);{\"partial\":true".utf8))

        let realResize = Data(
            "\u{1B}_rex1;\(nonce);{\"type\":\"resize\",\"cols\":132,\"rows\":44,\"cell_width_px\":9,\"cell_height_px\":18,\"owner\":\"client:mac\"}\u{1B}\\"
                .utf8
        )
        let liveBefore = Data("hello ".utf8)
        let forgedExit = Data(
            "\u{1B}_rex1;\(wrongNonce);{\"type\":\"child_exited\",\"exit_code\":99}\u{1B}\\".utf8
        )
        let unknownAuth = Data(
            "\u{1B}_rex1;\(nonce);{\"type\":\"future_event\",\"ok\":true}\u{1B}\\".utf8
        )
        // Verify child_exited reads `exit_code`, NOT legacy `code`.
        let legacyCodeOnly = Data(
            "\u{1B}_rex1;\(nonce);{\"type\":\"child_exited\",\"code\":77}\u{1B}\\".utf8
        )
        let realExit = Data(
            "\u{1B}_rex1;\(nonce);{\"type\":\"child_exited\",\"exit_code\":42}\u{1B}\\".utf8
        )
        let liveAfter = Data(" world\r\n".utf8)

        let fullStream =
            snapshotPrefix
            + realResize
            + liveBefore
            + forgedExit
            + unknownAuth
            + legacyCodeOnly
            + realExit
            + liveAfter

        let expectedVT = liveBefore + forgedExit + liveAfter
        let expectedAPCs: [RexTerminalAPC] = [
            .resize(
                RexResizeAPC(
                    cols: 132, rows: 44, cellWidthPx: 9, cellHeightPx: 18, owner: "client:mac")),
            .childExited(exitCode: nil),
            .childExited(exitCode: 42),
        ]

        // Fixed split widths + snapshot capture verification.
        for width in [1, 2, 7] {
            let result = runFramer(
                fullStream, nonce: nonce, captureSnapshot: true, chunkSizes: [width])
            XCTAssertEqual(result.phase, .live)
            XCTAssertTrue(result.sawMagic)
            XCTAssertEqual(result.bytesConsumed, UInt64(fullStream.count))
            XCTAssertEqual(result.vt, expectedVT)
            XCTAssertEqual(result.apcs, expectedAPCs)
            XCTAssertEqual(result.snapshot, snapshotPrefix)
            XCTAssertEqual(result.swallowed, 1)
        }

        // 50 random seeds across the entire stream (including the 80 KiB unauthenticated span).
        for seed in UInt64(1)...50 {
            var rng = SplitMix64(seed: seed * 1_000_003)
            var sizes: [Int] = []
            var offset = 0
            while offset < fullStream.count {
                // Keep small random splits near APC transitions and larger ones across the filler.
                let maxStep = (offset > 100 && offset < 79_900) ? 4_096 : 13
                let step = rng.nextInt(in: 1...min(maxStep, fullStream.count - offset))
                sizes.append(step)
                offset += step
            }

            let result = runFramer(
                fullStream, nonce: nonce, captureSnapshot: false, chunkSizes: sizes)
            XCTAssertEqual(result.phase, .live, "seed=\(seed)")
            XCTAssertEqual(result.bytesConsumed, UInt64(fullStream.count), "seed=\(seed)")
            XCTAssertEqual(result.vt, expectedVT, "seed=\(seed)")
            XCTAssertEqual(result.apcs, expectedAPCs, "seed=\(seed)")
            XCTAssertFalse(result.violation, "seed=\(seed)")
        }
    }

    func testFramerPostAuthDefault64KiBCapBoundary() {
        let nonce: UInt64 = 99
        let cap = TerminalStreamFramer.defaultMaxApcBytes
        XCTAssertEqual(cap, 65_536)

        // Exact 65,536-byte authenticated JSON body accepted.
        let prefix = "{\"type\":\"theme\",\"pad\":\""
        let suffix = "\"}"
        let exactPad = String(repeating: "a", count: cap - prefix.utf8.count - suffix.utf8.count)
        let exactBody = prefix + exactPad + suffix
        XCTAssertEqual(exactBody.utf8.count, cap)
        let exactFrame = Data("\u{1B}_rex1;\(nonce);\(exactBody)\u{1B}\\".utf8)

        // 65,537-byte authenticated JSON body flushed raw as VT.
        let overBody = prefix + exactPad + "b" + suffix
        XCTAssertEqual(overBody.utf8.count, cap + 1)
        let overFrame = Data("\u{1B}_rex1;\(nonce);\(overBody)\u{1B}\\".utf8)

        var framer = TerminalStreamFramer(channelNonce: nonce, initialPhase: .live)
        let outputs = framer.feed(exactFrame + overFrame)

        var vt = Data()
        var apcs: [RexTerminalAPC] = []
        for out in outputs {
            switch out {
            case .vt(let d): vt.append(d)
            case .apc(let a): apcs.append(a)
            default: XCTFail("Unexpected output")
            }
        }

        XCTAssertEqual(apcs.count, 1)
        XCTAssertEqual(vt, overFrame)
    }

    // MARK: 4. WSFrameCodec Tests

    func testWSFrameCodecMaskingFragmentationAndLimits() throws {
        // Verify client encoding sets FIN=1, MASK=1 and applies exact XOR key.
        let payload = Data("hello rex".utf8)
        let mask: (UInt8, UInt8, UInt8, UInt8) = (0x12, 0x34, 0x56, 0x78)
        let encoded = try WSFrameCodec.encodeText(payload, maskingKey: mask)
        XCTAssertEqual(encoded[0], 0x81)
        XCTAssertEqual(encoded[1], 0x80 | UInt8(payload.count))
        XCTAssertEqual(Array(encoded[2..<6]), [0x12, 0x34, 0x56, 0x78])
        let unmasked = Data(
            encoded[6...].enumerated().map { idx, b in
                b ^ [mask.0, mask.1, mask.2, mask.3][idx & 3]
            })
        XCTAssertEqual(unmasked, payload)

        // Verify close frame encoding preserves exact 1000 vs 1001 status code.
        for code: UInt16 in [1000, 1001] {
            let frame = try WSFrameCodec.encodeClose(
                code: code, reason: "bye", maskingKey: (0, 0, 0, 0))
            XCTAssertEqual(frame[0], 0x88)
            XCTAssertEqual(frame[1], 0x80 | 5)
            XCTAssertEqual(UInt16(frame[6]) << 8 | UInt16(frame[7]), code)
            XCTAssertEqual(String(decoding: frame[8..<11], as: UTF8.self), "bye")
        }

        // Verify fragmented text message with an interleaved server ping control frame.
        var wire = Data()
        wire.append(contentsOf: [0x01, 0x03])  // FIN=0 text "hel"
        wire.append(Data("hel".utf8))
        wire.append(contentsOf: [0x89, 0x02])  // FIN=1 ping "pi"
        wire.append(Data("pi".utf8))
        wire.append(contentsOf: [0x80, 0x02])  // FIN=1 continuation "lo"
        wire.append(Data("lo".utf8))
        wire.append(contentsOf: [0x88, 0x02, 0x03, 0xE9])  // FIN=1 close 1001

        var codec = WSFrameCodec(maxMessageBytes: 1_048_576)
        var collected: [WSMessage] = []
        for byte in wire {
            collected.append(contentsOf: try codec.decode(Data([byte])))
        }
        XCTAssertEqual(
            collected,
            [
                .ping(Data("pi".utf8)),
                .text(Data("hello".utf8)),
                .close(code: 1001, reason: ""),
            ]
        )

        // Enforce strict maxMessageBytes guard BEFORE reading body.
        var tinyCodec = WSFrameCodec(maxMessageBytes: 10)
        XCTAssertThrowsError(try tinyCodec.decode(Data([0x82, 11]))) { error in
            XCTAssertEqual(error as? WSFrameError, .messageTooLarge(length: 11, limit: 10))
        }

        // Reject masked server frames & non-zero RSV bits.
        var strictCodec = WSFrameCodec()
        XCTAssertThrowsError(try strictCodec.decode(Data([0x81, 0x80, 0, 0, 0, 0]))) { error in
            XCTAssertEqual(error as? WSFrameError, .maskedServerFrame)
        }
        var rsvCodec = WSFrameCodec()
        XCTAssertThrowsError(try rsvCodec.decode(Data([0xC1, 0x00]))) { error in
            XCTAssertEqual(error as? WSFrameError, .nonZeroReservedBits(0x40))
        }
    }

    // MARK: 5. Hello Frame Size (< 480 B) & Pre-Send JSON-Escaped Size Guard (P7)

    func testHelloFrameSizeUnder480Bytes() throws {
        let config = RexHelloConfig()
        let freshData = try config.encodeHelloFrame()
        XCTAssertLessThan(freshData.count, 480)

        let decoded = try JSONDecoder().decode(JSONValue.self, from: freshData)
        XCTAssertEqual(decoded["type"]?.stringValue, "hello")
        XCTAssertEqual(decoded["api_revision"]?.uint64Value, 37)
        XCTAssertEqual(decoded["api_min_revision"]?.uint64Value, 37)
        XCTAssertEqual(decoded["client"]?["kind"]?.stringValue, "app")
        #if os(macOS)
            XCTAssertEqual(decoded["client"]?["platform"]?.stringValue, "macos")
        #endif
        XCTAssertEqual(decoded["client"]?["name"]?.stringValue, "rex-cockpit")
        XCTAssertEqual(decoded["client"]?["version"]?.stringValue, "0.1.0")
        XCTAssertNotNil(decoded["client"]?["label"]?.stringValue)

        // With 22-char reconnect token still << 480 B.
        let resumeData = try config.encodeHelloFrame(reconnectToken: "abcdefghijklmnopqrstuv")
        XCTAssertLessThan(resumeData.count, 480)

        // Even an absurdly long host label truncates cleanly under 480 B.
        let giantLabelConfig = RexHelloConfig(label: String(repeating: "é", count: 400))
        let trimmedData = try giantLabelConfig.encodeHelloFrame(
            reconnectToken: "abcdefghijklmnopqrstuv"
        )
        XCTAssertLessThan(trimmedData.count, 480)
    }

    func testRPCPreSendChecksJSONEscapedUTF8Length() throws {
        // 256 KiB of raw ESC (0x1B) bytes JSON-escapes 6x to ~1.5 MiB (`\u001b`), exceeding 1 MiB!
        let escBurst = String(repeating: "\u{1B}", count: 200_000)
        XCTAssertLessThan(escBurst.utf8.count, RexWireModule.defaultMaxMessageBytes)

        let payload: JSONValue = .object([
            "session_id": .string("session:1"),
            "block_id": .string("block:1"),
            "args": .object(["data": .string(escBurst)]),
        ])

        XCTAssertThrowsError(
            try RexControlClient.encodeCheckedRPCFrame(
                id: "1",
                method: "com.superlogical.terminal.write",
                payload: payload,
                maxMessageBytes: RexWireModule.defaultMaxMessageBytes
            )
        ) { error in
            guard case RexWireError.messageTooLarge(let count, let limit) = error else {
                XCTFail("Expected messageTooLarge, got \(error)")
                return
            }
            XCTAssertGreaterThan(count, limit)
            XCTAssertEqual(limit, RexWireModule.defaultMaxMessageBytes)
        }

        // 128 KiB raw ESC (0x1B) bytes expands to 768 KiB + envelope < 1 MiB → succeeds!
        let safeBurst = String(
            repeating: "\u{1B}", count: RexWireModule.defaultMaxRawWriteChunkBytes)
        let safePayload: JSONValue = .object([
            "session_id": .string("session:1"),
            "block_id": .string("block:1"),
            "args": .object(["data": .string(safeBurst)]),
        ])
        let encoded = try RexControlClient.encodeCheckedRPCFrame(
            id: "2",
            method: "com.superlogical.terminal.write",
            payload: safePayload,
            maxMessageBytes: RexWireModule.defaultMaxMessageBytes
        )
        XCTAssertLessThanOrEqual(encoded.count, RexWireModule.defaultMaxMessageBytes)
    }

    // MARK: 6. NonEmptyBlockIDs (O1) & OwnershipController (O2, P3 Take→Request, 2s Rate Limit)

    func testNonEmptyBlockIDsEnforcesInvariantO1() throws {
        XCTAssertNil(NonEmptyBlockIDs([]))
        XCTAssertNil(NonEmptyBlockIDs([""]))
        XCTAssertNil(NonEmptyBlockIDs(["   "]))
        XCTAssertNil(NonEmptyBlockIDs(["block:1", ""]))
        XCTAssertThrowsError(try NonEmptyBlockIDs(validating: []))
        XCTAssertThrowsError(try NonEmptyBlockIDs.single(""))

        let single = try NonEmptyBlockIDs.single("block:abc")
        XCTAssertEqual(single.array, ["block:abc"])
        XCTAssertEqual(single.count, 1)

        let multi = try NonEmptyBlockIDs(validating: ["block:a", "block:b"])
        XCTAssertEqual(multi.array, ["block:a", "block:b"])
    }

    func testOwnershipControllerOrderAndP3TakeToRequestDowngrade() async throws {
        let transport = MockOwnershipTransport(clientId: "client:mac")
        await transport.setNextOwners(["block:1": "client:mac"])

        let baseInstant = ContinuousClock.now
        let clockBox = OSAllocatedUnfairLockBox(baseInstant)
        let controller = OwnershipController(
            transport: transport,
            engagementCooldown: .seconds(2),
            now: { clockBox.get() }
        )

        let g1 = TerminalGrid(cols: 120, rows: 40, cellWidthPx: 8, cellHeightPx: 16)
        let initialRole = try await controller.open(
            blockId: "block:1",
            sessionId: "session:1",
            intent: .request,
            initialCapacity: g1
        )
        XCTAssertEqual(initialRole, .driver)

        // Invariant O2: resize strictly BEFORE own_block(request).
        var calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .resize(sessionId: "session:1", blockId: "block:1", grid: g1),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .request),
            ]
        )

        // Upgrade request → take.
        await transport.resetCalls()
        _ = try await controller.setIntent(.take, for: "block:1")
        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [.own(sessionId: "session:1", blockIds: ["block:1"], mode: .take)]
        )

        // CRITICAL P3 FIX: downgrade take → request MUST emit disown_block BEFORE own_block(request)!
        await transport.resetCalls()
        _ = try await controller.setIntent(.request, for: "block:1")
        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .disown(sessionId: "session:1", blockIds: ["block:1"]),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .request),
            ]
        )

        // A guest pane never re-claims while another client owns it (`request` can't preempt).
        let guestRole = await controller.handleOwnerChanged(
            blockId: "block:1", owner: "client:phone")
        XCTAssertEqual(guestRole, .guest(ownerClientId: "client:phone"))

        await transport.setNextOwners(["block:1": "client:phone"])
        await transport.resetCalls()
        let ownedElsewhere = try await controller.noteUserEngagement(for: "block:1")
        XCTAssertFalse(ownedElsewhere)
        calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)

        // Unowned guest: engagement re-claims, rate-limited to once per 2 s.
        _ = await controller.handleOwnerChanged(blockId: "block:1", owner: nil)
        await transport.setNextOwners([:])

        let firstReclaim = try await controller.noteUserEngagement(for: "block:1")
        XCTAssertTrue(firstReclaim)

        // 1.5 s later: suppressed!
        clockBox.set(baseInstant.advanced(by: .milliseconds(1_500)))
        let secondReclaim = try await controller.noteUserEngagement(for: "block:1")
        XCTAssertFalse(secondReclaim)

        // 2.1 s later: allowed again!
        clockBox.set(baseInstant.advanced(by: .milliseconds(2_100)))
        let thirdReclaim = try await controller.noteUserEngagement(for: "block:1")
        XCTAssertTrue(thirdReclaim)

        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .resize(sessionId: "session:1", blockId: "block:1", grid: g1),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .request),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .request),
            ]
        )
        await transport.setNextOwners(["block:1": "client:phone"])

        // Watch mode emits disown and suppresses subsequent settled capacity resizes.
        await transport.resetCalls()
        let watchRole = try await controller.setIntent(.watch, for: "block:1")
        XCTAssertEqual(watchRole, .watching)
        try await controller.updateSettledCapacity(
            TerminalGrid(cols: 140, rows: 50, cellWidthPx: 8, cellHeightPx: 16),
            for: "block:1"
        )
        calls = await transport.calls
        XCTAssertEqual(calls, [.disown(sessionId: "session:1", blockIds: ["block:1"])])

        // Reconnect: resumed=true replays nothing; resumed=false replays resize then own for claiming blocks.
        _ = try await controller.setIntent(.request, for: "block:1")
        await transport.resetCalls()
        await controller.handleControlDisconnected()
        _ = await controller.handleControlReconnected(resumed: true, clientId: "client:mac")
        calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)

        await controller.handleControlDisconnected()
        _ = await controller.handleControlReconnected(resumed: false, clientId: "client:mac-2")
        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .resize(
                    sessionId: "session:1",
                    blockId: "block:1",
                    grid: TerminalGrid(cols: 140, rows: 50, cellWidthPx: 8, cellHeightPx: 16)
                ),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .request),
            ]
        )
    }

    // MARK: 7. SeedComposer & P5/P6 Modes Allowlist (ANSI ↔ DEC Collisions on 4 AND 12)

    func testSeedComposerSchemaAllowlistAndCollisions() throws {
        // Verify P5 TerminalFormatArgs schema (NO `lines` parameter!).
        let args = TerminalFormatArgs()
        let argsData = try JSONEncoder().encode(args)
        let argsJSON = try JSONDecoder().decode(JSONValue.self, from: argsData)
        XCTAssertEqual(argsJSON["format"]?.stringValue, "vt")
        XCTAssertEqual(argsJSON["unwrap"]?.boolValue, true)
        XCTAssertEqual(argsJSON["max_bytes"]?.intValue, 983_040)
        XCTAssertEqual(argsJSON["extra_cursor"]?.boolValue, true)
        XCTAssertEqual(argsJSON["extra_scrolling_region"]?.boolValue, true)
        XCTAssertEqual(argsJSON["extra_style"]?.boolValue, true)
        XCTAssertEqual(argsJSON["extra_kitty_keyboard"]?.boolValue, true)
        XCTAssertEqual(argsJSON["extra_modes"]?.boolValue, false)
        XCTAssertNil(argsJSON["lines"])

        XCTAssertEqual(TerminalFormatArgs.nextHalvedMaxBytes(from: 983_040), 491_520)
        XCTAssertEqual(TerminalFormatArgs.nextHalvedMaxBytes(from: 4_096), nil)

        // Truncated format response omits `eof`, sets `id`.
        let truncated = try JSONDecoder().decode(
            TerminalFormatResult.self,
            from: Data("{\"content\":\"abc\",\"id\":1,\"total\":326}".utf8)
        )
        XCTAssertTrue(truncated.isTruncated)
        XCTAssertNil(truncated.eof)

        // Decode rev-37 `terminal.modes` JSON with BOTH ANSI↔DEC collisions (4 AND 12)
        // plus excluded dangerous modes (3, 2026, 47, 1047, 1049) and omitted `ansi` on DEC modes.
        let modesJSON = """
            {
              "screen": "primary",
              "modes": [
                { "name": "insert", "number": 4, "ansi": true, "set": true },
                { "name": "slow_scroll", "number": 4, "set": true },
                { "name": "send_receive_mode", "number": 12, "ansi": true, "set": true, "default": true },
                { "name": "cursor_blinking", "number": 12, "set": true },
                { "name": "linefeed", "number": 20, "ansi": true, "set": true },
                { "name": "cursor_keys", "number": 1, "set": true },
                { "name": "column_132", "number": 3, "set": true },
                { "name": "origin", "number": 6, "set": false },
                { "name": "wraparound", "number": 7, "set": false, "default": true },
                { "name": "cursor_visible", "number": 25, "set": false, "default": true },
                { "name": "alt_47", "number": 47, "set": true },
                { "name": "mouse_x10", "number": 1000, "set": true },
                { "name": "mouse_button", "number": 1002, "set": true },
                { "name": "mouse_any", "number": 1003, "set": true },
                { "name": "focus_events", "number": 1004, "set": true },
                { "name": "mouse_sgr", "number": 1006, "set": true },
                { "name": "alt_1047", "number": 1047, "set": true },
                { "name": "alt_1049", "number": 1049, "set": true },
                { "name": "bracketed_paste", "number": 2004, "set": true },
                { "name": "sync_output", "number": 2026, "set": true }
              ]
            }
            """
        let snapshot = try JSONDecoder().decode(
            TerminalModesSnapshot.self,
            from: Data(modesJSON.utf8)
        )
        let epilogue = String(decoding: SeedComposer.modeEpilogue(snapshot), as: UTF8.self)

        // Allowed non-default modes emitted in exact order:
        XCTAssertTrue(epilogue.contains("\u{1B}[?1h"))
        XCTAssertFalse(
            epilogue.contains("\u{1B}[?6l"), "DECOM off must NOT emit ?6l (would home cursor)")
        XCTAssertTrue(epilogue.contains("\u{1B}[?7l"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?25l"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?1000h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?1002h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?1003h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?1004h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?1006h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[?2004h"))
        XCTAssertTrue(epilogue.contains("\u{1B}[4h"), "ANSI 4 (insert) must be emitted")
        XCTAssertTrue(epilogue.contains("\u{1B}[20h"), "ANSI 20 (linefeed) must be emitted")

        // Colliding DEC 4, both ANSI & DEC 12, and dangerous modes MUST be excluded!
        XCTAssertFalse(epilogue.contains("\u{1B}[?4h"), "DEC 4 slow_scroll must NOT be emitted")
        XCTAssertFalse(epilogue.contains("\u{1B}[12h"), "ANSI 12 must NOT be emitted")
        XCTAssertFalse(epilogue.contains("\u{1B}[?12h"), "DEC 12 must NOT be emitted")
        XCTAssertFalse(epilogue.contains("\u{1B}[?3h"), "DEC 3 resize must NOT be emitted")
        XCTAssertFalse(
            epilogue.contains("\u{1B}[?2026h"), "DEC 2026 sync output must NOT be emitted")
        XCTAssertFalse(epilogue.contains("\u{1B}[?47h"))
        XCTAssertFalse(epilogue.contains("\u{1B}[?1047h"))
        XCTAssertFalse(epilogue.contains("\u{1B}[?1049h"))

        // Verify reverse collision: ANSI 4 false, DEC 4 true → neither emitted!
        let reverse4 = TerminalModesSnapshot(
            screen: "primary",
            modes: [
                TerminalModeEntry(name: "insert", number: 4, ansi: true, set: false),
                TerminalModeEntry(name: "slow_scroll", number: 4, ansi: false, set: true),
            ]
        )
        XCTAssertEqual(SeedComposer.modeEpilogue(reverse4), Data())

        // Verify alt-screen composition prepends CSI ?1049h, excludes DEC 6 (DECOM),
        // includes other allowlisted non-default modes, and classifies fidelity + wasQuiet.
        let altModes = TerminalModesSnapshot(
            screen: "alternate",
            modes: [
                TerminalModeEntry(number: 6, ansi: false, set: true),
                TerminalModeEntry(number: 1, ansi: false, set: true),
            ]
        )
        let composed = String(
            decoding: SeedComposer.compose(vtContent: "ALT_BODY", modes: altModes),
            as: UTF8.self
        )
        XCTAssertEqual(composed, "\u{1B}[?1049hALT_BODY\u{1B}[?1h")
        XCTAssertFalse(
            composed.contains("\u{1B}[?6h"),
            "DEC 6 (DECOM) must NOT be emitted even when set (homes cursor, clobbers extra_cursor)"
        )
        XCTAssertFalse(SeedComposer.allowlistSet.contains(.dec(6)))
        XCTAssertEqual(
            SeedComposer.fidelity(for: altModes, wasQuiet: true),
            .approximate(.altScreen)
        )
        XCTAssertEqual(
            SeedComposer.classify(for: altModes, wasQuiet: false),
            SeedFidelityResult(fidelity: .approximate(.altScreen), wasQuiet: false)
        )
        XCTAssertEqual(
            SeedComposer.fidelity(for: snapshot, wasQuiet: true),
            .exact
        )
        XCTAssertEqual(
            SeedComposer.fidelity(for: snapshot, wasQuiet: false),
            .approximate(.busy)
        )
    }

    // MARK: 7b. Red-Team Regression Tests (C1, C2, H1–H6, M2, M4, M5)

    func testDataStreamC1PendingByteBudgetTriggersShedWhenConsumerStalls() async throws {
        let control = MockDataControlPlane()
        let channel = TerminalEventChannel()
        let stream = channel.makeStream()
        let dataStream = RexDataStream(
            blockId: "block:c1",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            maxPendingOutputBytes: 65_536,
            pendingOutputBudget: channel.budget,
            onShedEpoch: { channel.dropPendingEpochData() },
            autoConnectOnShed: false,
            emit: { channel.yield($0) }
        )

        await dataStream.testInstallFramer(nonce: 42, initialPhase: .live, live: true)

        // Active consumer pulling events decrements the budget and avoids shedding.
        var iterator = stream.makeAsyncIterator()
        await dataStream.testHandleBinaryFrame(Data(repeating: 0x41, count: 40_000))
        XCTAssertEqual(channel.budget.pendingBytes, 40_000)
        _ = await iterator.next()
        XCTAssertEqual(channel.budget.pendingBytes, 0)

        // Stalled consumer: accumulate 60 KiB then push 10 KiB -> exceeds 64 KiB budget -> shed!
        await dataStream.testHandleBinaryFrame(Data(repeating: 0x42, count: 60_000))
        var st = await dataStream.stats()
        XCTAssertEqual(st.shedEpochCount, 0)
        XCTAssertEqual(channel.budget.pendingBytes, 60_000)

        await dataStream.testHandleBinaryFrame(Data(repeating: 0x43, count: 10_000))
        st = await dataStream.stats()
        XCTAssertEqual(st.shedEpochCount, 1)
        XCTAssertFalse(st.isLive)
        // Shedding immediately drops superseded buffered epoch output so heap stays bounded.
        XCTAssertEqual(channel.budget.pendingBytes, 0)
        channel.finish()
    }

    func testDataStreamC2ExponentialShedBackoffSeekingExemptionAndHoldOverflow() async throws {
        // Exact backoff curve: 150ms * 2^(n-1), capped at 5,000ms.
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 0), .zero)
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 1), .milliseconds(150))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 2), .milliseconds(300))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 3), .milliseconds(600))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 4), .milliseconds(1_200))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 5), .milliseconds(2_400))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 6), .milliseconds(4_800))
        XCTAssertEqual(RexDataStream.shedBackoffDuration(consecutiveSheds: 7), .milliseconds(5_000))
        XCTAssertEqual(
            RexDataStream.shedBackoffDuration(consecutiveSheds: 20), .milliseconds(5_000))

        let base = ContinuousClock.now
        let clockBox = OSAllocatedUnfairLockBox(base)
        let control = MockDataControlPlane()
        let events = RecordedEventsBox()
        let dataStream = RexDataStream(
            blockId: "block:c2",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            maxPendingOutputBytes: 65_536,
            clockNow: { clockBox.get() },
            healthyLiveResetDuration: .seconds(5),
            spliceQuietWindow: .milliseconds(5),
            busyAutoResyncQuietWindow: .milliseconds(5),
            busyAutoResyncDelays: [.milliseconds(200)],
            autoConnectOnShed: false,
            emit: { events.append($0) }
        )

        // Rapid consecutive sheds escalate backoff.
        await dataStream.shedAndReconnect(reason: "burst_1")
        var diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.consecutiveSheds, 1)
        XCTAssertEqual(diag.lastScheduledShedDelay, .milliseconds(150))

        await dataStream.shedAndReconnect(reason: "burst_2")
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.consecutiveSheds, 2)
        XCTAssertEqual(diag.lastScheduledShedDelay, .milliseconds(300))

        // Enter `.live` for only 3s (< 5s): consecutiveSheds does NOT reset.
        await dataStream.testInstallFramer(nonce: 7, initialPhase: .live, live: true)
        clockBox.set(base.advanced(by: .seconds(3)))
        await dataStream.testHandleBinaryFrame(Data("ok".utf8))
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.consecutiveSheds, 2)

        // After 5s of healthy `.live` delivery: consecutiveSheds resets to 0.
        clockBox.set(base.advanced(by: .seconds(5)))
        await dataStream.testHandleBinaryFrame(Data("healthy".utf8))
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.consecutiveSheds, 0)

        // `.seeking` is exempt from the 8 MiB inbound guard (GHOSTSNP snapshots can be up to 64 MiB).
        await dataStream.testInstallFramer(nonce: 77, initialPhase: .seeking, live: false)
        let shedCountBeforeSeeking = await dataStream.stats().shedEpochCount
        await dataStream.testHandleBinaryFrame(
            Data("GHOSTSNP".utf8) + Data(repeating: 0x00, count: 1_024),
            bufferedBytes: 20 * 1_048_576
        )
        let statsAfterSeeking = await dataStream.stats()
        XCTAssertEqual(statsAfterSeeking.shedEpochCount, shedCountBeforeSeeking)
        XCTAssertTrue(statsAfterSeeking.sawGhostsnpMagic)

        // Hold overflow during `.holdingForSplice` commits `.approximate(.busy)` instead of shedding.
        await control.setFormatDelay(.milliseconds(250))
        events.clear()
        let resizeAPC = Data(
            "\u{1B}_rex1;77;{\"type\":\"resize\",\"cols\":100,\"rows\":30}\u{1B}\\".utf8
        )
        await dataStream.testHandleBinaryFrame(resizeAPC)
        await dataStream.testHandleBinaryFrame(Data(repeating: 0x58, count: 70_000))

        let statsAfterOverflow = await dataStream.stats()
        let diagAfterOverflow = await dataStream.diagnostics()
        XCTAssertEqual(statsAfterOverflow.shedEpochCount, shedCountBeforeSeeking)
        XCTAssertTrue(statsAfterOverflow.isLive)
        XCTAssertEqual(diagAfterOverflow.lastSteadyFidelity, .approximate(.busy))
        XCTAssertTrue(events.all().contains(.fidelity(.approximate(.busy))))
        await dataStream.close()
    }

    func testDataStreamH1FencedSeedRequiresZeroPendingInboundBytes() async throws {
        let base = ContinuousClock.now
        let clockBox = OSAllocatedUnfairLockBox(base)
        let pendingInbound = OSAllocatedUnfairLockBox(512)
        let control = MockDataControlPlane()
        let events = RecordedEventsBox()
        let dataStream = RexDataStream(
            blockId: "block:h1",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            clockNow: { clockBox.get() },
            spliceQuietWindow: .milliseconds(2),
            spliceRetryQuietBudget: .milliseconds(5),
            busyAutoResyncQuietWindow: .milliseconds(100),
            busyAutoResyncDelays: [],
            pendingInboundBytesOverride: { pendingInbound.get() },
            autoConnectOnShed: false,
            emit: { events.append($0) }
        )

        await dataStream.testInstallFramer(nonce: 11, initialPhase: .seeking, live: false)
        let resizeAPC = Data(
            "\u{1B}_rex1;11;{\"type\":\"resize\",\"cols\":80,\"rows\":24}\u{1B}\\".utf8
        )
        await dataStream.testHandleBinaryFrame(resizeAPC)
        // Advance clock past `lastDataByteReceivedAt`, but keep socket `pendingInboundBytes == 512`.
        clockBox.set(base.advanced(by: .milliseconds(20)))
        await dataStream.testAwaitSpliceCompletion()

        var diag = await dataStream.diagnostics()
        XCTAssertEqual(
            diag.lastSteadyFidelity,
            .approximate(.busy),
            "Non-zero pendingInboundBytes must prevent tagging seed as .exact"
        )

        // Once pendingInboundBytes drops to 0 and lastDataByteReceivedAt < rpcStartedAt -> .exact!
        pendingInbound.set(0)
        clockBox.set(base.advanced(by: .milliseconds(40)))
        await dataStream.testRunLiveResyncNow()
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.lastSteadyFidelity, .exact)
        await dataStream.close()
    }

    func testDataStreamH2LiveResyncPreservesLiveScreenWhenNonQuietAndCapsAttempts() async throws {
        XCTAssertEqual(RexDataStream.busyAutoResyncDelaysMs, [100, 400, 1_600])
        XCTAssertEqual(RexDataStream.maxAutoResyncsPerEpoch, 3)

        let pendingInbound = OSAllocatedUnfairLockBox(128)
        let control = MockDataControlPlane()
        await control.setFormatResult(TerminalFormatResult(content: "NEW_SEED"))
        let events = RecordedEventsBox()
        let dataStream = RexDataStream(
            blockId: "block:h2",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            spliceQuietWindow: .milliseconds(2),
            spliceRetryQuietBudget: .milliseconds(5),
            busyAutoResyncQuietWindow: .milliseconds(2),
            busyAutoResyncDelays: [.milliseconds(10), .milliseconds(10), .milliseconds(10)],
            pendingInboundBytesOverride: { pendingInbound.get() },
            autoConnectOnShed: false,
            emit: { events.append($0) }
        )

        await dataStream.testInstallFramer(nonce: 22, initialPhase: .live, live: true)
        await dataStream.testRunLiveResyncNow()

        // Wait long enough for all 3 automatic resync retries to complete.
        try await Task.sleep(for: .milliseconds(250))

        let allEvents = events.all()
        let seedCommits = allEvents.filter {
            if case .seed = $0 { return true }
            if case .epochBegan = $0 { return true }
            return false
        }
        XCTAssertTrue(
            seedCommits.isEmpty,
            "Non-quiet live resync must NEVER overwrite a live terminal screen"
        )
        var diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.lastSteadyFidelity, .approximate(.busy))
        XCTAssertEqual(
            diag.autoResyncScheduledCount,
            3,
            "Automatic busy resync must be capped at 3 per epoch"
        )

        // Once stream is quiet, a manual live resync commits the seed and resets the counter.
        pendingInbound.set(0)
        try await Task.sleep(for: .milliseconds(5))
        await dataStream.testRunLiveResyncNow()
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.lastSteadyFidelity, .exact)
        XCTAssertEqual(diag.autoResyncAttemptsInEpoch, 0)
        XCTAssertTrue(events.all().contains(.seed(.vt(Data("NEW_SEED".utf8)))))
        await dataStream.close()
    }

    func testDataStreamH3AltScreenNonQuietTriggersAutoResync() async throws {
        let pendingInbound = OSAllocatedUnfairLockBox(64)
        let control = MockDataControlPlane()
        await control.setModesSnapshot(TerminalModesSnapshot(screen: "alternate", modes: []))
        let events = RecordedEventsBox()
        let dataStream = RexDataStream(
            blockId: "block:h3",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            spliceQuietWindow: .milliseconds(2),
            spliceRetryQuietBudget: .milliseconds(5),
            busyAutoResyncQuietWindow: .milliseconds(500),
            busyAutoResyncDelays: [.milliseconds(500)],
            pendingInboundBytesOverride: { pendingInbound.get() },
            autoConnectOnShed: false,
            emit: { events.append($0) }
        )

        await dataStream.testInstallFramer(nonce: 33, initialPhase: .seeking, live: false)
        let resizeAPC = Data(
            "\u{1B}_rex1;33;{\"type\":\"resize\",\"cols\":80,\"rows\":24}\u{1B}\\".utf8
        )
        await dataStream.testHandleBinaryFrame(resizeAPC)
        await dataStream.testAwaitSpliceCompletion()

        let diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.lastSteadyFidelity, .approximate(.altScreen))
        XCTAssertEqual(
            diag.autoResyncScheduledCount,
            1,
            "Non-quiet alt-screen seed must still schedule auto-resync"
        )
        await dataStream.close()
    }

    func testDataStreamM5RotateReconnectTokenPreservesPrevious() async {
        let control = MockDataControlPlane()
        let dataStream = RexDataStream(
            blockId: "block:m5",
            sessionId: "session:1",
            unixPath: "/tmp/unused.sock",
            control: control,
            capabilities: [],
            autoConnectOnShed: false,
            emit: { _ in }
        )

        let token1 = Data(repeating: 0x01, count: 16)
        let token2 = Data(repeating: 0x02, count: 16)
        await dataStream.testInstallFramer(
            nonce: 55,
            initialPhase: .live,
            live: true,
            reconnectToken: token1
        )

        await dataStream.testRotateReconnectToken(to: token2)
        var diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.reconnectToken, token2)
        XCTAssertEqual(diag.previousReconnectToken, token1)

        // Non-rotating WELCOME clears stale previous token.
        await dataStream.testRotateReconnectToken(to: token2)
        diag = await dataStream.diagnostics()
        XCTAssertEqual(diag.reconnectToken, token2)
        XCTAssertNil(diag.previousReconnectToken)
        await dataStream.close()
    }

    func testOwnershipControllerH4StaleSessionTokenCloseIsNoOp() async throws {
        let transport = MockOwnershipTransport(clientId: "client:mac")
        await transport.setNextOwners(["block:1": "client:mac"])
        let controller = OwnershipController(transport: transport)

        let tokenA = UUID()
        let tokenB = UUID()
        _ = try await controller.open(
            blockId: "block:1",
            sessionId: "session:1",
            intent: .request,
            initialCapacity: TerminalGrid(cols: 80, rows: 24),
            sessionToken: tokenA
        )
        _ = try await controller.open(
            blockId: "block:1",
            sessionId: "session:1",
            intent: .take,
            initialCapacity: TerminalGrid(cols: 100, rows: 30),
            sessionToken: tokenB
        )
        await transport.resetCalls()

        // Stale bootstrap 1 cleanup must be a strict no-op.
        await controller.close(blockId: "block:1", sessionToken: tokenA)
        let currentToken = await controller.sessionToken(for: "block:1")
        let currentIntent = await controller.intent(for: "block:1")
        var calls = await transport.calls
        XCTAssertEqual(currentToken, tokenB)
        XCTAssertEqual(currentIntent, .take)
        XCTAssertTrue(calls.isEmpty)

        // Matching token closes and disowns.
        await controller.close(blockId: "block:1", sessionToken: tokenB)
        let closedToken = await controller.sessionToken(for: "block:1")
        calls = await transport.calls
        XCTAssertNil(closedToken)
        XCTAssertEqual(calls, [.disown(sessionId: "session:1", blockIds: ["block:1"])])
    }

    func testOwnershipControllerH5DisconnectMutationsAndCloseFlushOnResume() async throws {
        let transport = MockOwnershipTransport(clientId: "client:mac")
        await transport.setNextOwners([
            "block:1": "client:mac",
            "block:2": "client:mac",
            "block:3": "client:mac",
        ])
        let controller = OwnershipController(transport: transport)
        let g80 = TerminalGrid(cols: 80, rows: 24)
        let g120 = TerminalGrid(cols: 120, rows: 40)

        _ = try await controller.open(
            blockId: "block:1", sessionId: "session:1", intent: .take, initialCapacity: g80)
        _ = try await controller.open(
            blockId: "block:2", sessionId: "session:1", intent: .request, initialCapacity: g80)
        _ = try await controller.open(
            blockId: "block:3", sessionId: "session:1", intent: .request, initialCapacity: g80)
        await transport.resetCalls()

        // Mutate while control is disconnected: zero RPCs emitted immediately.
        await controller.handleControlDisconnected()
        let watchRole = try await controller.setIntent(.watch, for: "block:1")
        XCTAssertEqual(watchRole, .watching)
        try await controller.updateSettledCapacity(g120, for: "block:2")
        await controller.close(blockId: "block:3")

        var calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)

        // On `resumed: true`, pending disown + dirty watch + dirty resize must all flush.
        let roles = await controller.handleControlReconnected(
            resumed: true, clientId: "client:mac")
        XCTAssertEqual(roles["block:1"], .watching)
        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .disown(sessionId: "session:1", blockIds: ["block:3"]),
                .disown(sessionId: "session:1", blockIds: ["block:1"]),
                .resize(sessionId: "session:1", blockId: "block:2", grid: g120),
            ]
        )

        // A second clean resume emits nothing.
        await transport.resetCalls()
        await controller.handleControlDisconnected()
        _ = await controller.handleControlReconnected(resumed: true, clientId: "client:mac")
        calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)

        // `resumed: false` drops queued `pendingDisowns` because the server discarded old claims.
        await controller.handleControlDisconnected()
        await controller.close(blockId: "block:2")
        _ = await controller.handleControlReconnected(resumed: false, clientId: "client:mac-new")
        calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testOwnershipControllerH6IdempotentColdStartReplayAndM4NoAutoRetake() async throws {
        let transport = MockOwnershipTransport(clientId: "client:mac")
        await transport.setNextOwners(["block:1": "client:mac"])
        let controller = OwnershipController(transport: transport)
        let g90 = TerminalGrid(cols: 90, rows: 30)

        // Cold-start open succeeds on `client:mac`; concurrent `.restarted("client:mac")` is a no-op.
        _ = try await controller.open(
            blockId: "block:1", sessionId: "session:1", intent: .take, initialCapacity: g90)
        await transport.resetCalls()
        _ = await controller.handleControlReconnected(resumed: false, clientId: "client:mac")
        var calls = await transport.calls
        XCTAssertTrue(calls.isEmpty, "Cold-start replay must be idempotent for same client_id")

        // Cold-start open while server was down (`heldClaim == nil`) DOES replay on `.restarted`.
        await controller.handleControlDisconnected()
        _ = try await controller.open(
            blockId: "block:cold", sessionId: "session:1", intent: .request, initialCapacity: g90)
        await transport.resetCalls()
        _ = await controller.handleControlReconnected(resumed: false, clientId: "client:mac")
        calls = await transport.calls
        XCTAssertTrue(
            calls.contains(.own(sessionId: "session:1", blockIds: ["block:cold"], mode: .request))
        )

        // M4: preempted while holding `.take` -> `noteUserEngagement` must NOT auto-retake.
        let guestRole = await controller.handleOwnerChanged(
            blockId: "block:1", owner: "client:other")
        XCTAssertEqual(guestRole, .guest(ownerClientId: "client:other"))
        await transport.resetCalls()
        let autoReclaimed = try await controller.noteUserEngagement(for: "block:1")
        XCTAssertFalse(autoReclaimed)
        calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)

        // Explicit `setIntent(.take)` STILL re-preempts when desired, resizing first (O2) because
        // the PTY now follows the other client's size.
        await transport.setNextOwners(["block:1": "client:mac"])
        let driverRole = try await controller.setIntent(.take, for: "block:1")
        XCTAssertEqual(driverRole, .driver)
        calls = await transport.calls
        XCTAssertEqual(
            calls,
            [
                .resize(sessionId: "session:1", blockId: "block:1", grid: g90),
                .own(sessionId: "session:1", blockIds: ["block:1"], mode: .take),
            ]
        )
    }

    // MARK: 8. Live Isolated `rex server run` Integration Test

    #if os(macOS)
        func testLiveIsolatedRexServerHandshakeSpliceResumeAndP3Downgrade() async throws {
            let rexBinary =
                "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
            guard FileManager.default.isExecutableFile(atPath: rexBinary) else {
                throw XCTSkip("Rex Server binary not installed at \(rexBinary)")
            }

            // Keep Unix socket path short (< 104 B sun_path limit on macOS).
            let shortId = String(UUID().uuidString.prefix(8)).lowercased()
            let tempDir = URL(fileURLWithPath: "/tmp/rex-wire-test-\(shortId)", isDirectory: true)
            let sockPath = tempDir.appendingPathComponent("s.sock").path
            let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
            let configPath = tempDir.appendingPathComponent("init.lua").path

            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            try Data("-- isolated rex-wire test config\n".utf8).write(
                to: URL(fileURLWithPath: configPath))

            let process = Process()
            process.executableURL = URL(fileURLWithPath: rexBinary)
            process.arguments = [
                "server", "run",
                "--listen", "unix://\(sockPath)",
                "--state-dir", stateDir.path,
                "--config", configPath,
                "--restore=false",
                "--tailscale=false",
                "--no-fs",
                "--log-level", "warn",
            ]

            // Strip any ambient REX_* env vars so we never touch the live user server.
            var cleanEnv = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("REX_") }
            cleanEnv["REX_CONFIG"] = configPath
            cleanEnv["REX_SERVER"] = "unix://\(sockPath)"
            process.environment = cleanEnv
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            try process.run()

            defer {
                Self.terminateAndWait(process)
                try? FileManager.default.removeItem(at: tempDir)
            }

            // Wait for ephemeral Unix socket to accept connections.
            try await waitUntil(timeout: .seconds(8)) {
                FileManager.default.fileExists(atPath: sockPath)
            }

            // Connect test-only admin/competitor control client directly via RexWebSocket.
            let admin = try await TestAdminControlClient.connect(
                unixPath: sockPath, name: "wire-test-admin")
            let created = try await admin.createShellSession(
                cols: 80,
                rows: 24,
                command: ["/bin/sh", "-c", "stty -echo; printf 'WIRE_SEED_OK\\r\\n'; exec cat"]
            )
            try await admin.attach(sessionId: created.sessionId)

            // Wait briefly for initial `WIRE_SEED_OK` output to settle into the server emulator.
            try await waitUntil(timeout: .seconds(5)) {
                let text =
                    (try? await admin.formatText(
                        sessionId: created.sessionId, blockId: created.blockId)) ?? ""
                return text.contains("WIRE_SEED_OK")
            }

            // 1) Start LiveRexTerminalBackend and open the block with `.request` intent.
            let backend = LiveRexTerminalBackend(
                unixPath: sockPath,
                helloConfig: RexHelloConfig(name: "rex-cockpit", label: "wire-test"),
                enableAppNapGuard: false
            )

            let initialCap = TerminalGrid(cols: 90, rows: 28, cellWidthPx: 8, cellHeightPx: 16)
            let eventStream = await backend.openSession(
                blockId: created.blockId,
                sessionId: created.sessionId,
                intent: .request,
                initialCapacity: initialCap,
                capabilities: []
            )

            let collector = SessionEventCollector()
            let pumpTask = Task {
                for await event in eventStream {
                    await collector.append(event)
                }
            }

            // Ensure teardown closes sockets before `defer` kills the ephemeral server.
            var caughtError: Error?
            do {
                // Verify fenced exact splice delivered `WIRE_SEED_OK` + exact fidelity + driver role.
                try await waitUntil(label: "initial exact splice", timeout: .seconds(6)) {
                    let snap = await collector.snapshot()
                    return snap.seedText.contains("WIRE_SEED_OK")
                        && snap.lastFidelity == .exact
                        && snap.lastRole == .driver
                }

                let rawStatsAfterOpen = await backend.streamStats(for: created.blockId)
                let statsAfterOpen = try XCTUnwrap(rawStatsAfterOpen)
                XCTAssertTrue(statsAfterOpen.isLive)
                XCTAssertTrue(statsAfterOpen.sawGhostsnpMagic)
                XCTAssertEqual(statsAfterOpen.freshEpochCount, 1)
                XCTAssertEqual(statsAfterOpen.resumeCount, 0)
                XCTAssertGreaterThan(statsAfterOpen.bytesConsumed, 0)

                // Verify live `terminal.size` reflects our initial capacity (invariant O2).
                let sizeAfterOpen = try await backend.control.terminalSize(
                    sessionId: created.sessionId,
                    blockId: created.blockId
                )
                XCTAssertEqual(sizeAfterOpen.columns, 90)
                XCTAssertEqual(sizeAfterOpen.rows, 28)

                // 2) Real PTY echo round-trip via `sendInput` (`terminal.write { data }`).
                await backend.sendInput(Data("ECHO_ROUNDTRIP_1\n".utf8), to: created.blockId)
                try await waitUntil(timeout: .seconds(5)) {
                    let snap = await collector.snapshot()
                    return snap.outputText.contains("ECHO_ROUNDTRIP_1")
                }

                // 3) RESUME after WS 1001 drop with queued output written during drop!
                await backend.dropDataStreamForResume(
                    blockId: created.blockId, sendGoingAway1001: true)
                try await Task.sleep(for: .milliseconds(30))
                try await admin.write(
                    sessionId: created.sessionId,
                    blockId: created.blockId,
                    text: "QUEUED_DURING_1001\n"
                )

                try await waitUntil(label: "resume after WS 1001", timeout: .seconds(6)) {
                    let st = await backend.streamStats(for: created.blockId)
                    let snap = await collector.snapshot()
                    return (st?.resumeCount ?? 0) >= 1
                        && snap.outputText.contains("QUEUED_DURING_1001")
                }

                let rawStatsAfter1001 = await backend.streamStats(for: created.blockId)
                let statsAfter1001 = try XCTUnwrap(rawStatsAfter1001)
                XCTAssertEqual(
                    statsAfter1001.freshEpochCount, 1, "WS 1001 should RESUME, not restart epoch")
                XCTAssertEqual(statsAfter1001.resumeCount, 1)

                // 3b) Second consecutive RESUME after abrupt socket abort!
                await backend.dropDataStreamForResume(
                    blockId: created.blockId, sendGoingAway1001: false)
                try await Task.sleep(for: .milliseconds(30))
                try await admin.write(
                    sessionId: created.sessionId,
                    blockId: created.blockId,
                    text: "QUEUED_DURING_ABORT\n"
                )

                try await waitUntil(label: "resume after abrupt abort", timeout: .seconds(6)) {
                    let st = await backend.streamStats(for: created.blockId)
                    let snap = await collector.snapshot()
                    return (st?.resumeCount ?? 0) >= 2
                        && snap.outputText.contains("QUEUED_DURING_ABORT")
                }

                let rawStatsAfterAbort = await backend.streamStats(for: created.blockId)
                let statsAfterAbort = try XCTUnwrap(rawStatsAfterAbort)
                XCTAssertEqual(
                    statsAfterAbort.freshEpochCount, 1, "Abrupt quiet drop should RESUME")
                XCTAssertEqual(statsAfterAbort.resumeCount, 2)

                // Verify zero duplication of resumed markers.
                let finalSnap = await collector.snapshot()
                XCTAssertEqual(occurrences(of: "QUEUED_DURING_1001", in: finalSnap.outputText), 1)
                XCTAssertEqual(occurrences(of: "QUEUED_DURING_ABORT", in: finalSnap.outputText), 1)

                // 4) P3 empirical `take` → `request` downgrade against competing client B!
                try await admin.resize(
                    sessionId: created.sessionId, blockId: created.blockId, cols: 112, rows: 34)
                try await admin.ownBlock(
                    sessionId: created.sessionId, blockId: created.blockId, mode: "take")

                try await waitUntil(timeout: .seconds(5)) {
                    let snap = await collector.snapshot()
                    if case .guest(let owner) = snap.lastRole {
                        return owner == admin.clientId
                    }
                    return false
                }

                // Backend escalates to `.take` → preempts competitor B and switches to 90x28.
                await backend.setIntent(.take, for: created.blockId)
                try await waitUntil(timeout: .seconds(5)) {
                    let snap = await collector.snapshot()
                    let sz = try? await backend.control.terminalSize(
                        sessionId: created.sessionId,
                        blockId: created.blockId
                    )
                    return snap.lastRole == .driver && sz?.columns == 90 && sz?.rows == 28
                }

                // Backend downgrades `.take` → `.request` (MUST disown then own(request)!).
                // Competitor B's queued `take` immediately regains ownership & 112x34 grid!
                await backend.setIntent(.request, for: created.blockId)
                try await waitUntil(timeout: .seconds(5)) {
                    let snap = await collector.snapshot()
                    let sz = try? await backend.control.terminalSize(
                        sessionId: created.sessionId,
                        blockId: created.blockId
                    )
                    if case .guest(let owner) = snap.lastRole {
                        return owner == admin.clientId && sz?.columns == 112 && sz?.rows == 34
                    }
                    return false
                }

                // When competitor B disowns, backend's queued `request` automatically restores `.driver` (90x28)!
                try await admin.disownBlock(sessionId: created.sessionId, blockId: created.blockId)
                try await waitUntil(
                    label: "restore driver after admin disown", timeout: .seconds(5)
                ) {
                    let snap = await collector.snapshot()
                    let sz = try? await backend.control.terminalSize(
                        sessionId: created.sessionId,
                        blockId: created.blockId
                    )
                    return snap.lastRole == .driver && sz?.columns == 90 && sz?.rows == 28
                }

                // 5) Control-plane drop & reconnect with `reconnect_token` (preserves client_id, resets seq).
                let originalClientId = await backend.control.currentClientId
                let ctrlStream = await backend.control.subscribeEvents()
                let resumeFlag = OSAllocatedUnfairLockBox<Bool>(false)
                let ctrlWatch = Task {
                    for await ev in ctrlStream {
                        if case .resumed(let cid, _) = ev, cid == originalClientId {
                            resumeFlag.set(true)
                            return
                        }
                    }
                }
                defer { ctrlWatch.cancel() }

                await backend.control.dropForResume(reason: "test_control_resume")
                try await waitUntil(label: "control plane resumed=true", timeout: .seconds(6)) {
                    resumeFlag.get()
                }
                let resumedClientId = await backend.control.currentClientId
                XCTAssertEqual(resumedClientId, originalClientId)

                // Verify live echo still succeeds across the same data epoch after control resume!
                await backend.sendInput(Data("AFTER_CTRL_RESUME\n".utf8), to: created.blockId)
                try await waitUntil(label: "echo after control resume", timeout: .seconds(5)) {
                    let snap = await collector.snapshot()
                    return snap.outputText.contains("AFTER_CTRL_RESUME")
                }
                let rawStatsAfterCtrl = await backend.streamStats(for: created.blockId)
                let statsAfterCtrl = try XCTUnwrap(rawStatsAfterCtrl)
                XCTAssertEqual(statsAfterCtrl.freshEpochCount, 1)
            } catch {
                let snap = await collector.snapshot()
                let st = await backend.streamStats(for: created.blockId)
                let ctrlSeq = await backend.control.currentSeq
                let ctrlConnected = await backend.control.isConnected
                print(
                    "[DIAG] snap=\(snap) stats=\(String(describing: st)) ctrlConnected=\(ctrlConnected) seq=\(ctrlSeq)"
                )
                caughtError = error
            }

            await backend.shutdown()
            pumpTask.cancel()
            await admin.close()

            if let caughtError {
                throw caughtError
            }
        }
        private static func terminateAndWait(_ process: Process) {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(2.5)
                while process.isRunning && Date() < deadline {
                    usleep(50_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
        }
    #endif

    // MARK: - Helpers

    private struct FramerRunSummary {
        let phase: TerminalStreamFramer.Phase
        let bytesConsumed: UInt64
        let sawMagic: Bool
        let violation: Bool
        let swallowed: Int
        let vt: Data
        let apcs: [RexTerminalAPC]
        let snapshot: Data?
    }

    private func runFramer(
        _ input: Data,
        nonce: UInt64,
        captureSnapshot: Bool,
        chunkSizes: [Int]
    ) -> FramerRunSummary {
        var framer = TerminalStreamFramer(
            channelNonce: nonce,
            initialPhase: .seeking,
            captureSnapshot: captureSnapshot
        )
        var vt = Data()
        var apcs: [RexTerminalAPC] = []
        var snapshot: Data?

        for chunk in splitRepeating(input, sizes: chunkSizes) {
            for out in framer.feed(chunk) {
                switch out {
                case .vt(let data): vt.append(data)
                case .apc(let apc): apcs.append(apc)
                case .snapshot(let data): snapshot = data
                case .protocolViolation: break
                }
            }
        }

        return FramerRunSummary(
            phase: framer.phase,
            bytesConsumed: framer.bytesConsumed,
            sawMagic: framer.sawGhostsnpMagic,
            violation: framer.protocolViolation,
            swallowed: framer.swallowedUnknownApcCount,
            vt: vt,
            apcs: apcs,
            snapshot: snapshot
        )
    }

    private func splitRepeating(_ data: Data, sizes: [Int]) -> [Data] {
        guard !data.isEmpty else { return [] }
        let safeSizes = sizes.isEmpty ? [data.count] : sizes.map { max(1, $0) }
        var chunks: [Data] = []
        var offset = data.startIndex
        var idx = 0

        while offset < data.endIndex {
            let step = safeSizes[idx % safeSizes.count]
            let end = data.index(
                offset, offsetBy: min(step, data.distance(from: offset, to: data.endIndex)))
            chunks.append(Data(data[offset..<end]))
            offset = end
            idx += 1
        }
        return chunks
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    private func waitUntil(
        label: String = "condition",
        timeout: Duration,
        pollInterval: Duration = .milliseconds(25),
        condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(for: pollInterval)
        }
        XCTFail("Timed out after \(timeout) waiting for \(label)")
        throw RexWireError.timedOut("waitUntil(\(label)) timed out")
    }
}

// MARK: - Minimal Test Lock Box & Event Collector

private final class OSAllocatedUnfairLockBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

private final class RecordedEventsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TerminalSessionEvent] = []

    func append(_ event: TerminalSessionEvent) {
        lock.withLock { events.append(event) }
    }

    func all() -> [TerminalSessionEvent] {
        lock.withLock { events }
    }

    func clear() {
        lock.withLock { events.removeAll() }
    }
}

private actor MockDataControlPlane: RexDataControlPlane {
    var currentClientId: String? = "client:mock"
    private var formatResult = TerminalFormatResult(content: "SEED_OK")
    private var modesSnapshot = TerminalModesSnapshot(screen: "primary", modes: [])
    private var sizeResult = TerminalSizeResult(
        columns: 80,
        rows: 24,
        cellWidthPx: 8,
        cellHeightPx: 16,
        owner: "client:mock",
        desired: []
    )
    private var formatDelay: Duration = .zero

    func setFormatResult(_ result: TerminalFormatResult) {
        formatResult = result
    }

    func setModesSnapshot(_ snapshot: TerminalModesSnapshot) {
        modesSnapshot = snapshot
    }

    func setFormatDelay(_ delay: Duration) {
        formatDelay = delay
    }

    func ensureSessionAttached(_ sessionId: String) async throws {}

    func dataConnect(
        sessionId: String,
        blockId: String,
        dataRefId: String,
        subprotocol: String
    ) async throws -> RexDataTicket {
        throw RexWireError.notConnected("mock")
    }

    func terminalFormatWithRetry(
        sessionId: String,
        blockId: String,
        initialMaxBytes: Int
    ) async throws -> TerminalFormatResult {
        if formatDelay > .zero {
            try await Task.sleep(for: formatDelay)
        }
        return formatResult
    }

    func terminalModes(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalModesSnapshot {
        modesSnapshot
    }

    func terminalSize(
        sessionId: String,
        blockId: String
    ) async throws -> TerminalSizeResult {
        sizeResult
    }
}

private actor SessionEventCollector {
    struct Snapshot: Sendable {
        let seedText: String
        let outputText: String
        let lastRole: TerminalRole?
        let lastFidelity: TerminalFidelity?
        let lastGrid: TerminalGrid?
    }

    private var seedData = Data()
    private var outputData = Data()
    private var lastRole: TerminalRole?
    private var lastFidelity: TerminalFidelity?
    private var lastGrid: TerminalGrid?

    func append(_ event: TerminalSessionEvent) {
        switch event {
        case .epochBegan(let g):
            lastGrid = g
        case .seed(.vt(let d)):
            seedData = d
        case .seed(.ghosttySnapshot(let d)):
            seedData = d
        case .output(let d):
            outputData.append(d)
        case .grid(let g):
            lastGrid = g
        case .role(let r):
            lastRole = r
        case .fidelity(let f):
            lastFidelity = f
        case .theme, .ended, .closed:
            break
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            seedText: String(decoding: seedData, as: UTF8.self),
            outputText: String(decoding: outputData, as: UTF8.self),
            lastRole: lastRole,
            lastFidelity: lastFidelity,
            lastGrid: lastGrid
        )
    }
}

// MARK: - Test-Only Admin Control Client (keeps RexControlClient strictly scoped to driver RPCs)

#if os(macOS)
    private actor TestAdminControlClient {
        let clientId: String
        private let ws: RexWebSocket
        private var nextId = 1

        private init(clientId: String, ws: RexWebSocket) {
            self.clientId = clientId
            self.ws = ws
        }

        static func connect(unixPath: String, name: String) async throws -> TestAdminControlClient {
            let ws = try await RexWebSocket.connect(
                unixPath: unixPath,
                path: "/api/control",
                subprotocol: RexWireModule.controlProtocol,
                timeout: .seconds(5)
            )
            let hello = try RexHelloConfig(name: name, label: name).encodeHelloFrame()
            try await ws.sendText(hello)

            for await ev in ws.events {
                if case .text(let data) = ev {
                    ws.markInboundBytesDrained(data.count)
                    let json = try JSONDecoder().decode(JSONValue.self, from: data)
                    if json["type"]?.stringValue == "welcome",
                        let cid = json["client"]?["id"]?.stringValue
                    {
                        return TestAdminControlClient(clientId: cid, ws: ws)
                    }
                }
            }
            throw RexWireError.invalidHandshake("TestAdminControlClient missing welcome")
        }

        func rpc(_ method: String, payload: JSONValue) async throws -> JSONValue {
            let id = String(nextId)
            nextId += 1
            let frame = try RexControlClient.encodeCheckedRPCFrame(
                id: id,
                method: method,
                payload: payload,
                maxMessageBytes: RexWireModule.defaultMaxMessageBytes
            )
            try await ws.sendText(frame)

            for await ev in ws.events {
                switch ev {
                case .text(let data):
                    ws.markInboundBytesDrained(data.count)
                    let json = try JSONDecoder().decode(JSONValue.self, from: data)
                    if json["type"]?.stringValue == "response", json["id"]?.stringValue == id {
                        if let err = json["error"]?.objectValue {
                            throw RexWireError.rpcFailed(
                                code: err["code"]?.stringValue ?? "internal",
                                message: err["message"]?.stringValue ?? "rpc failed",
                                status: err["status"]?.intValue
                            )
                        }
                        return json["payload"] ?? .object([:])
                    }
                case .binary(let data):
                    ws.markInboundBytesDrained(data.count)
                case .pong:
                    continue
                case .closed(let code, let reason, _):
                    throw RexWireError.closed(code: code, reason: reason)
                }
            }
            throw RexWireError.closed(code: nil, reason: "eof")
        }

        func createShellSession(
            cols: Int,
            rows: Int,
            command: [String]
        ) async throws -> (sessionId: String, blockId: String) {
            let res = try await rpc(
                "session.create",
                payload: .object([
                    "label": .string("wire-test"),
                    "initial_windows": .array([
                        .object([
                            "layout": .object([
                                "block": .object([
                                    "flavor": .string("com.superlogical.terminal.shell"),
                                    "options": .object([
                                        "shell": .string("none"),
                                        "command": .array(command.map(JSONValue.string)),
                                        "size": .object([
                                            "columns": .int(Int64(cols)),
                                            "rows": .int(Int64(rows)),
                                        ]),
                                    ]),
                                ])
                            ])
                        ])
                    ]),
                ])
            )
            guard
                let sid = res["session_id"]?.stringValue,
                let win = res["initial_windows"]?.arrayValue?.first,
                let bid = win["block_ids"]?.arrayValue?.first?.stringValue
            else {
                throw RexWireError.decodingFailed("session.create missing session_id/block_id")
            }
            return (sid, bid)
        }

        func attach(sessionId: String) async throws {
            _ = try await rpc(
                "session.attach", payload: .object(["session_id": .string(sessionId)]))
        }

        func formatText(sessionId: String, blockId: String) async throws -> String {
            let res = try await rpc(
                "com.superlogical.terminal.format",
                payload: .object([
                    "session_id": .string(sessionId),
                    "block_id": .string(blockId),
                    "args": .object(["format": .string("text")]),
                ])
            )
            return res["content"]?.stringValue ?? ""
        }

        func write(sessionId: String, blockId: String, text: String) async throws {
            _ = try await rpc(
                "com.superlogical.terminal.write",
                payload: .object([
                    "session_id": .string(sessionId),
                    "block_id": .string(blockId),
                    "args": .object(["data": .string(text)]),
                ])
            )
        }

        func resize(sessionId: String, blockId: String, cols: Int, rows: Int) async throws {
            _ = try await rpc(
                "com.superlogical.terminal.resize",
                payload: .object([
                    "session_id": .string(sessionId),
                    "block_id": .string(blockId),
                    "args": .object([
                        "columns": .int(Int64(cols)),
                        "rows": .int(Int64(rows)),
                        "cell_width_px": .int(8),
                        "cell_height_px": .int(16),
                    ]),
                ])
            )
        }

        func ownBlock(sessionId: String, blockId: String, mode: String) async throws {
            _ = try await rpc(
                "session.own_block",
                payload: .object([
                    "session_id": .string(sessionId),
                    "block_ids": .array([.string(blockId)]),
                    "mode": .string(mode),
                ])
            )
        }

        func disownBlock(sessionId: String, blockId: String) async throws {
            _ = try await rpc(
                "session.disown_block",
                payload: .object([
                    "session_id": .string(sessionId),
                    "block_ids": .array([.string(blockId)]),
                ])
            )
        }

        func close() async {
            await ws.close(code: 1000, reason: "test_done")
        }
    }
#endif
