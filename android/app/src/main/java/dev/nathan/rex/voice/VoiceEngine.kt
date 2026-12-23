package dev.nathan.rex.voice

import androidx.compose.runtime.Immutable
import dev.nathan.rex.model.BosunAttachStatus
import dev.nathan.rex.model.DEFAULT_BOSUN_DEVICE
import dev.nathan.rex.model.VoiceCaptionSegment
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.model.VoicePlaceState
import kotlinx.coroutines.flow.StateFlow

enum class VoiceVisualState(val label: String) {
    OFF("Off"),
    STARTING("Starting…"),
    RECONNECTING("Reconnecting…"),
    LISTENING("Listening"),
    SPEAKING("Speaking"),
    PTT("Push to talk"),
    ERROR("Voice error"),
}

enum class AudioRouteKind(val label: String) {
    BLUETOOTH("Bluetooth"),
    WIRED("Wired"),
    SPEAKER("Speaker"),
    EARPIECE("Earpiece"),
    NONE("Audio off"),
}

@Immutable
data class VoiceWarningItem(
    val code: String,
    val message: String,
    val blockId: String? = null,
    val at: String = "",
)

/**
 * Immutable UI state for Floating Voice Capsule and Voice Sheet.
 *
 * CRITICAL (Invariant 10): Always initializes to [VoiceVisualState.OFF] / [connected] = false.
 * Nothing starts on app launch, resume, or deep-link open.
 */
@Immutable
data class VoiceUiState(
    val engineLabel: String = "Bosun LiveKit",
    val isDemo: Boolean = false,
    val visualState: VoiceVisualState = VoiceVisualState.OFF,
    val connected: Boolean = false,
    val connecting: Boolean = false,
    val reconnecting: Boolean = false,
    val helperPresent: Boolean = false,
    val selfIdentity: String = DEFAULT_BOSUN_DEVICE,
    val activeIdentity: String = "",
    val callState: String = "closed",
    val place: VoicePlace = VoicePlace.OFF,
    val otherAudio: String? = null,
    val mode: VoiceMode = VoiceMode.OPERATOR,
    val attachedBlockId: String? = null,
    val attachedSessionId: String? = null,
    val attachedBlockTitle: String? = null,
    val attachStatus: BosunAttachStatus? = null,
    val attachCurrentOwner: String? = null,
    val attachMessage: String? = null,
    val userMuted: Boolean = false,
    val pushToTalk: Boolean = false,
    val pttHeld: Boolean = false,
    val speakerSilenced: Boolean = false,
    val audioRoute: AudioRouteKind = AudioRouteKind.NONE,
    val availableRoutes: List<AudioRouteKind> = emptyList(),
    val amplitude: Float = 0f,
    val networkPath: String = "",
    val reconnectCount: Int = 0,
    val error: String? = null,
    val captions: List<VoiceCaptionSegment> = emptyList(),
    val warnings: List<VoiceWarningItem> = emptyList(),
) {
    val activeHere: Boolean
        get() = connected && activeIdentity == selfIdentity

    val micLive: Boolean
        get() =
            connected &&
                BosunVoiceRules.micLive(
                    selfIdentity = selfIdentity,
                    active = activeIdentity,
                    userMuted = userMuted,
                    pushToTalk = pushToTalk,
                    pttHeld = pttHeld,
                )
}

interface VoiceEngine {
    val state: StateFlow<VoiceUiState>

    /** Explicit user-initiated connect only. NEVER called on app launch or resume. */
    fun connect()

    /** Fully tears down Room, ForegroundService, WakeLock, and AudioSwitch. */
    fun disconnect()

    /** Explicit user "Talk here" tap: sends RPC claim `{reason:"tap"}` or `/api/voice/claim`. */
    fun talkHere()

    fun toggleMute()

    fun setPushToTalk(enabled: Boolean)

    fun setPttHeld(held: Boolean)

    /** Speaker-only silence (barge-in). NEVER stops or interrupts the running agent! */
    fun bargeIn()

    fun setMode(mode: VoiceMode, blockId: String?, sessionId: String?, blockTitle: String?)

    fun attachToBlock(
        blockId: String,
        sessionId: String,
        blockTitle: String,
        take: Boolean = false,
        expect: String? = null,
    )

    /** Separate guarded Esc action (`POST /api/voice/stop-agent`). Always requires user confirm. */
    fun stopAgentEsc(blockId: String?)

    fun onExternalVoicePlace(place: VoicePlaceState)

    fun onExternalCaption(segment: VoiceCaptionSegment)

    fun onExternalWarning(warning: VoiceWarningItem)

    fun dismissWarning(code: String)

    fun release()
}
