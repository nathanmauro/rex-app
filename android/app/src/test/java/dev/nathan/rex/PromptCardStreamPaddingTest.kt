package dev.nathan.rex

import dev.nathan.rex.ui.detail.streamBottomPaddingDp
import dev.nathan.rex.ui.detail.streamJumpBottomPaddingDp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2026-12-10, Pixel 10 Pro XL: a question card with four options and a reply field stood about
 * 300dp tall over a stream that reserved a fixed 250dp, so the agent's last lines before the
 * question could not be scrolled into view. Nathan: "I would like to be able to collapse these so I
 * can scroll and read what is behind it".
 */
class PromptCardStreamPaddingTest {
    @Test
    fun streamClearsATallCard() {
        assertEquals(328, streamBottomPaddingDp(promptShown = true, measuredCardDp = 300))
    }

    @Test
    fun collapsedCardGivesTheStreamBack() {
        assertEquals(72, streamBottomPaddingDp(promptShown = true, measuredCardDp = 44))
    }

    @Test
    fun fixedRoomCoversTheFrameBeforeTheFirstMeasurement() {
        assertEquals(250, streamBottomPaddingDp(promptShown = true, measuredCardDp = 0))
    }

    // 2026-12-11, emulator set to the Pixel 10: the stream ended 20dp above the dock, so the live
    // status line ("Mulling… 25s · ↓ 122 tokens") ran under the Voice capsule floating there.
    @Test
    fun noCardStillClearsTheVoiceCapsule() {
        val capsuleTopAboveDock = 10 + 48

        val room = streamBottomPaddingDp(promptShown = false, measuredCardDp = 300)

        assertEquals(66, room)
        assertTrue(room > capsuleTopAboveDock)
    }

    @Test
    fun jumpButtonStaysLowUntilACardLiftsIt() {
        assertEquals(12, streamJumpBottomPaddingDp(promptShown = false, measuredCardDp = 300))
        assertEquals(320, streamJumpBottomPaddingDp(promptShown = true, measuredCardDp = 300))
    }
}
