package dev.nathan.rex

import dev.nathan.rex.voice.BosunTileState
import dev.nathan.rex.voice.RexVoiceService.LiveSnapshot
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * Nathan, 2026-12-11: "make the boatswain actions actionable from a widget or something". The
 * tile's state decides what a tap does: off and standby talk here, connecting and live hang up.
 */
class BosunTileStateTest {
    @Test
    fun aClosedCallIsOff() {
        val state = BosunTileState.of(LiveSnapshot())

        assertEquals(BosunTileState.OFF, state)
        assertEquals("Tap to talk", state.subtitle(LiveSnapshot()))
    }

    @Test
    fun joiningOrReconnectingIsConnecting() {
        assertEquals(BosunTileState.CONNECTING, BosunTileState.of(LiveSnapshot(connecting = true)))
        assertEquals(
            BosunTileState.CONNECTING,
            BosunTileState.of(LiveSnapshot(connected = true, reconnecting = true)),
        )
    }

    @Test
    fun inTheRoomWhileAnotherDeviceTalksIsStandby() {
        val live = LiveSnapshot(connected = true, selfIdentity = "pixel", activeIdentity = "mac")
        val state = BosunTileState.of(live)

        assertEquals(BosunTileState.STANDBY, state)
        assertEquals("On mac", state.subtitle(live))
        assertEquals("Standby", state.subtitle(live.copy(activeIdentity = "")))
    }

    @Test
    fun talkingHereIsLive() {
        val live = LiveSnapshot(connected = true, selfIdentity = "pixel", activeIdentity = "pixel")
        val state = BosunTileState.of(live)

        assertEquals(BosunTileState.LIVE, state)
        assertEquals("Live", state.subtitle(live))
        assertEquals("Live · muted", state.subtitle(live.copy(userMuted = true)))
    }
}
