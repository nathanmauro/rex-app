import Foundation
import RexCore
import RexCoreUI
import RexFixtures
import RexTerminalKit
import RexVoice
import RexWire
import XCTest

final class LensModelsTests: XCTestCase {
    private func loadBundledFixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(
            RexFixturesBundle.url(forFixture: name),
            "Missing bundled fixture \(name).json"
        )
        return try Data(contentsOf: url)
    }

    // MARK: - §4 64-bit Wire Integer Safety

    func testRevisionAndSequenceNewtypesExceedInt32Max() throws {
        let largeRev: UInt64 = 4_000_000_126
        let maxVal: UInt64 = UInt64.max

        struct Envelope: Codable, Equatable {
            let revision: RexRevision
            let seq: ControlSeq
            let offset: StreamOffset
        }

        let json = Data(
            """
            {
              "revision": 4000000126,
              "seq": 4000000127,
              "offset": \(maxVal)
            }
            """.utf8
        )
        let decoded = try JSONDecoder().decode(Envelope.self, from: json)
        XCTAssertEqual(decoded.revision, RexRevision(largeRev))
        XCTAssertEqual(decoded.revision.rawValue, 4_000_000_126)
        XCTAssertGreaterThan(decoded.revision, RexRevision(UInt64(Int32.max)))
        XCTAssertEqual(decoded.seq, ControlSeq(4_000_000_127))
        XCTAssertEqual(decoded.offset, StreamOffset(maxVal))

        let roundTripped = try JSONDecoder().decode(
            Envelope.self,
            from: try JSONEncoder().encode(decoded)
        )
        XCTAssertEqual(roundTripped, decoded)

        // Verify existing `StateSnapshot` and `SessionGroup` decode revisions > Int32.max safely.
        var stateObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: loadBundledFixture("demo-state")) as? [String: Any]
        )
        stateObj["revision"] = NSNumber(value: largeRev)
        if var sessions = stateObj["sessions"] as? [[String: Any]], !sessions.isEmpty {
            sessions[0]["revision"] = NSNumber(value: largeRev + 5)
            stateObj["sessions"] = sessions
        }
        let mutatedData = try JSONSerialization.data(withJSONObject: stateObj)
        let snap = try JSONDecoder().decode(StateSnapshot.self, from: mutatedData)
        XCTAssertEqual(snap.revision, largeRev)
        XCTAssertEqual(snap.rexRevision, RexRevision(largeRev))
        XCTAssertEqual(snap.sessions.first?.revision, largeRev + 5)
    }

    // MARK: - §5.1 Lineage

    func testDecodeLineageResponseWithRunsAgentsAndEpochs() throws {
        let json = Data(
            """
            {
              "ok": true,
              "protocolVersion": "rex-bridge.v1",
              "blockId": "block:019af8a0-2001-7000-8000-000000000001",
              "etag": "W/\\"abc123\\"",
              "generatedAt": "2026-12-08T18:00:00.000Z",
              "host": { "name": "my-mac" },
              "root": {
                "source": "claude",
                "sessionId": "sess-root-1",
                "title": "Bridge WS & Guarded Send",
                "cwd": "/Users/dev/Developer/proj/rex-app",
                "model": "claude-opus-5-5",
                "startedAt": "2026-12-08T17:00:00.000Z",
                "profile": "~/.claude"
              },
              "runs": [
                {
                  "runId": "wf_abc123",
                  "kind": "claude-workflow",
                  "name": "verify-core",
                  "summary": "All gates passed",
                  "status": "completed",
                  "startedAt": "2026-12-08T17:10:00.000Z",
                  "durationMs": 42000,
                  "agentCount": 2,
                  "totalTokens": 125000,
                  "totalToolCalls": 31,
                  "phases": [
                    {
                      "index": 0,
                      "title": "Review",
                      "detail": "Parallel security & correctness",
                      "done": 1,
                      "total": 1,
                      "status": "completed",
                      "stages": [
                        {
                          "agentId": "cw.wf_abc123.a1",
                          "label": "review:correctness",
                          "status": "done",
                          "verdict": "pass",
                          "summary": "No regressions found",
                          "model": "claude-opus-5-5",
                          "startedAt": "2026-12-08T17:10:01.000Z",
                          "durationMs": 18500,
                          "toolCalls": 12,
                          "tokens": 60000,
                          "hasTranscript": true
                        }
                      ]
                    }
                  ]
                }
              ],
              "agents": [
                {
                  "agentId": "c.sub1",
                  "parentAgentId": null,
                  "depth": 1,
                  "source": "claude",
                  "kind": "future-custom-agent-kind",
                  "label": "Distill prior session transcript",
                  "agentType": "general-purpose",
                  "status": "future-open-status",
                  "summary": "Summarized 4 commits",
                  "model": "claude-sonnet-5-5",
                  "startedAt": "2026-12-08T17:05:00.000Z",
                  "durationMs": 9200,
                  "toolCalls": 4,
                  "tokens": 18000,
                  "turnId": "turn-002",
                  "hasTranscript": true
                }
              ],
              "previousAgents": [
                {
                  "epochId": "ep-1",
                  "source": "claude",
                  "sessionId": "sess-prev-0",
                  "title": "Earlier investigation",
                  "startedAt": "2026-12-08T15:00:00.000Z",
                  "endedAt": "2026-12-08T16:59:00.000Z",
                  "current": false
                },
                {
                  "epochId": "ep-2",
                  "source": "claude",
                  "sessionId": "sess-root-1",
                  "title": "Bridge WS & Guarded Send",
                  "startedAt": "2026-12-08T17:00:00.000Z",
                  "endedAt": null,
                  "current": true
                }
              ],
              "truncated": false
            }
            """.utf8
        )

        let lineage = try JSONDecoder().decode(LineageResponse.self, from: json)
        XCTAssertTrue(lineage.ok)
        XCTAssertEqual(lineage.protocolVersion, "rex-bridge.v1")
        XCTAssertEqual(lineage.host.name, "my-mac")
        XCTAssertEqual(lineage.root?.sessionId, "sess-root-1")
        XCTAssertEqual(lineage.runs.count, 1)
        XCTAssertEqual(lineage.runs[0].phases[0].stages[0].agentId, "cw.wf_abc123.a1")
        XCTAssertEqual(lineage.runs[0].phases[0].stages[0].verdict, "pass")
        XCTAssertEqual(lineage.agents[0].kind, "future-custom-agent-kind")
        XCTAssertEqual(lineage.agents[0].status, "future-open-status")
        XCTAssertEqual(lineage.previousAgents.count, 2)
        XCTAssertTrue(lineage.previousAgents[1].current)
        XCTAssertFalse(lineage.truncated)
    }

    // MARK: - §5.3 Media & §5.4 Commands

    func testDecodeImageAttachmentAndCommandsResponse() throws {
        let imageJSON = Data(
            """
            {
              "mediaId": "AQIDBAUGBwgJCgsM.aBcDeFgHiJkLmNoP",
              "url": "/api/blocks/block%3A019af8a0-2001-7000-8000-000000000001/media/AQIDBAUGBwgJCgsM.aBcDeFgHiJkLmNoP",
              "mimeType": "image/png",
              "byteSize": 48120,
              "width": 1280,
              "height": 720,
              "label": "simulator-screenshot.png",
              "origin": "tool",
              "toolCallId": "toolu_01"
            }
            """.utf8
        )
        let attachment = try JSONDecoder().decode(ImageAttachment.self, from: imageJSON)
        XCTAssertEqual(attachment.id, attachment.mediaId)
        XCTAssertEqual(attachment.mimeType, "image/png")
        XCTAssertEqual(attachment.width, 1280)
        XCTAssertEqual(attachment.origin, "tool")

        let commandsJSON = Data(
            """
            {
              "ok": true,
              "protocolVersion": "rex-bridge.v1",
              "blockId": "block:019af8a0-2001-7000-8000-000000000001",
              "source": "claude",
              "commands": [
                {
                  "id": "cmd-1",
                  "turnId": "turn-003",
                  "agentId": "c.sub1",
                  "tool": "Bash",
                  "command": "bun test bridge/",
                  "description": "Run bridge unit suite",
                  "cwd": "/Users/dev/Developer/proj/rex-app",
                  "startedAt": "2026-12-08T17:20:00.000Z",
                  "durationMs": 1590,
                  "exitCode": 0,
                  "status": "ok",
                  "background": false,
                  "outputPreview": "39 pass, 0 fail",
                  "outputMediaId": null,
                  "truncated": false
                }
              ],
              "hasMore": true,
              "nextBefore": "cmd-1"
            }
            """.utf8
        )
        let response = try JSONDecoder().decode(CommandsResponse.self, from: commandsJSON)
        XCTAssertEqual(response.commands.count, 1)
        XCTAssertEqual(response.commands[0].exitCode, 0)
        XCTAssertEqual(response.commands[0].tool, "Bash")
        XCTAssertTrue(response.hasMore)
        XCTAssertEqual(response.nextBefore, "cmd-1")
    }

    // MARK: - §5.5 Extended Diff & §5.7 Additive Transcript Fields

    func testDecodeExtendedTranscriptAndDiffModels() throws {
        let transcriptJSON = Data(
            """
            {
              "ok": true,
              "blockId": "block:019af8a0-2001-7000-8000-000000000001",
              "agentId": "cw.wf_abc123.a1",
              "source": "claude",
              "profilePath": "~/.claude",
              "sessionFile": "/tmp/session.jsonl",
              "hasMore": false,
              "nextCursor": null,
              "totalTurns": 1,
              "cursor": {
                "oldest": "0",
                "newest": "4096",
                "fileSize": 52428800,
                "generation": "dev1-ino99-gen2"
              },
              "turns": [
                {
                  "turnId": "turn-1",
                  "blockId": "block:019af8a0-2001-7000-8000-000000000001",
                  "role": "assistant",
                  "text": "Verified patch.",
                  "timestamp": "2026-12-08T17:30:00.000Z",
                  "streaming": false,
                  "model": "claude-opus-5-5",
                  "durationMs": 2300,
                  "images": [
                    {
                      "mediaId": "img.1",
                      "url": "/api/blocks/b/media/img.1",
                      "mimeType": "image/webp",
                      "byteSize": 1024,
                      "width": 640,
                      "height": 480,
                      "label": null,
                      "origin": "user",
                      "toolCallId": null
                    }
                  ],
                  "handoffs": ["cw.wf_abc123.a2"],
                  "byteCursor": "1024..4096",
                  "truncated": false,
                  "tools": [
                    {
                      "toolId": "tool-1",
                      "name": "Bash",
                      "summary": "swift test",
                      "status": "ok",
                      "outputPreview": "Executed 5 tests",
                      "outputMediaId": "txt.overflow.1",
                      "exitCode": 0,
                      "durationMs": 1400,
                      "agentId": "cw.wf_abc123.a1"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )
        let tx = try JSONDecoder().decode(TranscriptResponse.self, from: transcriptJSON)
        XCTAssertEqual(tx.agentId, "cw.wf_abc123.a1")
        XCTAssertEqual(tx.cursor?.fileSize, 52_428_800)
        XCTAssertEqual(tx.turns[0].images?.count, 1)
        XCTAssertEqual(tx.turns[0].handoffs, ["cw.wf_abc123.a2"])
        XCTAssertEqual(tx.turns[0].byteCursor, "1024..4096")
        XCTAssertEqual(tx.turns[0].tools[0].outputMediaId, "txt.overflow.1")
        XCTAssertEqual(tx.turns[0].tools[0].exitCode, 0)

        let diffJSON = Data(
            """
            {
              "ok": true,
              "blockId": "block:019af8a0-2001-7000-8000-000000000001",
              "git": null,
              "truncated": false,
              "mode": "branch",
              "base": { "ref": "main", "sha": "534f37e", "mergeBaseSha": "534f37e" },
              "head": { "branch": "feat/core-extract", "sha": "abcdef1" },
              "bases": ["main", "origin/main"],
              "stats": { "filesChanged": 1, "additions": 10, "deletions": 2 },
              "files": [
                {
                  "fileId": "f-1",
                  "patchHash": "sha256:deadbeef",
                  "path": "shared/RexCore/Package.swift",
                  "oldPath": null,
                  "status": "added",
                  "binary": false,
                  "added": 10,
                  "removed": 2,
                  "additions": 10,
                  "deletions": 2,
                  "patch": "+// swift-tools-version: 6.0"
                }
              ]
            }
            """.utf8
        )
        let diff = try JSONDecoder().decode(DiffResponse.self, from: diffJSON)
        XCTAssertEqual(diff.branchMeta.mode, "branch")
        XCTAssertEqual(diff.branchMeta.base?.mergeBaseSha, "534f37e")
        XCTAssertEqual(diff.branchMeta.head?.branch, "feat/core-extract")
        XCTAssertEqual(diff.branchMeta.stats?.additions, 10)
        let ext = diff.files[0].asExtended
        XCTAssertEqual(ext.fileId, "f-1")
        XCTAssertEqual(ext.patchHash, "sha256:deadbeef")
        XCTAssertEqual(ext.effectiveAdditions, 10)
    }

    // MARK: - Golden Fixtures & Closed-Enum Stability

    func testExistingGoldenFixturesDecodeAndClosedEnumsUnchanged() throws {
        let decoder = JSONDecoder()

        let state = try decoder.decode(
            DemoStateFixture.self,
            from: loadBundledFixture("demo-state")
        )
        XCTAssertEqual(state.protocolVersion, "rex-bridge.v1")
        XCTAssertEqual(state.blocks.count, 8)
        XCTAssertEqual(state.sessions.count, 3)

        let transcripts = try decoder.decode(
            DemoTranscriptsFixture.self,
            from: loadBundledFixture("demo-transcripts")
        )
        XCTAssertEqual(transcripts.byBlockId.count, 5)
        let block2001Tx = try XCTUnwrap(
            transcripts.byBlockId["block:019af8a0-2001-7000-8000-000000000001"]
        )
        XCTAssertEqual(block2001Tx.turns.count, 4)
        XCTAssertNil(block2001Tx.cursor)
        XCTAssertNil(block2001Tx.agentId)
        XCTAssertNil(block2001Tx.turns[0].images)

        let diffs = try decoder.decode(
            DemoDiffsFixture.self,
            from: loadBundledFixture("demo-diffs")
        )
        XCTAssertEqual(diffs.byBlockId.count, 8)
        let block2001Diff = try XCTUnwrap(
            diffs.byBlockId["block:019af8a0-2001-7000-8000-000000000001"]
        )
        XCTAssertEqual(block2001Diff.files.count, 2)
        XCTAssertNil(block2001Diff.mode)
        XCTAssertNil(block2001Diff.files[0].patchHash)

        let screens = try decoder.decode(
            DemoScreensFixture.self,
            from: loadBundledFixture("demo-screens")
        )
        XCTAssertEqual(screens.byBlockId.count, 8)

        let actions = try decoder.decode(
            ActionsResponse.self,
            from: loadBundledFixture("demo-actions")
        )
        XCTAssertEqual(actions.actions.count, 14)

        // Closed scalar enums must keep their exact frozen case sets.
        XCTAssertEqual(AgentKind.allCases.map(\.rawValue), ["claude", "codex", "agy", "shell"])
        XCTAssertEqual(
            BlockState.allCases.map(\.rawValue),
            ["blocked", "error", "working", "done", "idle"]
        )
        XCTAssertEqual(VoiceMode.allCases.map(\.rawValue), ["operator", "session"])
        XCTAssertEqual(TransportMode.allCases.map(\.rawValue), ["bridge", "direct", "demo"])
    }

    // MARK: - Module Seam & Voice Sanity

    @MainActor
    func testTerminalKitWireAndVoiceSeamsCompileAndLink() {
        XCTAssertEqual(RexWireModule.apiRevision, 37)

        let grid = TerminalGrid(cols: 120, rows: 40, cellWidthPx: 8, cellHeightPx: 16)
        let theme = TerminalTheme(theme: .charcoal)
        XCTAssertEqual(theme.ansi16.count, 16)

        let caps: SurfaceCapabilities = [.ghosttySnapshot]
        XCTAssertTrue(caps.contains(.ghosttySnapshot))

        let events: [TerminalSessionEvent] = [
            .epochBegan(grid),
            .seed(.vt(Data("hi".utf8))),
            .output(Data("!".utf8)),
            .grid(grid),
            .theme(theme),
            .role(.driver),
            .fidelity(.approximate(.busy)),
            .ended(exitCode: 0),
        ]
        XCTAssertEqual(events.count, 8)
        XCTAssertEqual(TerminalOwnershipIntent.allCases, [.watch, .request, .take])

        XCTAssertTrue(BosunLiveKitEngine.sdkLinked)
        let coordinator = VoiceCoordinator()
        XCTAssertFalse(coordinator.isConnected)
        XCTAssertEqual(coordinator.visualState, .off)
    }
}
