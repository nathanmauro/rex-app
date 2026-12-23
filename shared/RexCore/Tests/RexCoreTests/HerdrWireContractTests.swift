import Foundation
import RexFixtures
import XCTest
import os

@testable import RexCore

final class HerdrWireContractTests: XCTestCase {
    private var herdrFixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/herdr-state.json")
    }

    func testDecodesHerdrStateFixtureLocalAndRemote() throws {
        let data = try Data(contentsOf: herdrFixtureURL)
        let snapshot = try JSONDecoder().decode(StateSnapshot.self, from: data)

        XCTAssertEqual(snapshot.host.herdrConnected, true)
        XCTAssertEqual(snapshot.host.herdrVersion, "0.9.4")
        XCTAssertEqual(
            snapshot.sessions.map(\.sessionId),
            [
                "session:019af8a0-1001-7000-8000-000000000001",
                "herdr-space:sp1",
                "herdr-space:~fleet~m2",
            ])

        let rexBlock = try XCTUnwrap(
            snapshot.blocks.first { $0.blockId == "block:019af8a0-2001-7000-8000-000000000001" }
        )
        XCTAssertEqual(rexBlock.backend, "rex")
        XCTAssertFalse(rexBlock.isHerdr)
        XCTAssertEqual(rexBlock.sourceBadgeLabel, "REX")

        let localHerdr = try XCTUnwrap(snapshot.blocks.first { $0.blockId == "herdr:t7" })
        XCTAssertEqual(localHerdr.backend, "herdr")
        XCTAssertTrue(localHerdr.isHerdr)
        XCTAssertFalse(localHerdr.isRemote)
        XCTAssertNil(localHerdr.remoteHost)
        XCTAssertEqual(localHerdr.herdrTerminalId, "t7")
        XCTAssertEqual(localHerdr.herdrSpaceId, "sp1")
        XCTAssertEqual(localHerdr.herdrTabId, "tab1")
        XCTAssertEqual(localHerdr.supportsGuestTyping, true)
        XCTAssertEqual(localHerdr.supportsResize, true)
        XCTAssertEqual(localHerdr.sourceBadgeLabel, "HRD")
        XCTAssertEqual(localHerdr.agent, .codex)
        XCTAssertEqual(localHerdr.state, .blocked)

        let remoteHerdr = try XCTUnwrap(snapshot.blocks.first { $0.blockId == "herdr:m2~t9" })
        XCTAssertEqual(remoteHerdr.backend, "herdr")
        XCTAssertTrue(remoteHerdr.isHerdr)
        XCTAssertTrue(remoteHerdr.isRemote)
        XCTAssertEqual(remoteHerdr.remoteHost, "m2")
        XCTAssertEqual(remoteHerdr.herdrTerminalId, "m2/t9")
        XCTAssertEqual(remoteHerdr.sessionId, "herdr-space:~fleet~m2")
        XCTAssertEqual(remoteHerdr.sourceBadgeLabel, "m2·HRD")
        XCTAssertEqual(remoteHerdr.agent, .shell)
        XCTAssertEqual(remoteHerdr.state, .idle)

        let remoteSpace = try XCTUnwrap(
            snapshot.sessions.first { $0.sessionId == "herdr-space:~fleet~m2" }
        )
        XCTAssertTrue(remoteSpace.isHerdr)
        XCTAssertEqual(remoteSpace.remoteHost, "m2")
        XCTAssertEqual(remoteSpace.sourceBadgeLabel, "m2·HRD")

        let focus = try XCTUnwrap(snapshot.activeFocus)
        XCTAssertEqual(focus.seq, 7)
        XCTAssertEqual(focus.backend, "herdr")
        XCTAssertEqual(focus.blockId, "herdr:t7")
        XCTAssertEqual(focus.byBackend.rex, "block:019af8a0-2001-7000-8000-000000000001")
        XCTAssertEqual(focus.byBackend.herdr, "herdr:t7")

        let bundledURL = try XCTUnwrap(RexFixturesBundle.url(forFixture: "herdr-state"))
        XCTAssertEqual(try Data(contentsOf: bundledURL), data)
    }

    func testBackwardsCompatibilityWithPreHerdrJSON() throws {
        let demoURL = try XCTUnwrap(RexFixturesBundle.url(forFixture: "demo-state"))
        let snapshot = try JSONDecoder().decode(StateSnapshot.self, from: Data(contentsOf: demoURL))

        XCTAssertNil(snapshot.host.herdrConnected)
        XCTAssertNil(snapshot.host.herdrVersion)
        XCTAssertNil(snapshot.activeFocus)

        let first = try XCTUnwrap(snapshot.blocks.first)
        XCTAssertNil(first.backend)
        XCTAssertNil(first.remoteHost)
        XCTAssertNil(first.herdrTerminalId)
        XCTAssertNil(first.herdrSpaceId)
        XCTAssertNil(first.herdrTabId)
        XCTAssertNil(first.supportsGuestTyping)
        XCTAssertNil(first.supportsResize)
        XCTAssertFalse(first.isHerdr)
        XCTAssertEqual(first.sourceBadgeLabel, "REX")

        let legacyHealthJSON = Data(
            """
            {
              "ok": true,
              "protocolVersion": "rex-bridge.v1",
              "version": "0.1.0",
              "mode": "live",
              "rexConnected": true,
              "rexApiRevision": 37,
              "rexServerVersion": "1.0.2",
              "bosunAvailable": false,
              "sttAvailable": false,
              "hostName": "my-mac",
              "uptimeMs": 1000,
              "now": "2026-12-09T00:00:00.000Z"
            }
            """.utf8
        )
        let health = try JSONDecoder().decode(HealthResponse.self, from: legacyHealthJSON)
        XCTAssertNil(health.herdrConnected)
        XCTAssertNil(health.herdrVersion)
    }

    func testDecodesFocusChangedTerminalReadyAndDirectBinaryHandler() async throws {
        let transport = BridgeTransport(baseURLString: "http://127.0.0.1:7460")
        let receivedBinary = OSAllocatedUnfairLock(initialState: [Data]())

        await transport.registerBinaryStreamHandler(
            { payload in
                receivedBinary.withLock { $0.append(payload) }
            },
            for: 9
        )

        var iterator = transport.events.makeAsyncIterator()

        let readyFrame = Data(
            """
            {
              "t": "terminal_ready",
              "blockId": "herdr:t7",
              "streamId": 9,
              "cols": 132,
              "rows": 40,
              "mode2004": true,
              "altScreen": false,
              "ownerClientId": "herdr",
              "reset": true,
              "historyLines": 200,
              "hasMoreHistory": true
            }
            """.utf8
        )
        await transport.handleTextFrame(readyFrame)

        // Binary payload for streamId 9 must hit the registered handler instead of `events`.
        var frame = Data([0x01, 9])
        frame.append(contentsOf: "hello-vt".utf8)
        await transport.handleBinaryFrame(frame)

        let focusFrame = Data(
            """
            {
              "t": "focus_changed",
              "activeFocus": {
                "seq": 12,
                "updatedAt": "2026-12-09T01:02:03.000Z",
                "backend": "herdr",
                "blockId": "herdr:t7",
                "byBackend": {
                  "rex": "block:1",
                  "herdr": "herdr:t7"
                }
              }
            }
            """.utf8
        )
        await transport.handleTextFrame(focusFrame)

        let first = await iterator.next()
        guard
            case .terminalReady(
                let blockId,
                let streamId,
                let cols,
                let rows,
                _,
                _,
                let owner,
                let reset,
                let historyLines,
                let hasMoreHistory
            ) = first
        else {
            XCTFail("Expected terminalReady, got \(String(describing: first))")
            return
        }
        XCTAssertEqual(blockId, "herdr:t7")
        XCTAssertEqual(streamId, 9)
        XCTAssertEqual(cols, 132)
        XCTAssertEqual(rows, 40)
        XCTAssertEqual(owner, "herdr")
        XCTAssertTrue(reset)
        XCTAssertEqual(historyLines, 200)
        XCTAssertEqual(hasMoreHistory, true)

        // Immediately following event in `events` must be focusChanged (binary chunk bypassed it).
        let second = await iterator.next()
        guard case .focusChanged(let focus) = second else {
            XCTFail(
                "Expected focusChanged right after terminalReady, got \(String(describing: second))"
            )
            return
        }
        XCTAssertEqual(focus.seq, 12)
        XCTAssertEqual(focus.backend, "herdr")
        XCTAssertEqual(focus.byBackend["herdr"], "herdr:t7")
        XCTAssertEqual(focus.byBackend["rex"], "block:1")

        XCTAssertEqual(receivedBinary.withLock { $0 }, [Data("hello-vt".utf8)])

        let welcomeFrame = Data(
            """
            {
              "t": "welcome",
              "herdrConnected": true,
              "herdrVersion": "0.9.5"
            }
            """.utf8
        )
        await transport.handleTextFrame(welcomeFrame)
        let welcomeConnected = await transport.welcomeHerdrConnected
        let welcomeVersion = await transport.welcomeHerdrVersion
        XCTAssertEqual(welcomeConnected, true)
        XCTAssertEqual(welcomeVersion, "0.9.5")
    }
}
