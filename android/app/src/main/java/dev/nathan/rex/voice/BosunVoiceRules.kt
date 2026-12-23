package dev.nathan.rex.voice

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Pure Bosun LiveKit v2 call arbitration, reconnect policy, and per-direction media stall watchdog
 * rules (direct parity with `bosun/android/CallRules.kt`).
 */
object BosunVoiceRules {
    const val DEFAULT_DEVICE = "pixel-app"
    const val DEFAULT_KIND = "android"
    const val HELPER_IDENTITY = "bosun-voice"

    const val TRACK_MIC = "mic"
    const val TRACK_VOICE = "voice"
    const val ATTR_ACTIVE = "bosun.active"
    const val ATTR_EPOCH = "bosun.epoch"
    const val ATTR_CALL = "bosun.call"
    const val RPC_CLAIM = "claim"
    const val RPC_WAKE = "wake"
    const val REASON_JOIN = "join"
    const val REASON_TAP = "tap"
    const val CALL_ASLEEP = "asleep"

    val OUTER_RETRY_MS = longArrayOf(250, 500, 1_000, 2_000, 4_000)
    const val OUTER_MAX_RETRY_MS = 5_000L
    const val RECONNECT_WINDOW_MS = 60_000L
    const val START_CLAIM_WINDOW_MS = 60_000L
    const val REJOIN_CLAIM_DELAY_MS = 500L
    const val RPC_TIMEOUT_MS = 5_000L
    const val REPUBLISH_SETTLE_MS = 350L
    const val HEALTHY_AFTER_MS = 10_000L
    val CLAIM_RETRY_MS = longArrayOf(500, 1_000, 2_000)

    // Media stall watchdog constants (8 s initial / 3 s steady / 2 s post-handover).
    const val FIRST_MEDIA_MS = 8_000L
    const val STALL_MS = 3_000L
    const val STALL_AFTER_CHANGE_MS = 2_000L
    private val STALL_BACKOFF_MS = longArrayOf(0, 3_000, 8_000)

    data class HelperJoinClaim(val reason: String, val delayMs: Long)

    /**
     * `bosun.active` owned by `bosun-voice` decides who talks. User mute and released PTT can only
     * silence capture further without changing arbitration or playback volume.
     */
    fun micLive(
        selfIdentity: String,
        active: String,
        userMuted: Boolean,
        pushToTalk: Boolean,
        pttHeld: Boolean,
    ): Boolean = active == selfIdentity && !userMuted && (!pushToTalk || pttHeld)

    /** Voice plays only while `bosun-voice` names us and speaker barge-in is not silencing it. */
    fun volumeFor(
        selfIdentity: String,
        active: String,
        speakerSilenced: Boolean,
        inPhoneCall: Boolean,
    ): Double = if (active == selfIdentity && !speakerSilenced && !inPhoneCall) 1.0 else 0.0

    fun claimPayload(reason: String): String = """{"reason":"$reason"}"""

    fun outerRetryDelayMs(attempt: Int): Long {
        if (attempt >= OUTER_RETRY_MS.size) {
            return OUTER_MAX_RETRY_MS
        }
        return OUTER_RETRY_MS[max(attempt, 0)]
    }

    /**
     * Fast inner LiveKit reconnect: 0 ms first, then 250 ms online / 1,000 ms offline up to 60 s.
     */
    fun reconnectDelayMs(retry: Int, elapsedMs: Long, networkUp: Boolean): Long? {
        if (elapsedMs > RECONNECT_WINDOW_MS) {
            return null
        }
        if (retry == 0) {
            return 0L
        }
        return if (networkUp) 250L else 1_000L
    }

    fun helperJoinClaim(
        selfIdentity: String,
        activeBefore: String,
        startedHereAgoMs: Long?,
    ): HelperJoinClaim {
        if (startedHereAgoMs != null && startedHereAgoMs < START_CLAIM_WINDOW_MS) {
            return HelperJoinClaim(REASON_TAP, 0L)
        }
        val firstInLine = activeBefore.isEmpty() || activeBefore == selfIdentity
        val delay = if (firstInLine) 0L else REJOIN_CLAIM_DELAY_MS
        return HelperJoinClaim(REASON_JOIN, delay)
    }

    /** True when LiveKit resume left a watched direction silent while reporting CONNECTED. */
    fun stalled(
        nowMs: Long,
        watchedSinceMs: Long,
        lastMediaMs: Long,
        netChangedAtMs: Long,
        networkUp: Boolean,
    ): Boolean {
        if (!networkUp || watchedSinceMs == 0L) {
            return false
        }
        if (lastMediaMs == 0L) {
            return nowMs - watchedSinceMs >= FIRST_MEDIA_MS
        }
        val silentSinceChange = netChangedAtMs > lastMediaMs
        if (silentSinceChange && nowMs - netChangedAtMs >= STALL_AFTER_CHANGE_MS) {
            return true
        }
        return nowMs - lastMediaMs >= STALL_MS
    }

    fun stallBackoffMs(streak: Int): Long {
        val index = min(max(streak, 0), STALL_BACKOFF_MS.size - 1)
        return STALL_BACKOFF_MS[index]
    }

    /** Extracts normalized peak level (0..1) from little-endian 16-bit PCM audio frames. */
    fun normalizedLevel16Bit(buffer: ByteBuffer, samples: Int): Float {
        if (samples <= 0) return 0f
        val dup = buffer.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        val count = min(samples, dup.remaining() / 2)
        if (count <= 0) return 0f
        var peak = 0
        for (i in 0 until count) {
            val s = abs(dup.short.toInt())
            if (s > peak) peak = s
        }
        return (peak / 24_000f).coerceIn(0f, 1f)
    }
}
