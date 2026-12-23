package dev.nathan.rex

import dev.nathan.rex.state.SharedPayload
import dev.nathan.rex.state.SharedPayloads
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * Nathan picked the share target on 2026-12-11: "Share text, links or images from any app into a
 * Rex session's composer". What is shared lands in the draft and is never sent for him.
 */
class SharedPayloadTest {
    @Test
    fun aSharedPageKeepsItsTitleAboveItsLink() {
        val payload =
            SharedPayloads.compose(
                subject = "LiveKit Agents docs",
                text = "https://docs.livekit.io/agents/",
                uris = emptyList(),
            )

        assertEquals("LiveKit Agents docs\nhttps://docs.livekit.io/agents/", payload?.text)
        assertEquals("LiveKit Agents docs", payload?.summary())
    }

    @Test
    fun aSubjectAlreadyInTheTextIsNotRepeated() {
        val payload = SharedPayloads.compose("Note", "Note: buy string", emptyList())

        assertEquals("Note: buy string", payload?.text)
    }

    @Test
    fun filesAloneAreAShareAndDuplicatesCollapse() {
        val uris = listOf("content://media/1", "content://media/1", "content://media/2", " ")
        val payload = SharedPayloads.compose(subject = null, text = null, uris = uris)

        assertEquals(SharedPayload(uris = listOf("content://media/1", "content://media/2")), payload)
        assertEquals("2 files", payload?.summary())
    }

    @Test
    fun anEmptyShareIsNothing() {
        assertNull(SharedPayloads.compose(subject = " ", text = "", uris = emptyList()))
    }

    @Test
    fun sharedTextJoinsTheDraftOnItsOwnLineAndNeverReplacesIt() {
        assertEquals("look at this", SharedPayloads.appendToDraft("", "look at this"))
        assertEquals("look at this", SharedPayloads.appendToDraft("  \n", "look at this"))
        assertEquals(
            "half a thought\nhttps://example.com",
            SharedPayloads.appendToDraft("half a thought \n", "https://example.com"),
        )
        assertEquals("kept", SharedPayloads.appendToDraft("kept", ""))
    }

    @Test
    fun theSummaryNamesTextAndFilesTogether() {
        val payload = SharedPayload(text = "\n  screenshot of the bug\nmore", uris = listOf("a"))

        assertEquals("screenshot of the bug · 1 file", payload.summary())
    }
}
