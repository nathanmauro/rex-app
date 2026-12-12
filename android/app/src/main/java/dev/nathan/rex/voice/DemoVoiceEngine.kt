package dev.nathan.rex.voice

import dev.nathan.rex.model.BosunAttachStatus
import dev.nathan.rex.model.DEFAULT_BOSUN_DEVICE
import dev.nathan.rex.model.VoiceCaptionSegment
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.model.VoicePlaceState
import java.time.Instant
import kotlin.math.abs
import kotlin.math.sin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Deterministic simulated [VoiceEngine] for offline Demo mode and emulator QA. Touches ZERO
 * hardware microphone and ZERO live Mac audio!
 */
class DemoVoiceEngine(
    initialCaptions: List<VoiceCaptionSegment> = emptyList(),
    initialDeviceId: String = DEFAULT_BOSUN_DEVICE,
    initialPttDefault: Boolean = false,
) : VoiceEngine {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var simJob: Job? = null
    private var captionSeq = 10

    private val _state =
        MutableStateFlow(
            VoiceUiState(
                engineLabel = "Demo Simulator",
                isDemo = true,
                visualState = VoiceVisualState.OFF,
                selfIdentity = initialDeviceId,
                place = VoicePlace.OFF,
                mode = VoiceMode.OPERATOR,
                pushToTalk = initialPttDefault,
                audioRoute = AudioRouteKind.SPEAKER,
                availableRoutes = listOf(AudioRouteKind.SPEAKER, AudioRouteKind.BLUETOOTH),
                captions = initialCaptions,
            ),
        )
    override val state: StateFlow<VoiceUiState> = _state.asStateFlow()

    override fun connect() {
        if (_state.value.connected || _state.value.connecting) return
        simJob?.cancel()
        _state.update {
            it.copy(
                connecting = true,
                visualState = VoiceVisualState.STARTING,
                place = VoicePlace.STARTING,
                error = null,
            )
        }
        simJob = scope.launch {
            delay(280L)
            _state.update {
                it.copy(
                    connecting = false,
                    connected = true,
                    helperPresent = true,
                    activeIdentity = it.selfIdentity,
                    callState = "live",
                    place = VoicePlace.ROOM,
                    visualState =
                        if (it.pushToTalk && it.pttHeld) {
                            VoiceVisualState.PTT
                        } else {
                            VoiceVisualState.LISTENING
                        },
                    audioRoute = AudioRouteKind.SPEAKER,
                    networkPath = "Demo (offline)",
                )
            }
            var phase = 0.0
            while (isActive && _state.value.connected) {
                delay(80L)
                phase += 0.35
                _state.update { cur ->
                    val active =
                        when (cur.visualState) {
                            VoiceVisualState.PTT -> 0.55f + 0.35f * abs(sin(phase * 1.6)).toFloat()
                            VoiceVisualState.SPEAKING ->
                                if (cur.speakerSilenced) {
                                    0f
                                } else {
                                    0.35f + 0.5f * abs(sin(phase * 1.2)).toFloat()
                                }
                            VoiceVisualState.LISTENING ->
                                if (cur.userMuted || cur.pushToTalk) {
                                    0f
                                } else {
                                    0.16f + 0.22f * abs(sin(phase * 0.8)).toFloat()
                                }
                            else -> 0f
                        }
                    cur.copy(amplitude = active)
                }
            }
        }
    }

    override fun disconnect() {
        simJob?.cancel()
        simJob = null
        _state.update {
            it.copy(
                visualState = VoiceVisualState.OFF,
                connected = false,
                connecting = false,
                reconnecting = false,
                helperPresent = false,
                activeIdentity = "",
                callState = "closed",
                place = VoicePlace.OFF,
                pttHeld = false,
                speakerSilenced = false,
                amplitude = 0f,
                error = null,
            )
        }
    }

    override fun talkHere() {
        if (!_state.value.connected) {
            connect()
        } else {
            _state.update {
                it.copy(
                    activeIdentity = it.selfIdentity,
                    userMuted = false,
                    speakerSilenced = false,
                    place = VoicePlace.ROOM,
                    visualState = VoiceVisualState.LISTENING,
                )
            }
        }
    }

    override fun toggleMute() {
        _state.update {
            val muted = !it.userMuted
            it.copy(
                userMuted = muted,
                amplitude = if (muted) 0f else it.amplitude,
            )
        }
    }

    override fun setPushToTalk(enabled: Boolean) {
        _state.update {
            it.copy(
                pushToTalk = enabled,
                pttHeld = false,
                visualState =
                    if (it.connected) VoiceVisualState.LISTENING else VoiceVisualState.OFF,
            )
        }
    }

    override fun setPttHeld(held: Boolean) {
        if (held && !_state.value.connected) {
            _state.update { it.copy(pushToTalk = true, pttHeld = true) }
            connect()
            return
        }
        val wasHeld = _state.value.pttHeld
        _state.update {
            it.copy(
                pttHeld = held,
                speakerSilenced = if (held) false else it.speakerSilenced,
                visualState =
                    when {
                        !it.connected -> VoiceVisualState.OFF
                        held -> VoiceVisualState.PTT
                        else -> VoiceVisualState.LISTENING
                    },
            )
        }
        if (wasHeld && !held && _state.value.connected) {
            emitSimulatedReply()
        }
    }

    private fun emitSimulatedReply() {
        scope.launch {
            val targetTitle = _state.value.attachedBlockTitle
            val userSeg =
                VoiceCaptionSegment(
                    id = "seg:demo-${++captionSeq}",
                    role = "user",
                    text =
                        if (_state.value.mode == VoiceMode.SESSION && targetTitle != null) {
                            "Give me a quick status on $targetTitle."
                        } else {
                            "Summarize what's waiting for me."
                        },
                    closed = true,
                    at = Instant.now().toString(),
                    blockId = _state.value.attachedBlockId,
                )
            onExternalCaption(userSeg)
            _state.update {
                if (it.connected) it.copy(visualState = VoiceVisualState.SPEAKING) else it
            }
            delay(650L)
            val replySeg =
                VoiceCaptionSegment(
                    id = "seg:demo-${++captionSeq}",
                    role = "assistant",
                    text =
                        if (_state.value.mode == VoiceMode.SESSION && targetTitle != null) {
                            "$targetTitle is paused in offline demo mode — ready whenever you confirm the docked option."
                        } else {
                            "Two Claude panes need approval and Gradle build hit one Kotlin reference error in VtGrid."
                        },
                    closed = true,
                    at = Instant.now().toString(),
                    blockId = _state.value.attachedBlockId,
                )
            onExternalCaption(replySeg)
            delay(1_200L)
            _state.update {
                if (it.connected && !it.pttHeld) {
                    it.copy(visualState = VoiceVisualState.LISTENING)
                } else {
                    it
                }
            }
        }
    }

    override fun bargeIn() {
        // Speaker mute only; never stops agent.
        _state.update {
            val next = !it.speakerSilenced
            it.copy(
                speakerSilenced = next,
                amplitude = if (next) 0f else it.amplitude,
                visualState =
                    if (next && it.visualState == VoiceVisualState.SPEAKING) {
                        VoiceVisualState.LISTENING
                    } else {
                        it.visualState
                    },
            )
        }
    }

    override fun setMode(
        mode: VoiceMode,
        blockId: String?,
        sessionId: String?,
        blockTitle: String?,
    ) {
        _state.update {
            it.copy(
                mode = mode,
                attachedBlockId = if (mode == VoiceMode.SESSION) blockId else null,
                attachedSessionId = if (mode == VoiceMode.SESSION) sessionId else null,
                attachedBlockTitle = if (mode == VoiceMode.SESSION) blockTitle else null,
                attachStatus =
                    if (mode == VoiceMode.SESSION && blockId != null) {
                        BosunAttachStatus.STARTED
                    } else {
                        null
                    },
                attachMessage =
                    if (mode == VoiceMode.SESSION && blockTitle != null) {
                        "Bound to $blockTitle (demo simulator)"
                    } else {
                        "Operator mode active across all Rex sessions (demo)"
                    },
            )
        }
    }

    override fun attachToBlock(
        blockId: String,
        sessionId: String,
        blockTitle: String,
        take: Boolean,
        expect: String?,
    ) {
        _state.update {
            it.copy(
                mode = VoiceMode.SESSION,
                attachedBlockId = blockId,
                attachedSessionId = sessionId,
                attachedBlockTitle = blockTitle,
                attachStatus = if (take) BosunAttachStatus.MOVED else BosunAttachStatus.STARTED,
                attachMessage = "Attached to $blockTitle (demo simulator)",
            )
        }
    }

    override fun stopAgentEsc(blockId: String?) {
        onExternalCaption(
            VoiceCaptionSegment(
                id = "seg:demo-${++captionSeq}",
                role = "system",
                text = "Sent guarded Esc to agent (separate from speaker barge-in).",
                closed = true,
                at = Instant.now().toString(),
                blockId = blockId ?: _state.value.attachedBlockId,
            ),
        )
    }

    override fun onExternalVoicePlace(place: VoicePlaceState) {
        _state.update { cur ->
            if (cur.connected) cur else cur.copy(place = place.place, mode = place.mode)
        }
    }

    override fun onExternalCaption(segment: VoiceCaptionSegment) {
        _state.update { cur ->
            val next = (cur.captions.filterNot { it.id == segment.id } + segment).takeLast(40)
            cur.copy(captions = next)
        }
    }

    override fun onExternalWarning(warning: VoiceWarningItem) {
        _state.update { cur ->
            cur.copy(
                warnings =
                    (cur.warnings.filterNot { it.code == warning.code } + warning).takeLast(4),
            )
        }
    }

    override fun dismissWarning(code: String) {
        _state.update { cur -> cur.copy(warnings = cur.warnings.filterNot { it.code == code }) }
    }

    override fun release() {
        simJob?.cancel()
        scope.cancel()
    }
}
