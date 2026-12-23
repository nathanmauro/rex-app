package dev.nathan.rex

import dev.nathan.rex.model.BlockActivity
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.TranscriptToolCall
import dev.nathan.rex.model.TranscriptTurn
import dev.nathan.rex.state.StreamStatus
import kotlinx.serialization.decodeFromString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class StreamStatusTest {
    private fun turn(
        id: String,
        role: String = "assistant",
        text: String = "",
        streaming: Boolean = false,
        tools: List<TranscriptToolCall> = emptyList(),
        thinking: String? = null,
        thinkingMs: Long? = null,
    ) =
        TranscriptTurn(
            turnId = id,
            blockId = "b",
            role = role,
            text = text,
            timestamp = "2026-12-11T00:00:00Z",
            streaming = streaming,
            tools = tools,
            thinking = thinking,
            thinkingMs = thinkingMs,
        )

    @Test
    fun `the agent's own word is shown, and a plain one when there is none`() {
        assertEquals("Pontificating…", StreamStatus.activityVerb(BlockActivity("Pontificating")))
        assertEquals("Seasoning…", StreamStatus.activityVerb(BlockActivity("Seasoning… ")))
        assertEquals("Working…", StreamStatus.activityVerb(null))
        assertEquals("Working…", StreamStatus.activityVerb(BlockActivity("")))
    }

    @Test
    fun `the clock runs from when the work began, ahead of the agent's own detail`() {
        val activity = BlockActivity("Seasoning", sinceMs = 1_000_000, detail = "↓ 47.7k tokens")

        assertEquals("8m 23s · ↓ 47.7k tokens", StreamStatus.activityDetail(activity, 1_503_000))
        assertEquals("0s · ↓ 47.7k tokens", StreamStatus.activityDetail(activity, 999_000))
        assertEquals(
            "thinking",
            StreamStatus.activityDetail(BlockActivity("X", null, "thinking"), 5),
        )
        assertEquals("", StreamStatus.activityDetail(null, 5))
    }

    @Test
    fun `elapsed time reads the way the agent writes it`() {
        assertEquals("8s", StreamStatus.formatElapsed(8_900))
        assertEquals("2m 13s", StreamStatus.formatElapsed(133_000))
        assertEquals("1h 2m", StreamStatus.formatElapsed(3_725_000))
    }

    @Test
    fun `a message with nothing to read yet is thinking, then says how long it thought`() {
        val live = turn("t1", streaming = true, thinkingMs = null, thinking = "")
        val kept = turn("t1", text = "Done.", thinking = "weighing it", thinkingMs = 4_200)
        val timeOnly = turn("t1", text = "Done.", thinkingMs = 400)

        assertEquals("Thinking…", StreamStatus.thinkingLabel(live))
        assertEquals("Thought for 4s", StreamStatus.thinkingLabel(kept))
        assertEquals("Thought briefly", StreamStatus.thinkingLabel(timeOnly))

        assertTrue(kept.hasThinking)
        assertTrue(timeOnly.hasThinking)
        assertFalse(turn("t2", text = "Plain.").hasThinking)
    }

    @Test
    fun `only the message that closes a reply carries its actions`() {
        val turns =
            listOf(
                turn("u1", role = "user", text = "go"),
                turn("a1", text = "Looking."),
                turn("a2", text = "Found it."),
                turn("u2", role = "user", text = "thanks"),
                turn("a3", text = "Welcome."),
            )

        assertFalse(StreamStatus.endsReply(turns, 0, working = false))
        assertFalse(StreamStatus.endsReply(turns, 1, working = false))
        assertTrue(StreamStatus.endsReply(turns, 2, working = false))
        assertTrue(StreamStatus.endsReply(turns, 4, working = false))

        // Still working: more of the reply may follow the newest message.
        assertFalse(StreamStatus.endsReply(turns, 4, working = true))
    }

    @Test
    fun `a transcript appears once, when a session that had none gets one`() {
        val without = BlockSummary(blockId = "b", sessionId = "s", windowId = "w")
        val with = without.copy(hasTranscript = true)

        assertTrue(StreamStatus.transcriptAppeared(before = without, now = with))

        // Already watched from the moment it was opened, or still nothing to watch.
        assertFalse(StreamStatus.transcriptAppeared(before = with, now = with))
        assertFalse(StreamStatus.transcriptAppeared(before = without, now = without))

        // The first roster after a cold start: opening the session is what subscribes.
        assertFalse(StreamStatus.transcriptAppeared(before = null, now = with))
        assertFalse(StreamStatus.transcriptAppeared(before = without, now = null))
    }

    @Test
    fun `the growth key moves when text, tools, thinking or the verb change`() {
        val base = turn("a1", text = "abc")
        val key = StreamStatus.growthKey(1, base, working = true, verb = "Baking")

        assertEquals(key, StreamStatus.growthKey(1, base.copy(), working = true, verb = "Baking"))
        assertNotEquals(key, StreamStatus.growthKey(1, base.copy(text = "abcd"), true, "Baking"))
        assertNotEquals(key, StreamStatus.growthKey(2, base, true, "Baking"))
        assertNotEquals(key, StreamStatus.growthKey(1, base, true, "Brewing"))
        assertNotEquals(key, StreamStatus.growthKey(1, base, false, "Baking"))
    }

    @Test
    fun `turns and blocks from a bridge decode with and without the new fields`() {
        val old = """{"turnId":"t","blockId":"b","role":"assistant","text":"hi","timestamp":"x"}"""
        val new =
            """{"turnId":"t","blockId":"b","role":"assistant","text":"hi","timestamp":"x",
               "thinking":null,"thinkingMs":1200,"futureField":1}"""

        assertNull(RexJson.decodeFromString<TranscriptTurn>(old).thinkingMs)
        assertEquals(1_200L, RexJson.decodeFromString<TranscriptTurn>(new).thinkingMs)

        val activity =
            RexJson.decodeFromString<BlockActivity>(
                """{"verb":"Seasoning","sinceMs":null,"detail":"thinking","extra":true}""",
            )

        assertEquals(BlockActivity("Seasoning", null, "thinking"), activity)
    }

    // 2026-12-11: a probe driven with `hc send` showed `<hc from="t3h4">Think hard … done.</hc>`
    // in its user bubble, markup and all.
    @Test
    fun `a message sent by another terminal shows its words and names the sender`() {
        val sent = StreamStatus.sent("<hc from=\"t3h4\">Think hard,\nthen reply done.</hc>")

        assertEquals("t3h4", sent.from)
        assertEquals("Think hard,\nthen reply done.", sent.text)
    }

    @Test
    fun `a wrapped message cut at the size cap still unwraps`() {
        val sent = StreamStatus.sent("<hc from=\"t3dc\">Run the whole picker test again from")

        assertEquals("t3dc", sent.from)
        assertEquals("Run the whole picker test again from", sent.text)
    }

    @Test
    fun `what a person typed is left as it is, even when it mentions the tag`() {
        val typed = "why does <hc from=\"t1\"> show up in my bubble?"
        val sent = StreamStatus.sent(typed)

        assertNull(sent.from)
        assertEquals(typed, sent.text)
    }
}
