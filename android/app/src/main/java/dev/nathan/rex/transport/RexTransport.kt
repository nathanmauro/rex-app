package dev.nathan.rex.transport

import androidx.compose.runtime.Immutable
import dev.nathan.rex.model.ActionPerformResponse
import dev.nathan.rex.model.ActionsResponse
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockDetailResponse
import dev.nathan.rex.model.BlockFileUploadResponse
import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.ClosePaneResponse
import dev.nathan.rex.model.CreateBlockResponse
import dev.nathan.rex.model.DiffResponse
import dev.nathan.rex.model.FocusMacResponse
import dev.nathan.rex.model.HealthResponse
import dev.nathan.rex.model.KeyResponse
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.MetaPatchResponse
import dev.nathan.rex.model.OwnResponse
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptAnswerResponse
import dev.nathan.rex.model.ResizeResponse
import dev.nathan.rex.model.RosterSearchHit
import dev.nathan.rex.model.ScreenResponse
import dev.nathan.rex.model.SearchResponse
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SendRequest
import dev.nathan.rex.model.SendResponse
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateCounts
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.model.TranscriptResponse
import dev.nathan.rex.model.TranscriptSearchHit
import dev.nathan.rex.model.TranscriptTurn
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.model.VoiceAttachRequest
import dev.nathan.rex.model.VoiceAttachResponse
import dev.nathan.rex.model.VoiceCaptionSegment
import dev.nathan.rex.model.VoiceClaimResponse
import dev.nathan.rex.model.VoicePlaceState
import dev.nathan.rex.model.VoiceStopAgentResponse
import dev.nathan.rex.model.VoiceTokenResponse
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.min
import kotlin.math.roundToLong
import kotlin.random.Random
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow

enum class ConnectionPhase {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    RECONNECTING,
    AUTH_ERROR,
    UNREACHABLE,
}

enum class ConnectionBanner {
    NONE,
    RECONNECTING,
    AUTH_DENIED,
    UNREACHABLE,
}

@Immutable
data class ConnectionStatus(
    val phase: ConnectionPhase = ConnectionPhase.DISCONNECTED,
    val mode: TransportMode = TransportMode.BRIDGE,
    val hostName: String = "Mac",
    val serverMode: String = "live",
    val rttMs: Long? = null,
    val consecutiveFailures: Int = 0,
    val banner: ConnectionBanner = ConnectionBanner.NONE,
    val detail: String? = null,
    val rexConnected: Boolean = false,
    val rexApiRevision: Int = 37,
    val rexServerVersion: String = "",
    val bosunAvailable: Boolean = false,
    val sttAvailable: Boolean = false,
    // Unified Herdr backend (WS welcome / health); null on bridges that predate it.
    val herdrConnected: Boolean? = null,
    val herdrVersion: String? = null,
    /** Bridge advertises `history-tiers`: seed 200 lines, then 800, then 2000 on demand. */
    val historyTiers: Boolean = false,
    /** Bridge advertises `block-files`: `POST /api/blocks/{id}/files` accepts uploads. */
    val blockFiles: Boolean = false,
    /** No host URL is configured, so the transport stays idle until one is saved in Settings. */
    val urlMissing: Boolean = false,
) {
    val isDemo: Boolean
        get() = mode == TransportMode.DEMO || serverMode == "demo"
}

/** Narrow allowlist of named terminal keys matching docs/protocol.md. */
enum class NamedKey(val wire: String, val vtSequence: String) {
    ENTER("enter", "\r"),
    ESCAPE("escape", "\u001B"),
    TAB("tab", "\t"),
    SHIFT_TAB("shift+tab", "\u001B[Z"),
    BACKSPACE("backspace", "\u007F"),
    UP("up", "\u001B[A"),
    DOWN("down", "\u001B[B"),
    LEFT("left", "\u001B[D"),
    RIGHT("right", "\u001B[C"),
    HOME("home", "\u001B[H"),
    END("end", "\u001B[F"),
    PAGEUP("pageup", "\u001B[5~"),
    PAGEDOWN("pagedown", "\u001B[6~"),
    CTRL_C("ctrl+c", "\u0003"),
    CTRL_D("ctrl+d", "\u0004"),
    CTRL_Z("ctrl+z", "\u001A"),
    CTRL_L("ctrl+l", "\u000C"),
    CTRL_A("ctrl+a", "\u0001"),
    CTRL_E("ctrl+e", "\u0005"),
    CTRL_U("ctrl+u", "\u0015"),
    CTRL_W("ctrl+w", "\u0017"),
    CTRL_R("ctrl+r", "\u0012"),
    SPACE("space", " "),
    Y("y", "y"),
    N("n", "n");

    companion object {
        fun ctrlForChar(ch: Char): NamedKey? =
            when (ch.lowercaseChar()) {
                'c' -> CTRL_C
                'd' -> CTRL_D
                'z' -> CTRL_Z
                'l' -> CTRL_L
                'a' -> CTRL_A
                'e' -> CTRL_E
                'u' -> CTRL_U
                'w' -> CTRL_W
                'r' -> CTRL_R
                else -> null
            }
    }
}

sealed interface TransportEvent {
    data class Snapshot(val state: StateSnapshot) : TransportEvent

    data class BlockUpsert(
        val revision: Long,
        val block: BlockSummary,
        val attentionCount: Int,
        val counts: StateCounts,
    ) : TransportEvent

    data class BlockRemoved(
        val revision: Long,
        val blockId: String,
        val sessionId: String,
        val windowId: String,
        val attentionCount: Int,
        val counts: StateCounts,
    ) : TransportEvent

    data class SessionsChanged(
        val revision: Long,
        val sessions: List<SessionGroup>,
    ) : TransportEvent

    data class MetaUpdated(
        val revision: Long,
        val blockId: String,
        val meta: BlockMeta,
    ) : TransportEvent

    data class TranscriptAppend(
        val blockId: String,
        val turns: List<TranscriptTurn>,
    ) : TransportEvent

    data class TranscriptUpdate(
        val blockId: String,
        val turn: TranscriptTurn,
    ) : TransportEvent

    data class VoicePlaceUpdated(val voice: VoicePlaceState) : TransportEvent

    data class VoiceCaptionReceived(val segment: VoiceCaptionSegment) : TransportEvent

    data class VoiceWarning(
        val code: String,
        val blockId: String?,
        val message: String,
        val at: String,
    ) : TransportEvent

    data class SearchRosterHit(val searchId: String, val hit: RosterSearchHit) : TransportEvent

    data class SearchTranscriptHit(
        val searchId: String,
        val hit: TranscriptSearchHit,
    ) : TransportEvent

    data class SearchDone(
        val searchId: String,
        val capped: Boolean,
        val elapsedMs: Long,
        val totalHits: Int,
    ) : TransportEvent

    data class ProtocolError(
        val code: String,
        val message: String,
        val refType: String?,
    ) : TransportEvent
}

sealed interface TerminalStreamEvent {
    val blockId: String
    val streamId: Int

    data class Ready(
        override val blockId: String,
        override val streamId: Int,
        val cols: Int,
        val rows: Int,
        val mode2004: Boolean,
        val altScreen: Boolean,
        val ownerClientId: String?,
        val snapshotSeq: Long,
        val reset: Boolean = true,
        val historyLines: Int? = null,
        val hasMoreHistory: Boolean? = null,
    ) : TerminalStreamEvent

    data class Data(
        override val blockId: String,
        override val streamId: Int,
        val bytes: ByteArray,
    ) : TerminalStreamEvent

    data class Meta(
        override val blockId: String,
        override val streamId: Int,
        val cols: Int? = null,
        val rows: Int? = null,
        val mode2004: Boolean? = null,
        val altScreen: Boolean? = null,
        val ownerClientId: String? = null,
        val exitCode: Int? = null,
    ) : TerminalStreamEvent

    data class Error(
        override val blockId: String,
        override val streamId: Int,
        val message: String,
    ) : TerminalStreamEvent
}

/**
 * Lossless per-stream receiver for terminal output. Transports call it directly from their reader
 * thread, in wire order, instead of fanning VT bytes through a bounded `SharedFlow` that drops
 * frames under bursts (which silently corrupts screen state).
 */
interface TerminalSink {
    /** Raw VT bytes in a frame the caller allocated for this call; the sink may retain it. */
    fun onTerminalBytes(bytes: ByteArray, offset: Int, length: Int)

    /** `Ready`, `Meta` and `Error` for this stream, ordered with the bytes. */
    fun onTerminalControl(event: TerminalStreamEvent)
}

/** `streamId -> TerminalSink` map shared by the transports; frames for unmapped ids drop. */
class TerminalSinkRegistry {
    private val sinks = ConcurrentHashMap<Int, TerminalSink>()

    fun register(streamId: Int, sink: TerminalSink) {
        sinks[streamId] = sink
    }

    fun unregister(streamId: Int) {
        sinks.remove(streamId)
    }

    fun clear() {
        sinks.clear()
    }

    fun isRegistered(streamId: Int): Boolean = sinks.containsKey(streamId)

    fun dispatchBytes(streamId: Int, bytes: ByteArray, offset: Int, length: Int): Boolean {
        val sink = sinks[streamId] ?: return false
        if (length > 0) {
            sink.onTerminalBytes(bytes, offset, length)
        }
        return true
    }

    /** Routes [event] to its stream's sink; returns false when no sink is registered. */
    fun dispatch(event: TerminalStreamEvent): Boolean {
        val sink = sinks[event.streamId] ?: return false
        if (event is TerminalStreamEvent.Data) {
            sink.onTerminalBytes(event.bytes, 0, event.bytes.size)
        } else {
            sink.onTerminalControl(event)
        }
        return true
    }
}

/** Shared WS keepalive & backoff constants per docs/protocol.md. */
object KeepalivePolicy {
    const val SILENCE_PING_MS = 10_000L
    const val PONG_TIMEOUT_MS = 5_000L
    const val PONG_TIMEOUT_WAKE_MS = 2_500L
    const val FROZEN_TIMER_GUARD_MS = 2_000L
    const val BACKOFF_MIN_MS = 500L
    const val BACKOFF_MAX_MS = 10_000L
    const val HEALTH_PROBE_AFTER_FAILS = 4
    const val BINARY_KIND_TERMINAL: Byte = 0x01

    /** Exponential backoff 500 ms -> 10,000 ms with +/- 20% jitter. */
    fun nextBackoffMs(attempt: Int, random: Random = Random.Default): Long {
        val shift = attempt.coerceIn(0, 10)
        val raw = min(BACKOFF_MAX_MS, BACKOFF_MIN_MS shl shift)
        val jitterFactor = 0.8 + random.nextDouble() * 0.4
        return (raw * jitterFactor).roundToLong().coerceIn(BACKOFF_MIN_MS, BACKOFF_MAX_MS)
    }

    /** True when the OS froze or delayed a scheduled timer past the +2 s guard. */
    fun isTimerFrozen(expectedAtMs: Long, actualAtMs: Long): Boolean =
        actualAtMs - expectedAtMs > FROZEN_TIMER_GUARD_MS
}

/** Unified dual-transport contract implemented by Bridge, Direct Rex, and Offline Demo engines. */
interface RexTransport {
    val mode: TransportMode
    val connectionStatus: StateFlow<ConnectionStatus>
    val events: SharedFlow<TransportEvent>
    val terminalEvents: SharedFlow<TerminalStreamEvent>

    val supportsTranscripts: Boolean
    val supportsGitDiff: Boolean
    val supportsTranscriptSearch: Boolean
    val supportsServerPrompts: Boolean
    val supportsVoiceProxy: Boolean

    fun start()

    fun stop()

    /** Signals app foreground resume to arm the 2.5 s wake pong check without mutating state. */
    fun onAppForeground()

    suspend fun checkHealth(): Result<HealthResponse>

    suspend fun fetchState(): Result<StateSnapshot>

    suspend fun fetchBlockDetail(blockId: String): Result<BlockDetailResponse>

    suspend fun patchMeta(blockId: String, patch: MetaPatchRequest): Result<MetaPatchResponse>

    suspend fun fetchTranscript(
        blockId: String,
        before: String? = null,
        limit: Int = 40,
    ): Result<TranscriptResponse>

    suspend fun fetchScreen(
        blockId: String,
        format: String = "vt",
        lines: Int = 2_000,
        unwrap: Boolean = true,
    ): Result<ScreenResponse>

    suspend fun sendMessage(blockId: String, request: SendRequest): Result<SendResponse>

    suspend fun sendKey(
        blockId: String,
        key: NamedKey,
        idempotencyKey: String? = null,
    ): Result<KeyResponse>

    suspend fun sendRawTerminalInput(blockId: String, data: String): Result<Unit>

    suspend fun answerPrompt(
        blockId: String,
        request: PromptAnswerRequest,
    ): Result<PromptAnswerResponse>

    suspend fun ownBlock(
        blockId: String,
        take: Boolean,
        cols: Int? = null,
        rows: Int? = null,
    ): Result<OwnResponse>

    suspend fun resizeBlock(blockId: String, cols: Int, rows: Int): Result<ResizeResponse>

    suspend fun fetchDiff(blockId: String): Result<DiffResponse>

    suspend fun focusMac(blockId: String): Result<FocusMacResponse>

    suspend fun fetchActions(query: String = ""): Result<ActionsResponse>

    suspend fun performAction(
        action: String,
        sessionId: String? = null,
        windowId: String? = null,
        blockId: String? = null,
        confirmed: Boolean = false,
    ): Result<ActionPerformResponse>

    suspend fun createSession(
        label: String? = null,
        cwd: String? = null,
        preset: AgentKind? = null,
        backend: String? = null,
    ): Result<CreateBlockResponse>

    suspend fun createWindow(
        sessionId: String,
        label: String? = null,
        cwd: String? = null,
        preset: AgentKind? = null,
    ): Result<CreateBlockResponse>

    suspend fun splitBlock(
        blockId: String,
        direction: String,
        cwd: String? = null,
        preset: AgentKind? = null,
    ): Result<CreateBlockResponse>

    suspend fun closeBlock(blockId: String, confirmed: Boolean = false): Result<ClosePaneResponse>

    suspend fun search(
        query: String,
        scope: SearchScope = SearchScope.ALL,
        limit: Int = 50,
    ): Result<SearchResponse>

    /**
     * Subscribes [streamId] to [blockId]. When [sink] is given it is registered BEFORE the
     * subscribe frame goes out, so the first seed bytes can never race past it. [history] is the
     * tiered seed depth (200, 800, 2000) for bridges advertising `history-tiers`; [reset] asks for
     * a fresh reseed of an existing stream (overflow recovery, history tier change).
     */
    fun subscribeTerminal(
        blockId: String,
        streamId: Int,
        fit: Boolean = false,
        cols: Int? = null,
        rows: Int? = null,
        replayLines: Int = 2_000,
        history: Int? = null,
        reset: Boolean = false,
        sink: TerminalSink? = null,
    )

    fun unsubscribeTerminal(blockId: String, streamId: Int)

    fun subscribeTranscript(blockId: String)

    fun unsubscribeTranscript(blockId: String)

    fun subscribeVoice()

    fun unsubscribeVoice()

    // Bosun LiveKit v2 proxy endpoints.
    suspend fun fetchVoicePlace(): Result<VoicePlaceState>

    suspend fun fetchVoiceToken(device: String, kind: String): Result<VoiceTokenResponse>

    suspend fun claimVoice(): Result<VoiceClaimResponse>

    suspend fun attachVoice(request: VoiceAttachRequest): Result<VoiceAttachResponse>

    suspend fun stopAgentVoice(
        blockId: String? = null,
        confirmed: Boolean = false,
    ): Result<VoiceStopAgentResponse>

    /**
     * Streams [source] to the terminal's machine next to [blockId]. [onProgress] gets the
     * cumulative bytes written, from the uploading thread. Only the bridge and demo implement it.
     */
    suspend fun uploadBlockFile(
        blockId: String,
        source: UploadSource,
        onProgress: (bytesSent: Long) -> Unit = {},
    ): Result<BlockFileUploadResponse> =
        Result.failure(UnsupportedOperationException("File upload needs the bridge."))
}
