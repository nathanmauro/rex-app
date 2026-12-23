import Foundation
import XCTest

@testable import RexApp

final class RexAppTests: XCTestCase {
    private var sharedFixturesDir: URL {
        // Resolve `ios/RexAppTests/RexAppTests.swift` -> `<repo>/shared/fixtures`
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // RexAppTests
            .deletingLastPathComponent()  // ios
            .deletingLastPathComponent()  // worktree root
            .appendingPathComponent("shared/fixtures", isDirectory: true)
    }

    private func loadFixtureData(_ name: String) throws -> Data {
        let external = sharedFixturesDir.appendingPathComponent("\(name).json")
        if FileManager.default.fileExists(atPath: external.path) {
            return try Data(contentsOf: external)
        }
        if let url = Bundle.main.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Fixtures"
        ) ?? Bundle.main.url(forResource: name, withExtension: "json") {
            return try Data(contentsOf: url)
        }
        XCTFail("Missing golden fixture \(name).json")
        throw NSError(domain: "RexAppTests", code: 1)
    }

    // MARK: - 1. Golden Shared Fixtures Decoding

    func testDecodeAllGoldenFixtures() throws {
        let decoder = JSONDecoder()

        let stateFixture = try decoder.decode(
            DemoStateFixture.self,
            from: loadFixtureData("demo-state")
        )
        XCTAssertEqual(stateFixture.protocolVersion, "rex-bridge.v1")
        XCTAssertEqual(stateFixture.mode, "demo")
        XCTAssertEqual(stateFixture.host.rexApiRevision, 37)
        XCTAssertEqual(stateFixture.blocks.count, 8)
        XCTAssertEqual(stateFixture.sessions.count, 3)
        XCTAssertEqual(stateFixture.attentionCount, 2)
        XCTAssertEqual(stateFixture.counts.needsYou, 3)
        XCTAssertEqual(stateFixture.voiceCaptions?.count, 2)
        XCTAssertEqual(stateFixture.blockDetails?.count, 8)

        let transcripts = try decoder.decode(
            DemoTranscriptsFixture.self,
            from: loadFixtureData("demo-transcripts")
        )
        XCTAssertEqual(transcripts.byBlockId.count, 5)
        XCTAssertEqual(
            transcripts.byBlockId["block:019af8a0-2001-7000-8000-000000000001"]?.turns.count,
            4
        )
        XCTAssertEqual(
            transcripts.byBlockId["block:019af8a0-2006-7000-8000-000000000006"]?.profilePath,
            "~/.claude-work"
        )

        let screens = try decoder.decode(
            DemoScreensFixture.self,
            from: loadFixtureData("demo-screens")
        )
        XCTAssertEqual(screens.byBlockId.count, 8)
        XCTAssertEqual(
            screens.byBlockId["block:019af8a0-2007-7000-8000-000000000007"]?.mode2004,
            false
        )

        let diffs = try decoder.decode(
            DemoDiffsFixture.self,
            from: loadFixtureData("demo-diffs")
        )
        XCTAssertEqual(diffs.byBlockId.count, 8)
        XCTAssertEqual(
            diffs.byBlockId["block:019af8a0-2001-7000-8000-000000000001"]?.files.count,
            2
        )

        let actions = try decoder.decode(
            ActionsResponse.self,
            from: loadFixtureData("demo-actions")
        )
        XCTAssertEqual(actions.actions.count, 14)
        XCTAssertTrue(actions.actions.contains { $0.name == "pane.close" && $0.destructive })
    }

    // MARK: - 2. Canonical Pulse Sort & Counts

    func testCanonicalPulseSortAndCounts() throws {
        let fixture = try JSONDecoder().decode(
            DemoStateFixture.self,
            from: loadFixtureData("demo-state")
        )
        let shuffled = fixture.blocks.reversed()
        let sorted = PulseSorting.sortBlocks(Array(shuffled))

        let expectedIDs = [
            "block:019af8a0-2001-7000-8000-000000000001",  // pinned, blocked
            "block:019af8a0-2005-7000-8000-000000000005",  // blocked
            "block:019af8a0-2004-7000-8000-000000000004",  // error
            "block:019af8a0-2002-7000-8000-000000000002",  // working (02:59:55)
            "block:019af8a0-2006-7000-8000-000000000006",  // working (02:59:34)
            "block:019af8a0-2008-7000-8000-000000000008",  // done
            "block:019af8a0-2003-7000-8000-000000000003",  // idle (02:41:00)
            "block:019af8a0-2007-7000-8000-000000000007",  // idle (02:18:45)
        ]
        XCTAssertEqual(sorted.map(\.blockId), expectedIDs)

        let counts = PulseSorting.computeCounts(for: sorted)
        XCTAssertEqual(counts, fixture.counts)
        XCTAssertEqual(PulseSorting.computeAttentionCount(for: sorted), 2)

        // Muting a blocked block MUST exclude it from attentionCount.
        var mutated = sorted
        mutated[1].muted = true
        XCTAssertEqual(PulseSorting.computeAttentionCount(for: mutated), 1)
    }

    // MARK: - 3. UUIDv7 Shared-Prefix Non-Collision

    func testUUIDv7SharedPrefixNonCollision() throws {
        let fixture = try JSONDecoder().decode(
            DemoStateFixture.self,
            from: loadFixtureData("demo-state")
        )
        let prefixes = Set(fixture.blocks.map { String($0.blockId.prefix(14)) })
        XCTAssertEqual(prefixes, ["block:019af8a0"], "All demo blocks intentionally share prefix")

        let uniqueIDs = Set(fixture.blocks.map(\.id))
        XCTAssertEqual(uniqueIDs.count, 8, "Full blockId keys must never collide")

        // Equal updatedAt + equal state must tie-break strictly by full blockId ascending.
        var bA = fixture.blocks[0]
        var bB = fixture.blocks[1]
        bA.pinned = false
        bB.pinned = false
        bA.state = .idle
        bB.state = .idle
        bA.updatedAt = "2026-12-08T03:00:00.000Z"
        bB.updatedAt = "2026-12-08T03:00:00.000Z"
        let tieSorted = PulseSorting.sortBlocks([bB, bA])
        XCTAssertEqual(tieSorted.map(\.blockId), [bA.blockId, bB.blockId])
    }

    // MARK: - 4. ANSI VT Parser & TerminalBuffer Reset Guard

    func testAnsiParserColorsStylesAndOscStrip() {
        let vt =
            "\u{1B}]0;Window Title\u{07}"
            + "\u{1B}]8;;https://example.com\u{1B}\\"
            + "\u{1B}[1;38;2;217;146;111mClaude\u{1B}[0m "
            + "\u{1B}[38;5;222mbun\u{1B}[0m "
            + "\u{1B}[3;4;7;9;31merr\u{1B}[0m "
            + "\u{1B}[2mdim\u{1B}[0m\n"
            + "old\rnew\n"
            + "\u{1B}[48;2;91;157;255mBG\u{1B}[0m"

        let lines = AnsiParser.parse(vt)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0].plainText, "Claude bun err dim")
        XCTAssertFalse(lines[0].plainText.contains("\u{1B}"))
        XCTAssertFalse(lines[0].plainText.contains("Window Title"))

        let claudeSpan = lines[0].spans.first { $0.text == "Claude" }
        XCTAssertEqual(claudeSpan?.style.bold, true)
        XCTAssertEqual(claudeSpan?.style.fg, .rgb(217, 146, 111))

        let bunSpan = lines[0].spans.first { $0.text == "bun" }
        XCTAssertEqual(bunSpan?.style.fg, .indexed(222))

        let errSpan = lines[0].spans.first { $0.text == "err" }
        XCTAssertEqual(errSpan?.style.italic, true)
        XCTAssertEqual(errSpan?.style.underline, true)
        XCTAssertEqual(errSpan?.style.inverse, true)
        XCTAssertEqual(errSpan?.style.strikethrough, true)
        XCTAssertEqual(errSpan?.style.fg, .indexed(1))

        let dimSpan = lines[0].spans.first { $0.text == "dim" }
        XCTAssertEqual(dimSpan?.style.dim, true)

        XCTAssertEqual(lines[1].plainText, "new")
        XCTAssertEqual(lines[2].spans.first?.style.bg, .rgb(91, 157, 255))
    }

    func testAnsiParserSplitUTF8Chunks() {
        var parser = AnsiParser()
        let full = Data("✻ ok\n".utf8)
        parser.feed(full.prefix(2))  // split 3-byte ✻
        parser.feed(full.dropFirst(2))
        let lines = parser.snapshotLines()
        XCTAssertEqual(lines[0].plainText, "✻ ok")
    }

    @MainActor
    func testTerminalBufferResetPreservesUserScrolling() {
        let buffer = TerminalBuffer(blockId: "block:019af8a0-2001-7000-8000-000000000001")
        buffer.appendVT("line 1\nline 2\n")
        buffer.isUserScrolling = true
        buffer.resetForSnapshot(
            cols: 100,
            rows: 30,
            mode2004: true,
            altScreen: false,
            ownerClientId: nil
        )
        XCTAssertTrue(buffer.isUserScrolling, "terminal_ready reset must never clear user scroll")
        XCTAssertTrue(buffer.suppressScrollUpdates)
        buffer.setUserScrollingFromViewport(false)
        XCTAssertTrue(buffer.isUserScrolling, "suppressed viewport callback must be ignored")
    }

    // MARK: - 5. DirectRexFraming (`HELLO`/`RESUME`/`WELCOME`/`REJECT`, `GHOSTSNP`, APC Nonce)

    func testDirectRexBinaryHandshakeFraming() {
        let ticket = Data((0..<16).map { UInt8($0) })
        let b64url = ticket.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(b64url.count, 22)
        XCTAssertEqual(DirectRexFraming.decodeTicketBase64URL(b64url), ticket)

        let hello = DirectRexFraming.encodeHello(ticket16Bytes: ticket)
        XCTAssertEqual(hello?.count, 17)
        XCTAssertEqual(hello?.first, 0x01)
        XCTAssertEqual(hello?.dropFirst(), ticket)

        let bytesConsumed: UInt64 = 0x0102_0304_0506_0708
        let resume = DirectRexFraming.encodeResume(
            reconnectToken: ticket,
            bytesConsumed: bytesConsumed
        )
        XCTAssertEqual(resume?.count, 25)
        XCTAssertEqual(resume?.first, 0x02)
        XCTAssertEqual(
            Array(resume!.suffix(8)),
            [0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01]
        )

        var welcomeBytes = Data([0x81])
        welcomeBytes.append(ticket)
        welcomeBytes.append(contentsOf: [0x00, 0x00, 0x00])
        var ttl: UInt32 = UInt32(60_000).littleEndian
        withUnsafeBytes(of: &ttl) { welcomeBytes.append(contentsOf: $0) }
        var nonce: UInt64 = UInt64(987_654_321_012).littleEndian
        withUnsafeBytes(of: &nonce) { welcomeBytes.append(contentsOf: $0) }
        XCTAssertEqual(welcomeBytes.count, 32)

        let decoded = DirectRexFraming.decodeServerHandshake(welcomeBytes)
        XCTAssertEqual(
            decoded,
            .welcome(
                DirectRexFraming.WelcomeFrame(
                    reconnectToken: ticket,
                    resumeTTLMs: 60_000,
                    channelNonce: 987_654_321_012
                )
            )
        )

        let reject = DirectRexFraming.decodeServerHandshake(Data([0x82, 0x03]))
        XCTAssertEqual(reject, .reject(rawCode: 0x03, reason: .closedOrUndercount))
    }

    func testDirectRexGhostsnpSkipAndApcNonceValidation() {
        let validNonce: UInt64 = 42_000_123_456
        var demuxer = DirectRexStreamDemuxer(channelNonce: validNonce)

        var wire = Data()
        wire.append(DirectRexFraming.ghosttyMagic)  // 8 B "GHOSTSNP"
        wire.append(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03]))  // binary snapshot bytes

        // Spoofed resize APC (wrong nonce) must NOT terminate snapshot skip!
        let spoofAPC = Data(
            "\u{1B}_rex1;999999;{\"type\":\"resize\",\"cols\":10,\"rows\":5}\u{1B}\\".utf8)
        wire.append(spoofAPC)
        wire.append(Data("SHOULD_BE_SKIPPED".utf8))

        // Valid resize APC terminates GHOSTSNP snapshot skip.
        let goodAPC = Data(
            "\u{1B}_rex1;\(validNonce);{\"type\":\"resize\",\"cols\":120,\"rows\":40,\"owner\":\"client:1\"}\u{1B}\\"
                .utf8
        )
        wire.append(goodAPC)

        // Live VT bytes + another spoofed APC injected by untrusted PTY output.
        let vt1 = Data("hello ".utf8)
        let injectedAPC = Data(
            "\u{1B}_rex1;123;{\"type\":\"child_exited\",\"code\":99}\u{1B}\\".utf8)
        let vt2 = Data("world!".utf8)
        wire.append(vt1)
        wire.append(injectedAPC)
        wire.append(vt2)

        // Feed in small awkward slices to verify cross-chunk buffering + exact byte counting.
        var allVT = Data()
        var allAPCs: [DirectRexFraming.AuthenticatedAPC] = []
        var rejected = 0
        var completed = false

        var offset = 0
        while offset < wire.count {
            let end = min(wire.count, offset + 7)
            let out = demuxer.ingest(Data(wire[offset..<end]))
            allVT.append(out.vtBytes)
            allAPCs.append(contentsOf: out.apcEvents)
            rejected += out.rejectedAPCCount
            if out.skippedSnapshotComplete { completed = true }
            offset = end
        }

        XCTAssertTrue(completed)
        XCTAssertEqual(demuxer.bytesConsumed, UInt64(wire.count))
        XCTAssertEqual(String(data: allVT, encoding: .utf8), "hello world!")
        XCTAssertEqual(allAPCs.count, 1)
        XCTAssertEqual(allAPCs.first?.type, "resize")
        XCTAssertEqual(allAPCs.first?.cols, 120)
        XCTAssertEqual(allAPCs.first?.rows, 40)
        XCTAssertEqual(rejected, 2)
    }

    // MARK: - 6. OSC 7501 Child Filtering & Elevation

    func testOscNormalizerFiltersStaleChildAndElevatesBlockedChild() throws {
        let fixture = try JSONDecoder().decode(
            DemoStateFixture.self,
            from: loadFixtureData("demo-state")
        )
        let block2005 = try XCTUnwrap(
            fixture.blockDetails?["block:019af8a0-2005-7000-8000-000000000005"]
        )
        // Clear precomputed stale/elevated flags to test live normalization logic from scratch.
        let rawRecords = block2005.oscHistory.map { rec -> OscStatusRecord in
            var copy = rec
            copy.stale = false
            copy.elevated = false
            return copy
        }

        let result = OscNormalizer.normalize(records: rawRecords, process: block2005.process)
        XCTAssertEqual(result.effectiveState, .blocked)
        XCTAssertEqual(result.blockedKind, .question)
        XCTAssertTrue(result.elevatedChildStatus)

        let staleRec = result.annotatedRecords.first { $0.id == "subagent-old-99" }
        XCTAssertEqual(staleRec?.stale, true)

        let elevatedRec = result.annotatedRecords.first { $0.id == "subagent-watchdog-1" }
        XCTAssertEqual(elevatedRec?.stale, false)
        XCTAssertEqual(elevatedRec?.elevated, true)
    }

    // MARK: - 7. Draft Persistence & No-Auto-Send Invariants

    func testDraftStoreIsolationAndNoAutoSend() {
        let suiteName = "dev.nathan.rex.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = DraftStore(defaults: defaults, storageKey: "drafts")
        XCTAssertFalse(store.autoSendOnReconnect, "Drafts must NEVER auto-send on reconnect")

        let id1 = "block:019af8a0-2001-7000-8000-000000000001"
        let id2 = "block:019af8a0-2002-7000-8000-000000000002"
        store.setDraft("first draft", for: id1)
        store.setDraft("second draft", for: id2)

        XCTAssertEqual(store.draft(for: id1), "first draft")
        XCTAssertEqual(store.draft(for: id2), "second draft")

        store.clearDraft(for: id1)
        XCTAssertEqual(store.draft(for: id1), "")
        XCTAssertEqual(store.draft(for: id2), "second draft")
    }

    // MARK: - 8. Deep Links, Launch Args & Voice Allowlist

    func testDeepLinksAndLaunchArgs() {
        let sessionURL = URL(
            string: "rexapp://session/block%3A019af8a0-2001-7000-8000-000000000001?tab=terminal"
        )!
        XCTAssertEqual(
            DeepLinkRouter.parse(sessionURL),
            .session(blockId: "block:019af8a0-2001-7000-8000-000000000001", tab: .terminal)
        )

        let literalURL = URL(
            string: "rexapp://session/block:019af8a0-2005-7000-8000-000000000005?tab=inspect"
        )!
        XCTAssertEqual(
            DeepLinkRouter.parse(literalURL),
            .session(blockId: "block:019af8a0-2005-7000-8000-000000000005", tab: .inspect)
        )

        let themeURL = URL(string: "rexapp://theme/tokyo-night?next=spaces")!
        XCTAssertEqual(DeepLinkRouter.parse(themeURL), .theme(id: .tokyoNight, next: "spaces"))

        let launch = LaunchConfig.parse(arguments: [
            "RexApp",
            "-rex-demo", "YES",
            "-rex-theme", "oled",
            "-rex-route", "session",
            "-rex-block-id", "block:019af8a0-2001-7000-8000-000000000001",
            "-rex-tab", "stream",
            "-rex-agent", "claude,codex",
            "-rex-voice-sheet", "open",
        ])
        XCTAssertTrue(launch.demoFlag)
        XCTAssertEqual(launch.theme, .oled)
        XCTAssertEqual(launch.route, "session")
        XCTAssertEqual(launch.blockId, "block:019af8a0-2001-7000-8000-000000000001")
        XCTAssertEqual(launch.tab, .stream)
        XCTAssertEqual(launch.agents, [.claude, .codex])
        XCTAssertEqual(launch.voiceSheetOpen, true)

        XCTAssertTrue(BosunRealtimeClient.isValidDeviceID("ipad-app"))
        XCTAssertTrue(BosunRealtimeClient.isValidDeviceID("pixel-app"))
        XCTAssertTrue(BosunRealtimeClient.isValidDeviceID("test-ios-rex"))
        XCTAssertFalse(BosunRealtimeClient.isValidDeviceID("iphone-random"))
    }

    // MARK: - 9. DemoOfflineTransport Guarded Send & Prompt Flow

    func testDemoTransportGuardsAndIdempotency() async throws {
        let transport = DemoOfflineTransport(bundle: .main)
        let state = try await transport.fetchState()
        XCTAssertEqual(state.blocks.count, 8)

        // Block 2001 is blocked -> blind send rejected with `agent_blocked`.
        do {
            _ = try await transport.sendMessage(
                blockId: "block:019af8a0-2001-7000-8000-000000000001",
                request: SendRequest(
                    text: "hello",
                    submit: true,
                    idempotencyKey: "k-blocked",
                    forceWhileTyping: false,
                    allowUnsafeNewlines: false,
                    flattenNewlines: false
                )
            )
            XCTFail("Expected agent_blocked")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.code, "agent_blocked")
        }

        // Block 2007 has mode2004 == false -> multiline rejected with `mode_2004_off`.
        do {
            _ = try await transport.sendMessage(
                blockId: "block:019af8a0-2007-7000-8000-000000000007",
                request: SendRequest(
                    text: "line1\nline2",
                    submit: true,
                    idempotencyKey: "k-2004",
                    forceWhileTyping: false,
                    allowUnsafeNewlines: false,
                    flattenNewlines: false
                )
            )
            XCTFail("Expected mode_2004_off")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.code, "mode_2004_off")
        }

        // Same key + same payload dedupes cleanly.
        let r1 = try await transport.sendMessage(
            blockId: "block:019af8a0-2007-7000-8000-000000000007",
            request: SendRequest(
                text: "echo ok",
                submit: true,
                idempotencyKey: "k-same",
                forceWhileTyping: false,
                allowUnsafeNewlines: false,
                flattenNewlines: false
            )
        )
        XCTAssertEqual(r1.status, "sent")

        let r2 = try await transport.sendMessage(
            blockId: "block:019af8a0-2007-7000-8000-000000000007",
            request: SendRequest(
                text: "echo ok",
                submit: true,
                idempotencyKey: "k-same",
                forceWhileTyping: false,
                allowUnsafeNewlines: false,
                flattenNewlines: false
            )
        )
        XCTAssertEqual(r2.status, "deduped")

        // Prompt option with `requiresConfirm == true` rejects without confirmed: true.
        let prompt = try XCTUnwrap(state.blocks.first?.prompt)
        do {
            _ = try await transport.answerPrompt(
                blockId: prompt.blockId,
                request: PromptAnswerRequest(
                    promptId: prompt.promptId,
                    optionId: "opt_allow_session",
                    fingerprint: prompt.fingerprint,
                    confirmed: false,
                    customText: nil,
                    idempotencyKey: "p-1"
                )
            )
            XCTFail("Expected confirm_required")
        } catch let err as RexAPIError {
            XCTAssertEqual(err.code, "confirm_required")
        }

        let ans = try await transport.answerPrompt(
            blockId: prompt.blockId,
            request: PromptAnswerRequest(
                promptId: prompt.promptId,
                optionId: "opt_allow_session",
                fingerprint: prompt.fingerprint,
                confirmed: true,
                customText: nil,
                idempotencyKey: "p-2"
            )
        )
        XCTAssertTrue(ans.verified)
        XCTAssertGreaterThanOrEqual(ans.waitMs, 300)
    }

    // MARK: - 10. Direct Rex rev-37 `layer.layout` Leaf Extraction

    func testDirectRexLayerLayoutExtraction() {
        let layout: [String: Any] = [
            "kind": "split",
            "first": [
                "block_id": "block:019af8a0-2001-7000-8000-000000000001",
                "rect": ["x": 0.0, "y": 0.0, "w": 0.5, "h": 1.0],
            ],
            "second": [
                "children": [
                    [
                        "block_id": "block:019af8a0-2002-7000-8000-000000000002",
                        "rect": ["x": 0.5, "y": 0.0, "w": 0.5, "h": 0.5],
                    ],
                    [
                        "block_id": "block:019af8a0-2003-7000-8000-000000000003",
                        "rect": ["x": 0.5, "y": 0.5, "w": 0.5, "h": 0.5],
                    ],
                ]
            ],
        ]
        let catalog: [String: [String: Any]] = [
            "block:019af8a0-2001-7000-8000-000000000001": [
                "title": "Bridge", "flavor": "terminal",
            ],
            "block:019af8a0-2002-7000-8000-000000000002": ["title": "VT", "flavor": "terminal"],
            "block:019af8a0-2003-7000-8000-000000000003": [
                "title": "Servers", "flavor": "terminal",
            ],
        ]
        let extracted = DirectRexTransport.extractLayerPanes(
            layers: [["kind": "tiled", "layout": layout]],
            fallbackBlocks: [],
            blockCatalog: catalog
        )
        XCTAssertEqual(extracted.count, 3)
        XCTAssertEqual(extracted[0].0, "tiled")
        XCTAssertEqual(
            extracted[0].1["block_id"] as? String,
            "block:019af8a0-2001-7000-8000-000000000001"
        )
        XCTAssertEqual(extracted[0].1["title"] as? String, "Bridge")
        let rect2 = extracted[2].1["rect"] as? [String: Double]
        XCTAssertEqual(rect2?["y"], 0.5)
    }

    // MARK: - 11. Theme Integrity & LiveKit SDK Linkage

    @MainActor
    func testAllFourThemesAndLiveKitLinkage() {
        XCTAssertEqual(RexThemeID.allCases.count, 4)
        for id in RexThemeID.allCases {
            let t = RexTheme.resolve(id)
            XCTAssertEqual(t.ansi16.count, 16)
            XCTAssertNotEqual(
                t.statusWorking, t.accent, "statusWorking must stay amber, never blue")
        }
        XCTAssertTrue(BosunLiveKitEngine.sdkLinked)
    }
}
