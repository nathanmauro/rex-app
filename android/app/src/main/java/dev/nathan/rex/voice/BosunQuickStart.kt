package dev.nathan.rex.voice

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import dev.nathan.rex.data.RexPreferences
import dev.nathan.rex.model.DEFAULT_BOSUN_KIND
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.DirectRexTransport
import dev.nathan.rex.transport.RexTransport
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Starts or takes over Bosun voice without Rex's screens: the Quick Settings tile's way in.
 *
 * The voice engine belongs to the app's view model, which does not exist when a tile is tapped with
 * Rex closed. This builds the little it needs (a token and a claim over HTTP) from the saved
 * settings instead.
 */
object BosunQuickStart {
    enum class Outcome {
        STARTED,
        NEEDS_MIC_PERMISSION,
        NOT_IN_DEMO_MODE,
    }

    private const val TAG = "RexBosunQuickStart"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** Joins the room if needed and makes this phone the one Bosun talks to. */
    fun talkHere(context: Context): Outcome {
        val app = context.applicationContext
        val prefs = RexPreferences(app)

        if (prefs.transportMode == TransportMode.DEMO) {
            return Outcome.NOT_IN_DEMO_MODE
        }

        if (!hasMicPermission(app)) {
            return Outcome.NEEDS_MIC_PERMISSION
        }

        val transport = transportFrom(prefs)

        if (RexVoiceService.tokenProvider == null) {
            RexVoiceService.tokenProvider = { identity -> fetchToken(transport, identity) }
        }

        // The claim wakes Bosun's helper on the Mac; the service claims the room once it is in.
        scope.launch {
            transport.claimVoice().onFailure { err -> Log.w(TAG, "Voice claim failed", err) }
        }

        val live = RexVoiceService.snapshot.value

        if (live.connected) {
            RexVoiceService.dispatch(app, RexVoiceService.ACTION_TALK_HERE)
        } else {
            RexVoiceService.dispatch(app, RexVoiceService.ACTION_JOIN) {
                putExtra(RexVoiceService.EXTRA_IDENTITY, prefs.bosunDeviceId)
                putExtra(RexVoiceService.EXTRA_PTT, prefs.pushToTalkDefault)
                putExtra(RexVoiceService.EXTRA_TALK, true)
            }
        }

        return Outcome.STARTED
    }

    fun stop(context: Context) {
        RexVoiceService.dispatch(context.applicationContext, RexVoiceService.ACTION_STOP)
    }

    fun hasMicPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun transportFrom(prefs: RexPreferences): RexTransport =
        when (prefs.transportMode) {
            TransportMode.DIRECT ->
                DirectRexTransport(
                    rawBaseUrl = prefs.directRexUrl,
                    bosunDirectUrl = prefs.bosunDirectUrl,
                    preferences = prefs,
                )

            else -> BridgeTransport(rawBaseUrl = prefs.bridgeUrl)
        }

    private suspend fun fetchToken(
        transport: RexTransport,
        identity: String,
    ): Pair<String, String>? {
        val token = transport.fetchVoiceToken(identity, DEFAULT_BOSUN_KIND).getOrNull()

        if (token == null || token.url.isBlank() || token.token.isBlank()) {
            return null
        }

        return token.url to token.token
    }
}
