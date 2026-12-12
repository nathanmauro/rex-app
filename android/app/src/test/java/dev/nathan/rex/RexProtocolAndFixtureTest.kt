package dev.nathan.rex

import dev.nathan.rex.model.ActionsResponse
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.DemoDiffsFixture
import dev.nathan.rex.model.DemoScreensFixture
import dev.nathan.rex.model.DemoStateFixture
import dev.nathan.rex.model.DemoTranscriptsFixture
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.OscStatusRecord
import dev.nathan.rex.model.PaneRect
import dev.nathan.rex.model.ProcessInfo
import dev.nathan.rex.model.ProcessNode
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptKind
import dev.nathan.rex.model.PulseFilter
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SendRequest
import dev.nathan.rex.model.ThemeId
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.state.DeepLinkRouter
import dev.nathan.rex.transport.DemoOfflineTransport
import dev.nathan.rex.ui.spaces.hitTestPaneRect
import java.io.File
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RexProtocolAndFixtureTest {
    private fun fixtureFile(name: String): File {
        val candidates =
            listOf(
                File("../../shared/fixtures/$name"),
                File("../shared/fixtures/$name"),
                File("shared/fixtures/$name"),
            )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate shared fixture $name from ${File(".").absolutePath}")
    }

    private fun readFixture(name: String): String = fixtureFile(name).readText()

    @Test
    fun decodesAllGoldenSharedFixturesVerbatim() {
        val state = RexJson.decodeFromString<DemoStateFixture>(readFixture("demo-state.json"))
        val transcripts =
            RexJson.decodeFromString<DemoTranscriptsFixture>(readFixture("demo-transcripts.json"))
        val screens = RexJson.decodeFromString<DemoScreensFixture>(readFixture("demo-screens.json"))
        val diffs = RexJson.decodeFromString<DemoDiffsFixture>(readFixture("demo-diffs.json"))
        val actions = RexJson.decodeFromString<ActionsResponse>(readFixture("demo-actions.json"))

        assertEquals("rex-bridge.v1", state.protocolVersion)
        assertEquals("demo", state.mode)
        assertEquals(8, state.blocks.size)
        assertEquals(3, state.sessions.size)
        assertEquals(2, state.attentionCount)
        assertEquals(state.counts, PulseRules.computeCounts(state.blocks))
        assertEquals(state.attentionCount, PulseRules.attentionCount(state.blocks))
        assertEquals(5, transcripts.byBlockId.size)
        assertEquals(8, screens.byBlockId.size)
        assertEquals(8, diffs.byBlockId.size)
        assertEquals(14, actions.actions.size)

        // All 8 golden UUIDv7 block IDs deliberately share prefix "019af8a0" (Invariant 1).
        val prefixes = state.blocks.map { it.blockId.removePrefix("block:").take(8) }.toSet()
        assertEquals(setOf("019af8a0"), prefixes)
        assertEquals(8, state.blocks.map { it.blockId }.toSet().size)
    }

    @Test
    fun canonicalPulseSortMatchesPinnedUrgencyTimestampAndFullBlockIdTieBreak() {
        val state = RexJson.decodeFromString<DemoStateFixture>(readFixture("demo-state.json"))
        val shuffled = state.blocks.reversed()
        val sorted = PulseRules.sortCanonical(shuffled)
        assertEquals(state.blocks.map { it.blockId }, sorted.map { it.blockId })

        // Verify shared-prefix UUIDv7 tie-break with identical timestamp, pinned, and state.
        val b2 =
            BlockSummary(
                blockId = "block:019af8a0-2002-7000-8000-000000000002",
                sessionId = "session:019af8a0-1001-7000-8000-000000000001",
                windowId = "window:019af8a0-1101-7000-8000-000000000001",
                state = BlockState.WORKING,
                updatedAt = "2026-12-08T03:00:00.000Z",
            )
        val b1 = b2.copy(blockId = "block:019af8a0-2001-7000-8000-000000000001")
        val pinnedIdle =
            b2.copy(
                blockId = "block:019af8a0-9999-7000-8000-000000000009",
                pinned = true,
                state = BlockState.IDLE,
            )
        val pinnedBlocked =
            b2.copy(
                blockId = "block:019af8a0-8888-7000-8000-000000000008",
                pinned = true,
                state = BlockState.BLOCKED,
            )

        val ordered = PulseRules.sortCanonical(listOf(b2, pinnedIdle, b1, pinnedBlocked))
        assertEquals(
            listOf(pinnedBlocked.blockId, pinnedIdle.blockId, b1.blockId, b2.blockId),
            ordered.map { it.blockId },
        )
    }

    @Test
    fun attentionCountExcludesMutedBlockedAndNeedsYouIncludesError() {
        val pinnedBlocked =
            BlockSummary(
                blockId = "block:019af8a0-0001",
                sessionId = "s:1",
                windowId = "w:1",
                pinned = true,
                muted = false,
                state = BlockState.BLOCKED,
            )
        val mutedBlocked =
            pinnedBlocked.copy(blockId = "block:019af8a0-0002", pinned = false, muted = true)
        val err =
            pinnedBlocked.copy(
                blockId = "block:019af8a0-0003",
                pinned = false,
                state = BlockState.ERROR,
            )
        val list = listOf(pinnedBlocked, mutedBlocked, err)

        assertEquals(1, PulseRules.attentionCount(list))
        val counts = PulseRules.computeCounts(list)
        assertEquals(2, counts.blocked)
        assertEquals(1, counts.error)
        assertEquals(3, counts.needsYou)
        assertEquals(
            listOf(pinnedBlocked.blockId),
            PulseRules.attentionTargets(list).map { it.blockId },
        )

        // Falls back to non-muted error blocks when no non-muted blocked blocks exist.
        assertEquals(
            listOf(err.blockId),
            PulseRules.attentionTargets(listOf(mutedBlocked, err)).map { it.blockId },
        )
    }

    @Test
    fun osc7501FiltersStaleChildAndElevatesActiveBlockedChildOverIdleRoot() {
        val process =
            ProcessInfo(
                child = ProcessNode(pid = 42010, name = "login", argv0 = "login"),
                foreground =
                    ProcessNode(pid = 42155, name = "2.1.339", argv0 = "claude", cwd = "/repo"),
                ancestors = listOf(ProcessNode(pid = 42018, name = "zsh", argv0 = "-zsh")),
            )
        val raw =
            listOf(
                OscStatusRecord(
                    id = "subagent-old-99",
                    state = BlockState.BLOCKED,
                    kind = PromptKind.PERMISSION,
                    app = "claude-code",
                    ownerPid = 39812,
                    ownerName = "node",
                    updatedAt = "2026-12-08T02:40:00.000Z",
                ),
                OscStatusRecord(
                    id = null,
                    state = BlockState.IDLE,
                    app = "claude-code",
                    ownerPid = 42155,
                    ownerName = "2.1.339",
                    updatedAt = "2026-12-08T02:59:10.000Z",
                ),
                OscStatusRecord(
                    id = "subagent-watchdog-1",
                    state = BlockState.BLOCKED,
                    kind = PromptKind.QUESTION,
                    app = "claude-code",
                    message = "Choose handover timeout",
                    ownerPid = 42155,
                    ownerName = "2.1.339",
                    updatedAt = "2026-12-08T02:59:12.000Z",
                ),
            )

        val result = PulseRules.normalizeOscRecords(raw, process)
        assertEquals(BlockState.BLOCKED, result.effectiveState)
        assertEquals(PromptKind.QUESTION, result.blockedKind)
        assertTrue(result.elevatedChildStatus)
        assertTrue(result.records.first { it.id == "subagent-old-99" }.stale)
        assertFalse(result.records.first { it.id == "subagent-watchdog-1" }.stale)
        assertTrue(result.records.first { it.id == "subagent-watchdog-1" }.elevated)
        assertEquals("/repo", process.preferredCwd())
    }

    @Test
    fun bosunDeviceAllowlistAndSecretRedactionWork() {
        assertTrue(PulseRules.isValidBosunDevice("pixel-app"))
        assertTrue(PulseRules.isValidBosunDevice("ipad-app"))
        assertTrue(PulseRules.isValidBosunDevice("test-android-rex"))
        assertFalse(PulseRules.isValidBosunDevice("rex-pixel"))
        assertFalse(PulseRules.isValidBosunDevice("iphone-app"))
        assertFalse(PulseRules.isValidBosunDevice("test_bad"))

        val redacted =
            PulseRules.redactSecrets("Auth Bearer abcdef1234567890 key sk-proj1234567890abcd")
        assertFalse(redacted.contains("abcdef1234567890"))
        assertFalse(redacted.contains("sk-proj1234567890abcd"))
        assertTrue(redacted.contains("[REDACTED]"))
    }

    @Test
    fun deepLinkRouterParsesLiteralAndEncodedBlockIdsSafely() {
        val literal =
            DeepLinkRouter.parseUri(
                "rexapp://session/block:019af8a0-2001-7000-8000-000000000001?tab=terminal",
            )
        assertNotNull(literal)
        assertEquals("session", literal?.route)
        assertEquals("block:019af8a0-2001-7000-8000-000000000001", literal?.blockId)
        assertEquals(DetailTab.TERMINAL, literal?.tab)

        val encoded =
            DeepLinkRouter.parseUri(
                "rexapp://session/block%3A019af8a0-2005-7000-8000-000000000005?tab=inspect",
            )
        assertEquals("block:019af8a0-2005-7000-8000-000000000005", encoded?.blockId)
        assertEquals(DetailTab.INSPECT, encoded?.tab)

        val pulse = DeepLinkRouter.parseUri("rexapp://pulse?filter=needs_you&agent=claude,codex")
        assertEquals(PulseFilter.NEEDS_YOU, pulse?.filter)
        assertEquals(setOf(AgentKind.CLAUDE, AgentKind.CODEX), pulse?.agents)

        val theme = DeepLinkRouter.parseUri("rexapp://theme/tokyo-night&next=spaces")
        assertEquals(ThemeId.TOKYO_NIGHT, theme?.themeId)
        assertEquals("spaces", theme?.route)

        val voice =
            DeepLinkRouter.parseUri(
                "rexapp://voice?mode=session&block=block%3A019af8a0-2005-7000-8000-000000000005",
            )
        assertEquals(true, voice?.voiceSheetOpen)
        assertEquals(VoiceMode.SESSION, voice?.voiceMode)
        assertEquals("block:019af8a0-2005-7000-8000-000000000005", voice?.blockId)
    }

    @Test
    fun paneRectHitTestSelectsExactPaneAndPrefersFloatingLayer() {
        val panes =
            listOf(
                PaneRect(
                    blockId = "block:019af8a0-left",
                    layer = "tiled",
                    x = 0f,
                    y = 0f,
                    w = 0.55f,
                    h = 1f,
                ),
                PaneRect(
                    blockId = "block:019af8a0-top-r",
                    layer = "tiled",
                    x = 0.55f,
                    y = 0f,
                    w = 0.45f,
                    h = 0.5f,
                ),
                PaneRect(
                    blockId = "block:019af8a0-bot-r",
                    layer = "tiled",
                    x = 0.55f,
                    y = 0.5f,
                    w = 0.45f,
                    h = 0.5f,
                ),
                PaneRect(
                    blockId = "block:019af8a0-float",
                    layer = "floating",
                    x = 0.4f,
                    y = 0.4f,
                    w = 0.2f,
                    h = 0.2f,
                ),
            )
        assertEquals("block:019af8a0-left", hitTestPaneRect(panes, 0.2f, 0.5f)?.blockId)
        assertEquals("block:019af8a0-top-r", hitTestPaneRect(panes, 0.8f, 0.2f)?.blockId)
        assertEquals("block:019af8a0-bot-r", hitTestPaneRect(panes, 0.8f, 0.8f)?.blockId)
        assertEquals("block:019af8a0-float", hitTestPaneRect(panes, 0.5f, 0.5f)?.blockId)
    }

    @Test
    fun demoOfflineTransportEnforcesGuardsIdempotencyAndSearch() = runTest {
        val demo =
            DemoOfflineTransport(
                stateJson = readFixture("demo-state.json"),
                transcriptsJson = readFixture("demo-transcripts.json"),
                screensJson = readFixture("demo-screens.json"),
                diffsJson = readFixture("demo-diffs.json"),
                actionsJson = readFixture("demo-actions.json"),
                armingDelayEnabled = false,
            )

        val blockedId = "block:019af8a0-2001-7000-8000-000000000001"
        val no2004Id = "block:019af8a0-2007-7000-8000-000000000007"
        val workingId = "block:019af8a0-2002-7000-8000-000000000002"

        // 1. Sending to a blocked pane fails closed with agent_blocked.
        val blockedErr =
            demo
                .sendMessage(blockedId, SendRequest(text = "hi", idempotencyKey = "k-1"))
                .exceptionOrNull() as RexApiException
        assertEquals("agent_blocked", blockedErr.code)

        // 2. Multi-line send to DEC 2004 OFF pane fails with mode_2004_off, passes with
        // flattenNewlines.
        val m2004Err =
            demo
                .sendMessage(no2004Id, SendRequest(text = "line1\nline2", idempotencyKey = "k-2"))
                .exceptionOrNull() as RexApiException
        assertEquals("mode_2004_off", m2004Err.code)

        val okSend =
            demo
                .sendMessage(
                    no2004Id,
                    SendRequest(
                        text = "line1\nline2",
                        idempotencyKey = "k-3",
                        flattenNewlines = true,
                    ),
                )
                .getOrThrow()
        assertEquals("sent", okSend.status)

        // 3. Same idempotencyKey + same payload -> deduped; different payload -> 409 mismatch.
        val deduped =
            demo
                .sendMessage(
                    no2004Id,
                    SendRequest(
                        text = "line1\nline2",
                        idempotencyKey = "k-3",
                        flattenNewlines = true,
                    ),
                )
                .getOrThrow()
        assertEquals("deduped", deduped.status)

        val dupErr =
            demo
                .sendMessage(no2004Id, SendRequest(text = "different", idempotencyKey = "k-3"))
                .exceptionOrNull() as RexApiException
        assertEquals("duplicate_idempotency_key", dupErr.code)

        // 4. Widening prompt option requires confirmed = true.
        val confirmErr =
            demo
                .answerPrompt(
                    blockedId,
                    PromptAnswerRequest(
                        promptId = "prompt:019af8a0-5001-7000-8000-000000000001",
                        optionId = "opt_allow_session",
                        fingerprint = "fp_9b2c4e18a7f031d6",
                        confirmed = false,
                        idempotencyKey = "p-1",
                    ),
                )
                .exceptionOrNull() as RexApiException
        assertEquals("confirm_required", confirmErr.code)

        val answered =
            demo
                .answerPrompt(
                    blockedId,
                    PromptAnswerRequest(
                        promptId = "prompt:019af8a0-5001-7000-8000-000000000001",
                        optionId = "opt_allow_session",
                        fingerprint = "fp_9b2c4e18a7f031d6",
                        confirmed = true,
                        idempotencyKey = "p-2",
                    ),
                )
                .getOrThrow()
        assertEquals("accepted", answered.status)
        assertEquals(1, demo.fetchState().getOrThrow().attentionCount)

        // 5. Closing active working pane requires confirmation.
        val closeErr =
            demo.closeBlock(workingId, confirmed = false).exceptionOrNull() as RexApiException
        assertEquals("confirm_required", closeErr.code)

        // 6. Meta patch updates pin & unread count cleanly.
        val metaResp =
            demo.patchMeta(no2004Id, MetaPatchRequest(pinned = true, unread = false)).getOrThrow()
        assertTrue(metaResp.meta.pinned)
        assertEquals(0, metaResp.meta.unreadCount)

        // 7. Cross-session search returns both roster & highlighted transcript hits.
        val search = demo.search("watchdog", scope = SearchScope.ALL).getOrThrow()
        assertTrue(search.rosterHits.isNotEmpty())
        assertTrue(search.transcriptHits.isNotEmpty())
        val hit = search.transcriptHits.first()
        assertEquals(
            "watchdog",
            hit.snippet.substring(hit.matchStart, hit.matchStart + hit.matchLength).lowercase(),
        )

        demo.stop()
    }
}
