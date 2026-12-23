package dev.nathan.rex.voice

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

/**
 * Quick Settings tile for Bosun voice (Nathan, 2026-12-11: "make the boatswain actions actionable
 * from a widget or something").
 *
 * One tap from anywhere: off starts Bosun and talks here, standby takes the conversation over, live
 * hangs up. Mute, Talk and Stop stay on the call notification.
 */
class BosunTileService : TileService() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var watching: Job? = null

    override fun onStartListening() {
        watching?.cancel()
        watching = scope.launch { RexVoiceService.snapshot.collect(::render) }
    }

    override fun onStopListening() {
        watching?.cancel()
        watching = null
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    override fun onClick() {
        when (BosunTileState.of(RexVoiceService.snapshot.value)) {
            BosunTileState.LIVE,
            BosunTileState.CONNECTING -> BosunQuickStart.stop(this)

            // A voice that can drive agents must not start from a locked phone.
            BosunTileState.OFF,
            BosunTileState.STANDBY -> if (isLocked) unlockAndRun(::startTalking) else startTalking()
        }
    }

    /**
     * Android only lets a microphone service start from an app that is on screen, so the tap goes
     * through an invisible activity that starts it and closes.
     */
    private fun startTalking() {
        val launch =
            Intent(this, BosunTileActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pending =
                PendingIntent.getActivity(
                    this,
                    0,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )

            startActivityAndCollapse(pending)
        } else {
            @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated")
            startActivityAndCollapse(launch)
        }
    }

    private fun render(live: RexVoiceService.LiveSnapshot) {
        val tile = qsTile ?: return
        val state = BosunTileState.of(live)

        tile.state = if (state == BosunTileState.OFF) Tile.STATE_INACTIVE else Tile.STATE_ACTIVE
        tile.subtitle = state.subtitle(live)
        tile.updateTile()
    }
}

/** What the tile shows, and so what a tap on it does. */
enum class BosunTileState {
    OFF,
    CONNECTING,
    STANDBY,
    LIVE;

    fun subtitle(live: RexVoiceService.LiveSnapshot): String =
        when (this) {
            OFF -> "Tap to talk"
            CONNECTING -> "Connecting…"
            STANDBY -> if (live.activeIdentity.isBlank()) "Standby" else "On ${live.activeIdentity}"

            LIVE -> if (live.userMuted) "Live · muted" else "Live"
        }

    companion object {
        fun of(live: RexVoiceService.LiveSnapshot): BosunTileState =
            when {
                live.connecting || live.reconnecting -> CONNECTING
                !live.connected -> OFF
                live.activeIdentity == live.selfIdentity -> LIVE
                else -> STANDBY
            }
    }
}
