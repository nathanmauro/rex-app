package dev.nathan.rex.voice

import android.content.Context
import dev.nathan.rex.model.DEFAULT_BOSUN_KIND
import dev.nathan.rex.model.VoiceAttachRequest
import dev.nathan.rex.model.VoiceCaptionSegment
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.model.VoicePlaceState
import dev.nathan.rex.transport.RexTransport
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Live Bosun LiveKit v2 [VoiceEngine] driving [RexVoiceService] and `rex-bridge` voice proxy
 * endpoints (`/api/voice/...`). Never starts audio or claims `bosun.active` until explicit tap!
 */
class BosunLiveKitEngine(
    private val context: Context,
    private val transportProvider: () -> RexTransport,
    private val deviceIdProvider: () -> String,
    initialPttDefault: Boolean,
    initialMode: VoiceMode,
) : VoiceEngine {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _state =
        MutableStateFlow(
            VoiceUiState(
                engineLabel = "Bosun LiveKit v2",
                isDemo = false,
                visualState = VoiceVisualState.OFF,
                selfIdentity = deviceIdProvider(),
                mode = initialMode,
                pushToTalk = initialPttDefault,
            ),
        )
    override val state: StateFlow<VoiceUiState> = _state.asStateFlow()

    init {
        RexVoiceService.tokenProvider = { identity ->
            val resp = transportProvider().fetchVoiceToken(identity, DEFAULT_BOSUN_KIND).getOrNull()
            if (resp != null && resp.url.isNotBlank() && resp.token.isNotBlank()) {
                resp.url to resp.token
            } else {
                null
            }
        }

        scope.launch {
            RexVoiceService.snapshot.collect { live ->
                _state.update { cur ->
                    val nextVisual =
                        when {
                            live.error != null && !live.connected && !live.reconnecting ->
                                VoiceVisualState.ERROR
                            live.reconnecting -> VoiceVisualState.RECONNECTING
                            live.connecting -> VoiceVisualState.STARTING
                            !live.connected -> VoiceVisualState.OFF
                            live.pushToTalk && live.pttHeld -> VoiceVisualState.PTT
                            live.speakingRemote -> VoiceVisualState.SPEAKING
                            live.activeIdentity == live.selfIdentity && !live.userMuted ->
                                VoiceVisualState.LISTENING
                            else -> VoiceVisualState.OFF
                        }
                    val nextPlace =
                        when {
                            live.connected && live.helperPresent -> VoicePlace.ROOM
                            live.connecting -> VoicePlace.STARTING
                            else -> cur.place
                        }
                    cur.copy(
                        visualState = nextVisual,
                        connected = live.connected,
                        connecting = live.connecting,
                        reconnecting = live.reconnecting,
                        helperPresent = live.helperPresent,
                        selfIdentity = live.selfIdentity,
                        activeIdentity = live.activeIdentity,
                        callState = live.callState,
                        place = nextPlace,
                        userMuted = live.userMuted,
                        pushToTalk = live.pushToTalk,
                        pttHeld = live.pttHeld,
                        speakerSilenced = live.speakerSilenced,
                        audioRoute = live.audioRoute,
                        availableRoutes = live.availableRoutes,
                        amplitude = live.amplitude,
                        networkPath = live.networkPath,
                        reconnectCount = live.reconnectCount,
                        error = live.error,
                    )
                }
            }
        }
    }

    override fun connect() {
        val device = deviceIdProvider()
        val ptt = _state.value.pushToTalk
        _state.update {
            it.copy(
                selfIdentity = device,
                connecting = true,
                visualState = VoiceVisualState.STARTING,
                error = null,
            )
        }
        transportProvider().subscribeVoice()
        RexVoiceService.dispatch(context, RexVoiceService.ACTION_JOIN) {
            putExtra(RexVoiceService.EXTRA_IDENTITY, device)
            putExtra(RexVoiceService.EXTRA_PTT, ptt)
        }
        scope.launch {
            transportProvider().fetchVoicePlace().onSuccess(::onExternalVoicePlace)
        }
    }

    override fun disconnect() {
        transportProvider().unsubscribeVoice()
        RexVoiceService.dispatch(context, RexVoiceService.ACTION_STOP)
        _state.update {
            it.copy(
                visualState = VoiceVisualState.OFF,
                connected = false,
                connecting = false,
                reconnecting = false,
                pttHeld = false,
                speakerSilenced = false,
                amplitude = 0f,
                error = null,
            )
        }
    }

    override fun talkHere() {
        val cur = _state.value
        if (!cur.connected && !cur.connecting) {
            connect()
        }
        if (cur.helperPresent && cur.connected) {
            RexVoiceService.dispatch(context, RexVoiceService.ACTION_TALK_HERE)
        } else {
            scope.launch {
                val res = transportProvider().claimVoice()
                res.onSuccess { claim ->
                        _state.update {
                            it.copy(
                                place = claim.place,
                                error = if (!claim.ok) claim.reason else null,
                            )
                        }
                        RexVoiceService.dispatch(context, RexVoiceService.ACTION_TALK_HERE)
                    }
                    .onFailure { err ->
                        _state.update { it.copy(error = err.message ?: "Voice claim failed.") }
                    }
            }
        }
    }

    override fun toggleMute() {
        RexVoiceService.dispatch(context, RexVoiceService.ACTION_TOGGLE_MUTE)
    }

    override fun setPushToTalk(enabled: Boolean) {
        _state.update { it.copy(pushToTalk = enabled, pttHeld = false) }
        if (_state.value.connected || _state.value.connecting) {
            RexVoiceService.dispatch(context, RexVoiceService.ACTION_SET_PTT) {
                putExtra(RexVoiceService.EXTRA_PTT, enabled)
            }
        }
    }

    override fun setPttHeld(held: Boolean) {
        if (held && !_state.value.connected && !_state.value.connecting) {
            _state.update { it.copy(pushToTalk = true, pttHeld = true) }
            connect()
            return
        }
        _state.update { it.copy(pttHeld = held) }
        RexVoiceService.dispatch(context, RexVoiceService.ACTION_SET_PTT_HELD) {
            putExtra(RexVoiceService.EXTRA_PTT_HELD, held)
        }
    }

    override fun bargeIn() {
        RexVoiceService.dispatch(context, RexVoiceService.ACTION_BARGE_IN)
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
                attachMessage = null,
            )
        }
        scope.launch {
            val req =
                VoiceAttachRequest(
                    mode = mode,
                    sessionId = if (mode == VoiceMode.SESSION) sessionId else null,
                    blockId = if (mode == VoiceMode.SESSION) blockId else null,
                )
            transportProvider()
                .attachVoice(req)
                .onSuccess { resp ->
                    _state.update {
                        it.copy(
                            attachStatus = resp.status,
                            attachCurrentOwner = resp.current,
                            attachMessage = resp.message,
                            mode = resp.mode,
                            attachedBlockId = resp.blockId ?: it.attachedBlockId,
                            attachedSessionId = resp.sessionId ?: it.attachedSessionId,
                        )
                    }
                }
                .onFailure { err ->
                    _state.update { it.copy(attachMessage = err.message) }
                }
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
            )
        }
        scope.launch {
            val req =
                VoiceAttachRequest(
                    mode = VoiceMode.SESSION,
                    sessionId = sessionId,
                    blockId = blockId,
                    take = if (take) true else null,
                    expect = expect,
                )
            transportProvider()
                .attachVoice(req)
                .onSuccess { resp ->
                    _state.update {
                        it.copy(
                            attachStatus = resp.status,
                            attachCurrentOwner = resp.current,
                            attachMessage = resp.message,
                        )
                    }
                }
                .onFailure { err ->
                    _state.update { it.copy(attachMessage = err.message) }
                }
        }
    }

    override fun stopAgentEsc(blockId: String?) {
        val target = blockId ?: _state.value.attachedBlockId
        scope.launch {
            transportProvider()
                .stopAgentVoice(blockId = target, confirmed = true)
                .onSuccess { resp ->
                    onExternalCaption(
                        VoiceCaptionSegment(
                            id = "sys-esc-${System.currentTimeMillis()}",
                            role = "system",
                            text = resp.message ?: "Sent guarded Esc to agent.",
                            closed = true,
                            at = Instant.now().toString(),
                            blockId = target,
                        ),
                    )
                }
                .onFailure { err ->
                    _state.update { it.copy(error = err.message ?: "Failed to stop agent.") }
                }
        }
    }

    override fun onExternalVoicePlace(place: VoicePlaceState) {
        _state.update { cur ->
            cur.copy(
                place = place.place,
                otherAudio = place.other,
                callState = place.call,
                activeIdentity = if (cur.connected) cur.activeIdentity else place.active,
                mode = place.mode,
                attachedBlockId = place.attachedBlockId ?: cur.attachedBlockId,
                attachedSessionId = place.attachedSessionId ?: cur.attachedSessionId,
                error = place.error ?: cur.error,
            )
        }
    }

    override fun onExternalCaption(segment: VoiceCaptionSegment) {
        _state.update { cur ->
            val list = cur.captions.toMutableList()
            val idx = list.indexOfFirst { it.id == segment.id }
            if (idx >= 0) {
                list[idx] = segment
            } else {
                list.add(segment)
                if (list.size > MAX_CAPTIONS) list.removeAt(0)
            }
            cur.copy(captions = list)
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
        scope.cancel()
    }

    private companion object {
        const val MAX_CAPTIONS = 40
    }
}
