package dev.nathan.rex.model

import androidx.compose.runtime.Immutable
import dev.nathan.rex.BuildConfig
import java.time.Instant
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject

/** Shared forward-compatible JSON codec for rex-bridge.v1 and Direct Rex payloads. */
val RexJson: Json = Json {
    ignoreUnknownKeys = true
    isLenient = true
    coerceInputValues = true
    encodeDefaults = true
}

@Serializable
enum class AgentKind(val wire: String, val displayName: String, val monogram: String) {
    @SerialName("claude") CLAUDE("claude", "Claude", "C"),
    @SerialName("codex") CODEX("codex", "Codex", "X"),
    @SerialName("agy") AGY("agy", "Agy", "A"),
    @SerialName("shell") SHELL("shell", "Shell", ">_");

    companion object {
        fun fromWire(value: String?): AgentKind? = entries.firstOrNull {
            it.wire.equals(value?.trim(), ignoreCase = true)
        }
    }
}

@Serializable
enum class BlockState(val wire: String, val urgency: Int, val label: String) {
    @SerialName("blocked") BLOCKED("blocked", 0, "Needs you"),
    @SerialName("error") ERROR("error", 1, "Error"),
    @SerialName("working") WORKING("working", 2, "Working"),
    @SerialName("done") DONE("done", 3, "Done"),
    @SerialName("idle") IDLE("idle", 4, "Idle");

    val isActiveForCloseGuard: Boolean
        get() = this == WORKING || this == BLOCKED

    val isNeedsYou: Boolean
        get() = this == BLOCKED || this == ERROR

    companion object {
        fun fromWire(value: String?): BlockState =
            entries.firstOrNull { it.wire.equals(value?.trim(), ignoreCase = true) } ?: IDLE
    }
}

@Serializable
enum class PromptKind(val wire: String, val label: String) {
    @SerialName("permission") PERMISSION("permission", "Permission"),
    @SerialName("question") QUESTION("question", "Question"),
    @SerialName("auth") AUTH("auth", "Auth");

    companion object {
        fun fromWire(value: String?): PromptKind? = entries.firstOrNull {
            it.wire.equals(value?.trim(), ignoreCase = true)
        }
    }
}

@Serializable
enum class PromptOptionStyle {
    @SerialName("primary") PRIMARY,
    @SerialName("default") DEFAULT,
    @SerialName("warning") WARNING,
    @SerialName("danger") DANGER,
}

@Serializable
enum class VoiceMode(val wire: String, val label: String) {
    @SerialName("operator") OPERATOR("operator", "Operator"),
    @SerialName("session") SESSION("session", "Session");

    companion object {
        fun fromWire(value: String?): VoiceMode =
            entries.firstOrNull { it.wire.equals(value?.trim(), ignoreCase = true) } ?: OPERATOR
    }
}

@Serializable
enum class VoicePlace(val wire: String, val label: String) {
    @SerialName("room") ROOM("room", "Room"),
    @SerialName("starting") STARTING("starting", "Starting"),
    @SerialName("mac") MAC("mac", "Mac"),
    @SerialName("phone") PHONE("phone", "Phone"),
    @SerialName("other") OTHER("other", "Other"),
    @SerialName("off") OFF("off", "Off");

    companion object {
        fun fromWire(value: String?): VoicePlace =
            entries.firstOrNull { it.wire.equals(value?.trim(), ignoreCase = true) } ?: OFF
    }
}

@Serializable
enum class BosunAttachStatus(val wire: String, val label: String) {
    @SerialName("started") STARTED("started", "Attached"),
    @SerialName("already_running") ALREADY_RUNNING("already_running", "Already attached"),
    @SerialName("moved") MOVED("moved", "Moved here"),
    @SerialName("voice_failed") VOICE_FAILED("voice_failed", "Voice failed"),
    @SerialName("running_elsewhere") RUNNING_ELSEWHERE("running_elsewhere", "Running elsewhere"),
    @SerialName("changed") CHANGED("changed", "Target changed"),
    @SerialName("needs_choice") NEEDS_CHOICE("needs_choice", "Needs choice"),
    @SerialName("failed") FAILED("failed", "Attach failed"),
}

enum class ThemeId(val id: String, val displayName: String, val isDark: Boolean) {
    CHARCOAL("charcoal", "Charcoal", true),
    OLED("oled", "OLED Black", true),
    TOKYO_NIGHT("tokyo-night", "Tokyo Night", true),
    LIGHT("light", "Light", false);

    companion object {
        fun fromId(value: String?): ThemeId =
            entries.firstOrNull { it.id.equals(value?.trim(), ignoreCase = true) } ?: CHARCOAL
    }
}

enum class TransportMode(val id: String, val shortLabel: String) {
    BRIDGE("bridge", "Bridge"),
    DIRECT("direct", "Direct"),
    DEMO("demo", "Demo");

    companion object {
        fun fromId(value: String?): TransportMode =
            entries.firstOrNull { it.id.equals(value?.trim(), ignoreCase = true) } ?: BRIDGE
    }
}

enum class HomeView(val id: String, val label: String) {
    PULSE("pulse", "Inbox"),
    SPACES("spaces", "Spaces"),
}

enum class DetailTab(val id: String, val label: String) {
    STREAM("stream", "Stream"),
    TERMINAL("terminal", "Terminal"),
    INSPECT("inspect", "Inspect");

    companion object {
        fun fromId(value: String?): DetailTab? = entries.firstOrNull {
            it.id.equals(value?.trim(), ignoreCase = true)
        }
    }
}

enum class PulseFilter(val id: String, val label: String) {
    ALL("all", "All"),
    NEEDS_YOU("needs_you", "Needs you"),
    WORKING("working", "Working"),
    DONE("done", "Done"),
    IDLE("idle", "Idle"),
    PINNED("pinned", "Pinned");

    fun matches(block: BlockSummary): Boolean =
        when (this) {
            ALL -> true
            NEEDS_YOU -> block.state.isNeedsYou
            WORKING -> block.state == BlockState.WORKING
            DONE -> block.state == BlockState.DONE
            IDLE -> block.state == BlockState.IDLE
            PINNED -> block.pinned
        }

    companion object {
        fun fromId(value: String?): PulseFilter =
            entries.firstOrNull { it.id.equals(value?.trim(), ignoreCase = true) } ?: ALL
    }
}

enum class SearchScope(val wire: String, val label: String) {
    ALL("all", "All"),
    ROSTER("roster", "Sessions"),
    TRANSCRIPTS("transcripts", "Transcripts");

    companion object {
        fun fromWire(value: String?): SearchScope =
            entries.firstOrNull { it.wire.equals(value?.trim(), ignoreCase = true) } ?: ALL
    }
}

enum class SettingsSection(val id: String) {
    HOSTS("hosts"),
    THEME("theme"),
    VOICE("voice");

    companion object {
        fun fromId(value: String?): SettingsSection? = entries.firstOrNull {
            it.id.equals(value?.trim(), ignoreCase = true)
        }
    }
}

@Immutable
@Serializable
data class StateSnapshot(
    val ok: Boolean = true,
    val protocolVersion: String = "rex-bridge.v1",
    val mode: String = "live",
    val revision: Long = 0,
    val generatedAt: String = "",
    val host: HostInfo = HostInfo(),
    val attentionCount: Int = 0,
    val counts: StateCounts = StateCounts(),
    val sessions: List<SessionGroup> = emptyList(),
    val blocks: List<BlockSummary> = emptyList(),
    val voice: VoicePlaceState = VoicePlaceState(),
    // Unified Herdr follow-focus state; absent on bridges that predate it.
    val activeFocus: ActiveFocusState? = null,
)

@Immutable
@Serializable
data class ActiveFocusByBackend(
    val rex: String? = null,
    val herdr: String? = null,
)

@Immutable
@Serializable
data class ActiveFocusState(
    val seq: Long = 0,
    val updatedAt: String = "",
    val backend: String? = null,
    val blockId: String? = null,
    val byBackend: ActiveFocusByBackend = ActiveFocusByBackend(),
)

@Immutable
@Serializable
data class HostInfo(
    val hostId: String = "",
    val hostName: String = "Mac",
    val tailnetUrl: String = DEFAULT_BRIDGE_TAILNET_URL,
    val directRexUrl: String = DEFAULT_DIRECT_REX_URL,
    val rexApiRevision: Int = REX_API_REVISION,
    val rexServerVersion: String = "",
    val rexConnected: Boolean = false,
    val herdrConnected: Boolean? = null,
    val herdrVersion: String? = null,
)

@Immutable
@Serializable
data class StateCounts(
    val all: Int = 0,
    val pinned: Int = 0,
    val needsYou: Int = 0,
    val blocked: Int = 0,
    val error: Int = 0,
    val working: Int = 0,
    val done: Int = 0,
    val idle: Int = 0,
    val unread: Int = 0,
)

@Immutable
@Serializable
data class BlockMeta(
    val pinned: Boolean = false,
    val muted: Boolean = false,
    val unread: Boolean = false,
    val unreadCount: Int = 0,
)

/** What a working agent says it is doing: the spinner line it draws in its terminal. */
@Immutable
@Serializable
data class BlockActivity(
    /** The agent's own word for it, without the ellipsis: "Pontificating". */
    val verb: String = "",
    /** When this stretch of work started, epoch ms. Null when the agent shows no elapsed time. */
    val sinceMs: Long? = null,
    /** What else it shows beside the verb: "↓ 47.7k tokens · thought for 1s". */
    val detail: String? = null,
)

@Immutable
@Serializable
data class BlockSummary(
    val blockId: String,
    val sessionId: String,
    val windowId: String,
    val sessionLabel: String = "",
    val windowLabel: String = "",
    val title: String = "",
    val agent: AgentKind = AgentKind.SHELL,
    val agentApp: String = "zsh",
    val state: BlockState = BlockState.IDLE,
    val blockedKind: PromptKind? = null,
    val progress: Int? = null,
    val lastWords: String = "",
    val cwd: String = "",
    val repo: String? = null,
    val branch: String? = null,
    val dirty: Boolean = false,
    val diffAdded: Int = 0,
    val diffRemoved: Int = 0,
    val ports: List<Int> = emptyList(),
    val hasTranscript: Boolean = false,
    val transcriptProfile: String? = null,
    val voiceAttached: Boolean = false,
    val lastExit: Int? = null,
    val mode2004: Boolean = true,
    val cols: Int = 120,
    val rows: Int = 40,
    val ownerClientId: String? = null,
    val pinned: Boolean = false,
    val muted: Boolean = false,
    val unread: Boolean = false,
    val unreadCount: Int = 0,
    val updatedAt: String = "",
    val prompt: PromptCard? = null,
    val elevatedChildStatus: Boolean = false,
    val flavor: String = "terminal",
    // Unified Herdr backend: plain strings, never closed enums, so unknown values decode.
    val backend: String? = null,
    val remoteHost: String? = null,
    val herdrTerminalId: String? = null,
    val herdrSpaceId: String? = null,
    val herdrTabId: String? = null,
    val supportsGuestTyping: Boolean? = null,
    val supportsResize: Boolean? = null,
    /** Set by bridges that read it, and only while someone has this session's Stream open. */
    val activity: BlockActivity? = null,
) {
    val isHerdr: Boolean
        get() = backend == "herdr"

    /** Compact source pill text: `REX`, `HRD`, or `m2·HRD` for a remote Herdr machine. */
    val sourceBadge: String
        get() {
            val base = if (isHerdr) "HRD" else "REX"
            return remoteHost?.takeIf { it.isNotBlank() }?.let { "$it·$base" } ?: base
        }

    fun withMeta(meta: BlockMeta): BlockSummary =
        copy(
            pinned = meta.pinned,
            muted = meta.muted,
            unread = meta.unread,
            unreadCount = meta.unreadCount,
        )
}

@Immutable
@Serializable
data class SessionGroup(
    val sessionId: String,
    val label: String,
    val revision: Long = 0,
    val activeWindowId: String? = null,
    val windows: List<WindowGroup> = emptyList(),
    val backend: String? = null,
    val remoteHost: String? = null,
) {
    val isHerdr: Boolean
        get() = backend == "herdr"
}

@Immutable
@Serializable
data class WindowGroup(
    val windowId: String,
    val sessionId: String,
    val label: String,
    val index: Int = 0,
    val focusedBlockId: String? = null,
    val panes: List<PaneRect> = emptyList(),
)

@Immutable
@Serializable
data class PaneRect(
    val blockId: String,
    val layer: String = "tiled",
    val x: Float = 0f,
    val y: Float = 0f,
    val w: Float = 1f,
    val h: Float = 1f,
    val focused: Boolean = false,
    val state: BlockState = BlockState.IDLE,
    val agent: AgentKind = AgentKind.SHELL,
    val title: String = "",
)

@Immutable
@Serializable
data class PromptCard(
    val promptId: String,
    val blockId: String,
    val kind: PromptKind = PromptKind.PERMISSION,
    val title: String = "",
    val question: String = "",
    val commandPreview: String? = null,
    val fingerprint: String = "",
    val paintedAt: String = "",
    val armDelayMs: Int = 300,
    val allowCustomText: Boolean = false,
    val options: List<PromptOption> = emptyList(),
)

@Immutable
@Serializable
data class PromptOption(
    val optionId: String,
    val label: String,
    val shortLabel: String,
    val description: String? = null,
    val isDefault: Boolean = false,
    val style: PromptOptionStyle = PromptOptionStyle.DEFAULT,
    val requiresConfirm: Boolean = false,
    val confirmLabel: String? = null,
    val inlineVisible: Boolean = false,
)

@Immutable
@Serializable
data class TranscriptTurn(
    val turnId: String,
    val blockId: String,
    val role: String,
    val text: String,
    val timestamp: String,
    val streaming: Boolean = false,
    val model: String? = null,
    val tools: List<TranscriptToolCall> = emptyList(),
    val durationMs: Long? = null,
    /** The model's thinking for this message, when the transcript kept its text. */
    val thinking: String? = null,
    /** How long the model thought. Set without [thinking] when the text was not kept. */
    val thinkingMs: Long? = null,
) {
    val hasThinking: Boolean
        get() = !thinking.isNullOrBlank() || thinkingMs != null
}

@Immutable
@Serializable
data class TranscriptToolCall(
    val toolId: String,
    val name: String,
    val summary: String,
    val status: String = "ok",
    val outputPreview: String? = null,
)

@Immutable
@Serializable
data class TranscriptResponse(
    val ok: Boolean = true,
    val blockId: String,
    val source: String = "none",
    val profilePath: String? = null,
    val sessionFile: String? = null,
    val hasMore: Boolean = false,
    val nextCursor: String? = null,
    val totalTurns: Int = 0,
    val turns: List<TranscriptTurn> = emptyList(),
)

@Immutable
@Serializable
data class ProcessNode(
    val pid: Int,
    val name: String = "",
    val argv0: String = "",
    val path: String? = null,
    val cwd: String? = null,
)

@Immutable
@Serializable
data class ProcessInfo(
    val lastExit: Int? = null,
    val home: String? = null,
    val child: ProcessNode? = null,
    val foreground: ProcessNode? = null,
    val ancestors: List<ProcessNode> = emptyList(),
) {
    /** All live PIDs reported across Rex's process tree response. */
    fun livePids(): Set<Int> {
        val result = HashSet<Int>(ancestors.size + 2)
        child?.let { result.add(it.pid) }
        foreground?.let { result.add(it.pid) }
        ancestors.forEach { result.add(it.pid) }
        return result
    }

    /** All live process names across child, foreground, and ancestors. */
    fun liveNames(): Set<String> {
        val result = HashSet<String>(ancestors.size + 2)
        child?.name?.takeIf { it.isNotEmpty() }?.let(result::add)
        foreground?.name?.takeIf { it.isNotEmpty() }?.let(result::add)
        ancestors.mapNotNull { it.name.takeIf(String::isNotEmpty) }.forEach(result::add)
        return result
    }

    /** Prefer foreground cwd over OSC 7 pwd, which is empty when shells omit OSC 7. */
    fun preferredCwd(): String? =
        foreground?.cwd?.takeIf { it.isNotBlank() }
            ?: ancestors.lastOrNull { !it.cwd.isNullOrBlank() }?.cwd
            ?: child?.cwd?.takeIf { it.isNotBlank() }
}

@Immutable
@Serializable
data class OscStatusRecord(
    val id: String? = null,
    val state: BlockState = BlockState.IDLE,
    val kind: PromptKind? = null,
    val app: String = "",
    val effectiveApp: String = "",
    val progress: Int? = null,
    val message: String? = null,
    val updatedAt: String = "",
    val ownerPid: Int = 0,
    val ownerName: String = "",
    val stale: Boolean = false,
    val elevated: Boolean = false,
)

@Immutable
@Serializable
data class ListeningPort(
    val port: Int,
    val protocol: String = "tcp",
    val address: String = "127.0.0.1",
    val pid: Int = 0,
    val processName: String = "",
    val url: String = "",
)

@Immutable
@Serializable
data class TerminalModes(
    val bracketedPaste2004: Boolean = true,
    val altScreen: Boolean = false,
    val applicationCursor: Boolean = false,
    val focusEvents: Boolean = false,
    val mouseTracking: Boolean = false,
    val kittyKeyboard: Boolean = false,
)

@Immutable
@Serializable
data class TerminalSize(
    val cols: Int = 120,
    val rows: Int = 40,
    val cellWidthPx: Int = 7,
    val cellHeightPx: Int = 14,
)

@Immutable
@Serializable
data class DemoBlockDetail(
    val process: ProcessInfo = ProcessInfo(),
    val oscHistory: List<OscStatusRecord> = emptyList(),
    val ports: List<ListeningPort> = emptyList(),
    val modes: TerminalModes = TerminalModes(),
    val size: TerminalSize = TerminalSize(),
)

@Immutable
@Serializable
data class BlockDetailResponse(
    val ok: Boolean = true,
    val block: BlockSummary,
    val process: ProcessInfo = ProcessInfo(),
    val oscHistory: List<OscStatusRecord> = emptyList(),
    val ports: List<ListeningPort> = emptyList(),
    val modes: TerminalModes = TerminalModes(),
    val size: TerminalSize = TerminalSize(),
)

@Immutable
@Serializable
data class GitInfo(
    val repo: String = "",
    val rootPath: String = "",
    val branch: String = "",
    val upstream: String? = null,
    val ahead: Int = 0,
    val behind: Int = 0,
    val dirty: Boolean = false,
    val stagedCount: Int = 0,
    val unstagedCount: Int = 0,
    val untrackedCount: Int = 0,
    val added: Int = 0,
    val removed: Int = 0,
)

@Immutable
@Serializable
data class DiffFile(
    val path: String,
    val status: String = "modified",
    val added: Int = 0,
    val removed: Int = 0,
    val binary: Boolean = false,
    val patch: String = "",
)

@Immutable
@Serializable
data class DiffResponse(
    val ok: Boolean = true,
    val blockId: String,
    val git: GitInfo? = null,
    val truncated: Boolean = false,
    val files: List<DiffFile> = emptyList(),
)

@Immutable
@Serializable
data class ScreenResponse(
    val ok: Boolean = true,
    val blockId: String,
    val format: String = "vt",
    val cols: Int = 120,
    val rows: Int = 40,
    val cursorX: Int = 0,
    val cursorY: Int = 0,
    val cursorVisible: Boolean = true,
    val mode2004: Boolean = true,
    val altScreen: Boolean = false,
    val ownerClientId: String? = null,
    val snapshotSeq: Long = 0,
    val content: String = "",
)

@Immutable
@Serializable
data class VoicePlaceState(
    val ok: Boolean = true,
    val place: VoicePlace = VoicePlace.OFF,
    val app: Boolean = false,
    val appBusy: Boolean = false,
    val daemon: Boolean = false,
    val call: String = "closed",
    val audio: String = "none",
    val other: String? = null,
    val transition: String? = null,
    val helper: Boolean = false,
    val active: String = "",
    val error: String? = null,
    val mode: VoiceMode = VoiceMode.OPERATOR,
    val attachedBlockId: String? = null,
    val attachedSessionId: String? = null,
    val room: String = "bosun",
    val livekitUrl: String? = null,
)

@Immutable
@Serializable
data class VoiceCaptionSegment(
    val id: String,
    val role: String,
    val text: String,
    val closed: Boolean = true,
    val at: String = "",
    val blockId: String? = null,
)

@Immutable
@Serializable
data class VoiceTokenResponse(
    val ok: Boolean = true,
    val url: String = "",
    val token: String = "",
    val room: String = "bosun",
    val identity: String = DEFAULT_BOSUN_DEVICE,
    val expiresInSec: Int = 86400,
    val demo: Boolean = false,
)

@Immutable
@Serializable
data class VoiceClaimResponse(
    val ok: Boolean = false,
    val via: String = "none",
    val place: VoicePlace = VoicePlace.OFF,
    val transition: String? = null,
    val reason: String? = null,
)

@Serializable
data class VoiceAttachRequest(
    val mode: VoiceMode,
    val sessionId: String? = null,
    val blockId: String? = null,
    val take: Boolean? = null,
    val expect: String? = null,
)

@Immutable
@Serializable
data class VoiceAttachResponse(
    val ok: Boolean = false,
    val status: BosunAttachStatus = BosunAttachStatus.FAILED,
    val mode: VoiceMode = VoiceMode.OPERATOR,
    val blockId: String? = null,
    val sessionId: String? = null,
    val current: String? = null,
    val message: String? = null,
)

@Immutable
@Serializable
data class VoiceStopAgentResponse(
    val ok: Boolean = false,
    val blockId: String? = null,
    val action: String = "guarded_esc",
    val message: String? = null,
)

@Immutable
@Serializable
data class VoiceDictateResponse(
    val ok: Boolean = true,
    val text: String = "",
    val durationMs: Long = 0,
    val engine: String = "parakeet",
)

@Serializable
data class SendRequest(
    val text: String,
    val submit: Boolean = true,
    val idempotencyKey: String,
    val forceWhileTyping: Boolean = false,
    val allowUnsafeNewlines: Boolean = false,
    val flattenNewlines: Boolean = false,
)

@Immutable
@Serializable
data class SendResponse(
    val ok: Boolean = true,
    val blockId: String,
    val idempotencyKey: String,
    val status: String = "sent",
    val bytesWritten: Int = 0,
    val mode2004: Boolean = true,
    val draftCheckMs: Long = 0,
    val sentAt: String = "",
)

@Serializable
data class PromptAnswerRequest(
    val promptId: String,
    val optionId: String,
    val fingerprint: String,
    val confirmed: Boolean = false,
    val customText: String? = null,
    val idempotencyKey: String,
)

@Immutable
@Serializable
data class PromptAnswerResponse(
    val ok: Boolean = true,
    val blockId: String,
    val promptId: String,
    val optionId: String,
    val status: String = "accepted",
    val verified: Boolean = true,
    val waitMs: Long = 0,
)

@Immutable
@Serializable
data class KeyResponse(
    val ok: Boolean = true,
    val blockId: String,
    val key: String,
    val bytesWritten: Int = 0,
)

@Immutable
@Serializable
data class OwnResponse(
    val ok: Boolean = true,
    val blockId: String,
    val owned: Boolean = false,
    val ownerClientId: String? = null,
    val cols: Int = 120,
    val rows: Int = 40,
)

@Immutable
@Serializable
data class ResizeResponse(
    val ok: Boolean = true,
    val blockId: String,
    val cols: Int,
    val rows: Int,
)

@Immutable
@Serializable
data class MetaPatchRequest(
    val pinned: Boolean? = null,
    val muted: Boolean? = null,
    val unread: Boolean? = null,
)

@Immutable
@Serializable
data class MetaPatchResponse(
    val ok: Boolean = true,
    val blockId: String,
    val meta: BlockMeta,
)

@Immutable
@Serializable
data class CreateBlockResponse(
    val ok: Boolean = true,
    val sessionId: String,
    val windowId: String,
    val blockId: String,
)

@Immutable
@Serializable
data class ClosePaneResponse(
    val ok: Boolean = true,
    val blockId: String,
    val emptySessionRemaining: Boolean = false,
)

@Immutable
@Serializable
data class FocusMacResponse(
    val ok: Boolean = true,
    val blockId: String,
    val clientId: String = "",
)

@Immutable
@Serializable
data class HealthResponse(
    val ok: Boolean = true,
    val protocolVersion: String = "rex-bridge.v1",
    val version: String = "0.1.0",
    val mode: String = "live",
    val rexConnected: Boolean = false,
    val rexApiRevision: Int = REX_API_REVISION,
    val rexServerVersion: String = "",
    val bosunAvailable: Boolean = false,
    val sttAvailable: Boolean = false,
    val hostName: String = "Mac",
    val uptimeMs: Long = 0,
    val now: String = "",
    val capabilities: List<String> = emptyList(),
    val herdrConnected: Boolean? = null,
    val herdrVersion: String? = null,
)

/** `POST /api/blocks/{id}/files` reply; [name] and [path] are final on the terminal's machine. */
@Immutable
@Serializable
data class BlockFileUploadResponse(
    val ok: Boolean = true,
    val blockId: String = "",
    val name: String = "",
    val bytes: Long = 0,
    val path: String,
)

/** Client-only roster source filter (never on the wire). */
enum class BackendFilter(val id: String, val label: String) {
    ALL("all", "All"),
    REX("rex", "Rex"),
    HERDR("herdr", "Herdr");

    fun matches(block: BlockSummary): Boolean =
        when (this) {
            ALL -> true
            REX -> !block.isHerdr
            HERDR -> block.isHerdr
        }

    fun matches(session: SessionGroup, blocksInSession: List<BlockSummary>): Boolean =
        when (this) {
            ALL -> true
            REX -> !session.isHerdr && blocksInSession.none { it.isHerdr }
            HERDR -> session.isHerdr || blocksInSession.any { it.isHerdr }
        }
}

@Immutable
@Serializable
data class RexActionItem(
    val name: String,
    val category: String = "pane",
    val label: String,
    val description: String = "",
    val requiresBlock: Boolean = false,
    val destructive: Boolean = false,
)

@Immutable
@Serializable
data class ActionsResponse(
    val ok: Boolean = true,
    val clientId: String? = null,
    val clientLabel: String? = null,
    val actions: List<RexActionItem> = emptyList(),
)

@Immutable
@Serializable
data class ActionPerformResponse(
    val ok: Boolean = true,
    val action: String,
    val performedAt: String = "",
)

@Immutable
@Serializable
data class RosterSearchHit(
    val blockId: String,
    val sessionId: String,
    val title: String,
    val sessionLabel: String,
    val windowLabel: String,
    val agent: AgentKind,
    val state: BlockState,
    val branch: String? = null,
    val ports: List<Int> = emptyList(),
    val matchField: String = "title",
    val snippet: String = "",
    val score: Double = 0.0,
)

@Immutable
@Serializable
data class TranscriptSearchHit(
    val blockId: String,
    val turnId: String,
    val role: String,
    val title: String,
    val agent: AgentKind,
    val timestamp: String,
    val snippet: String,
    val matchStart: Int = 0,
    val matchLength: Int = 0,
)

@Immutable
@Serializable
data class SearchResponse(
    val ok: Boolean = true,
    val query: String,
    val scope: String = "all",
    val capped: Boolean = false,
    val elapsedMs: Long = 0,
    val rosterHits: List<RosterSearchHit> = emptyList(),
    val transcriptHits: List<TranscriptSearchHit> = emptyList(),
)

@Serializable
data class ApiErrorEnvelope(
    val ok: Boolean = false,
    val error: ApiErrorBody = ApiErrorBody(),
)

@Serializable
data class ApiErrorBody(
    val code: String = "internal_error",
    val message: String = "Unexpected error.",
    val retryable: Boolean = false,
    val details: JsonObject? = null,
)

class RexApiException(
    val httpStatus: Int,
    val code: String,
    override val message: String,
    val retryable: Boolean = false,
    val draftPreview: String? = null,
) : Exception(message)

// Fixture container schemas matching shared/fixtures/demo-*.json verbatim.

@Serializable
data class DemoStateFixture(
    val ok: Boolean = true,
    val protocolVersion: String = "rex-bridge.v1",
    val mode: String = "demo",
    val revision: Long = 0,
    val generatedAt: String = "",
    val host: HostInfo = HostInfo(),
    val attentionCount: Int = 0,
    val counts: StateCounts = StateCounts(),
    val sessions: List<SessionGroup> = emptyList(),
    val blocks: List<BlockSummary> = emptyList(),
    val voice: VoicePlaceState = VoicePlaceState(),
    val voiceCaptions: List<VoiceCaptionSegment> = emptyList(),
    val blockDetails: Map<String, DemoBlockDetail> = emptyMap(),
) {
    fun toSnapshot(): StateSnapshot =
        StateSnapshot(
            ok = ok,
            protocolVersion = protocolVersion,
            mode = mode,
            revision = revision,
            generatedAt = generatedAt,
            host = host,
            attentionCount = PulseRules.attentionCount(blocks),
            counts = PulseRules.computeCounts(blocks),
            sessions = sessions,
            blocks = PulseRules.sortCanonical(blocks),
            voice = voice,
        )
}

@Serializable
data class DemoTranscriptsFixture(
    val protocolVersion: String = "rex-bridge.v1",
    val byBlockId: Map<String, TranscriptResponse> = emptyMap(),
)

@Serializable
data class DemoScreensFixture(
    val protocolVersion: String = "rex-bridge.v1",
    val byBlockId: Map<String, ScreenResponse> = emptyMap(),
)

@Serializable
data class DemoDiffsFixture(
    val protocolVersion: String = "rex-bridge.v1",
    val byBlockId: Map<String, DiffResponse> = emptyMap(),
)

// Blank unless android/local.properties sets rex.bridgeUrl, rex.directRexUrl and rex.bosunUrl;
// a blank URL leaves the transport idle and the UI asks for one in Settings.
val DEFAULT_BRIDGE_TAILNET_URL: String = BuildConfig.DEFAULT_BRIDGE_URL
const val DEFAULT_BRIDGE_EMULATOR_URL = "http://10.0.2.2:7460"
val DEFAULT_DIRECT_REX_URL: String = BuildConfig.DEFAULT_DIRECT_REX_URL
val DEFAULT_BOSUN_DIRECT_URL: String = BuildConfig.DEFAULT_BOSUN_URL
const val DEFAULT_BOSUN_DEVICE = "pixel-app"
const val DEFAULT_BOSUN_KIND = "android"
const val REX_API_REVISION = 37
const val TAILSCALE_PACKAGE = "com.tailscale.ipn"

/** Pure sorting, counting, OSC 7501 normalization, formatting, and redaction rules. */
object PulseRules {
    private val BOSUN_DEVICE_REGEX =
        Regex("^(?:(?:pixel|ipad|mac)-(?:web|flick|app)|test-[a-z0-9-]{1,24})$")

    private val SECRET_REGEX =
        Regex(
            "(?:sk-[A-Za-z0-9_-]{12,}|Bearer\\s+[A-Za-z0-9._~+/-]{10,}|" +
                "ghp_[A-Za-z0-9]{16,}|xox[baprs]-[A-Za-z0-9-]{10,})",
        )

    /**
     * Canonical Pulse sort order (docs/protocol.md):
     * 1. pinned === true first, ordered by urgency (blocked -> error -> working -> done -> idle),
     *    then updatedAt desc, then full blockId asc (never truncated!).
     * 2. Unpinned sections in urgency order, updatedAt desc, full blockId asc.
     */
    val canonicalComparator: Comparator<BlockSummary> = Comparator { a, b ->
        if (a.pinned != b.pinned) {
            return@Comparator if (a.pinned) -1 else 1
        }

        val urgencyDiff = a.state.urgency.compareTo(b.state.urgency)
        if (urgencyDiff != 0) {
            return@Comparator urgencyDiff
        }

        val timeDiff = parseInstantMs(b.updatedAt).compareTo(parseInstantMs(a.updatedAt))
        if (timeDiff != 0) {
            return@Comparator timeDiff
        }

        a.blockId.compareTo(b.blockId)
    }

    fun sortCanonical(blocks: List<BlockSummary>): List<BlockSummary> =
        blocks.sortedWith(canonicalComparator)

    /** Non-muted blocked blocks (including pinned ones) power the ? N chip. */
    fun attentionCount(blocks: List<BlockSummary>): Int = blocks.count {
        it.state == BlockState.BLOCKED && !it.muted
    }

    /** Targets cycled by tapping ? N: non-muted blocked, falling back to non-muted error. */
    fun attentionTargets(blocks: List<BlockSummary>): List<BlockSummary> {
        val sorted = sortCanonical(blocks)
        val blocked = sorted.filter { it.state == BlockState.BLOCKED && !it.muted }
        if (blocked.isNotEmpty()) {
            return blocked
        }
        return sorted.filter { it.state == BlockState.ERROR && !it.muted }
    }

    fun computeCounts(blocks: List<BlockSummary>): StateCounts {
        var pinned = 0
        var blocked = 0
        var error = 0
        var working = 0
        var done = 0
        var idle = 0
        var unread = 0

        for (block in blocks) {
            if (block.pinned) pinned++
            if (block.unread) unread++
            when (block.state) {
                BlockState.BLOCKED -> blocked++
                BlockState.ERROR -> error++
                BlockState.WORKING -> working++
                BlockState.DONE -> done++
                BlockState.IDLE -> idle++
            }
        }

        return StateCounts(
            all = blocks.size,
            pinned = pinned,
            needsYou = blocked + error,
            blocked = blocked,
            error = error,
            working = working,
            done = done,
            idle = idle,
            unread = unread,
        )
    }

    fun isValidBosunDevice(device: String): Boolean = BOSUN_DEVICE_REGEX.matches(device.trim())

    fun redactSecrets(text: String): String = SECRET_REGEX.replace(text, "[REDACTED]")

    fun parseInstantMs(iso: String): Long {
        if (iso.isBlank()) {
            return 0L
        }
        return runCatching { Instant.parse(iso).toEpochMilli() }.getOrDefault(0L)
    }

    fun relativeTimeLabel(iso: String, referenceIso: String? = null): String {
        val targetMs = parseInstantMs(iso)
        if (targetMs == 0L) {
            return ""
        }
        val nowMs =
            referenceIso?.takeIf { it.isNotBlank() }?.let(::parseInstantMs)?.takeIf { it > 0L }
                ?: System.currentTimeMillis()
        val deltaSec = ((nowMs - targetMs) / 1_000L).coerceAtLeast(0L)
        return when {
            deltaSec < 5L -> "now"
            deltaSec < 60L -> "${deltaSec}s"
            deltaSec < 3_600L -> "${deltaSec / 60L}m"
            deltaSec < 86_400L -> "${deltaSec / 3_600L}h"
            else -> "${deltaSec / 86_400L}d"
        }
    }

    data class NormalizedOscResult(
        val effectiveState: BlockState,
        val blockedKind: PromptKind?,
        val progress: Int?,
        val message: String?,
        val elevatedChildStatus: Boolean,
        val records: List<OscStatusRecord>,
    )

    /**
     * Filters stale OSC 7501 child records whose ownerPid / ownerName no longer belong to the live
     * process tree, and elevates any active blocked child over an idle root (Invariant 5).
     */
    fun normalizeOscRecords(
        rawRecords: List<OscStatusRecord>,
        process: ProcessInfo?,
    ): NormalizedOscResult {
        if (rawRecords.isEmpty()) {
            return NormalizedOscResult(
                effectiveState = BlockState.IDLE,
                blockedKind = null,
                progress = null,
                message = null,
                elevatedChildStatus = false,
                records = emptyList(),
            )
        }

        val livePids = process?.livePids().orEmpty()
        val liveNames = process?.liveNames().orEmpty()
        val checkProcess = livePids.isNotEmpty() || liveNames.isNotEmpty()

        val flagged = rawRecords.map { rec ->
            val isChild = !rec.id.isNullOrBlank()
            val staleChild =
                if (!isChild || !checkProcess) {
                    rec.stale
                } else {
                    val pidMatches = rec.ownerPid > 0 && rec.ownerPid in livePids
                    val nameMatches = rec.ownerName.isNotBlank() && rec.ownerName in liveNames
                    // When a PID is reported, require it to still be alive; name must also
                    // agree if process names are available so reused PIDs don't spoof state.
                    val alive =
                        if (rec.ownerPid > 0 && livePids.isNotEmpty()) {
                            pidMatches &&
                                (liveNames.isEmpty() || rec.ownerName.isBlank() || nameMatches)
                        } else {
                            nameMatches
                        }
                    !alive
                }
            rec.copy(stale = staleChild, elevated = false)
        }

        val active = flagged.filterNot { it.stale }
        val root = active.lastOrNull { it.id.isNullOrBlank() }
        val activeChildren = active.filter { !it.id.isNullOrBlank() }
        val blockedChild =
            activeChildren
                .filter { it.state == BlockState.BLOCKED }
                .maxByOrNull { parseInstantMs(it.updatedAt) }

        val shouldElevate =
            blockedChild != null && (root == null || root.state != BlockState.BLOCKED)

        val finalRecords = flagged.map { rec ->
            if (
                shouldElevate &&
                    rec.id == blockedChild?.id &&
                    rec.updatedAt == blockedChild?.updatedAt &&
                    !rec.stale
            ) {
                rec.copy(elevated = true)
            } else {
                rec
            }
        }

        val winner =
            when {
                shouldElevate -> blockedChild
                root != null -> root
                activeChildren.isNotEmpty() ->
                    activeChildren.minWithOrNull(
                        compareBy<OscStatusRecord> { it.state.urgency }
                            .thenByDescending { parseInstantMs(it.updatedAt) },
                    )
                else -> null
            }

        return NormalizedOscResult(
            effectiveState = winner?.state ?: BlockState.IDLE,
            blockedKind = winner?.kind,
            progress = winner?.progress,
            message = winner?.message,
            elevatedChildStatus = shouldElevate && root?.state == BlockState.IDLE,
            records = finalRecords,
        )
    }
}
