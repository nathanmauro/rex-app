package dev.nathan.rex.transport

import android.content.res.AssetManager
import dev.nathan.rex.model.ActionPerformResponse
import dev.nathan.rex.model.ActionsResponse
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockDetailResponse
import dev.nathan.rex.model.BlockFileUploadResponse
import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.BosunAttachStatus
import dev.nathan.rex.model.ClosePaneResponse
import dev.nathan.rex.model.CreateBlockResponse
import dev.nathan.rex.model.DemoBlockDetail
import dev.nathan.rex.model.DemoDiffsFixture
import dev.nathan.rex.model.DemoScreensFixture
import dev.nathan.rex.model.DemoStateFixture
import dev.nathan.rex.model.DemoTranscriptsFixture
import dev.nathan.rex.model.DiffResponse
import dev.nathan.rex.model.FocusMacResponse
import dev.nathan.rex.model.HealthResponse
import dev.nathan.rex.model.KeyResponse
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.MetaPatchResponse
import dev.nathan.rex.model.OwnResponse
import dev.nathan.rex.model.PaneRect
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptAnswerResponse
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.ResizeResponse
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.ScreenResponse
import dev.nathan.rex.model.SearchResponse
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SendRequest
import dev.nathan.rex.model.SendResponse
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.model.TranscriptResponse
import dev.nathan.rex.model.TranscriptSearchHit
import dev.nathan.rex.model.TranscriptToolCall
import dev.nathan.rex.model.TranscriptTurn
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.model.VoiceAttachRequest
import dev.nathan.rex.model.VoiceAttachResponse
import dev.nathan.rex.model.VoiceCaptionSegment
import dev.nathan.rex.model.VoiceClaimResponse
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.model.VoicePlaceState
import dev.nathan.rex.model.VoiceStopAgentResponse
import dev.nathan.rex.model.VoiceTokenResponse
import dev.nathan.rex.model.WindowGroup
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * Stateful 100% offline in-memory transport powered directly by the bundled
 * `shared/fixtures/demo-*.json` files. Safe for zero-network use and deterministic emulator QA
 * without touching live Mac sockets.
 */
class DemoOfflineTransport(
    stateJson: String,
    transcriptsJson: String,
    screensJson: String,
    diffsJson: String,
    actionsJson: String,
    private val armingDelayEnabled: Boolean = true,
) : RexTransport {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val lock = Any()

    private val initialStateFixture: DemoStateFixture = RexJson.decodeFromString(stateJson)
    private val actionsFixture: ActionsResponse = RexJson.decodeFromString(actionsJson)

    private val blocks = LinkedHashMap<String, BlockSummary>()
    private val sessions = ArrayList<SessionGroup>()
    private val details = LinkedHashMap<String, DemoBlockDetail>()
    private val transcripts = LinkedHashMap<String, TranscriptResponse>()
    private val screens = LinkedHashMap<String, ScreenResponse>()
    private val diffs = LinkedHashMap<String, DiffResponse>()
    private var voiceState: VoicePlaceState = initialStateFixture.voice
    val initialVoiceCaptions: List<VoiceCaptionSegment> = initialStateFixture.voiceCaptions

    private val idempotencySends = ConcurrentHashMap<String, Pair<String, SendResponse>>()
    private val idempotencyPrompts = ConcurrentHashMap<String, PromptAnswerResponse>()
    private val activeStreams = ConcurrentHashMap<Int, String>()
    private val revision = AtomicLong(initialStateFixture.revision)
    private val idCounter = AtomicInteger(900)
    private val promptPaintedMonoMs = ConcurrentHashMap<String, Long>()

    override val mode: TransportMode = TransportMode.DEMO
    override val supportsTranscripts: Boolean = true
    override val supportsGitDiff: Boolean = true
    override val supportsTranscriptSearch: Boolean = true
    override val supportsServerPrompts: Boolean = true
    override val supportsVoiceProxy: Boolean = true

    private val _connectionStatus =
        MutableStateFlow(
            ConnectionStatus(
                phase = ConnectionPhase.CONNECTED,
                mode = TransportMode.DEMO,
                hostName = initialStateFixture.host.hostName.ifBlank { "my-mac" },
                serverMode = "demo",
                rttMs = 1L,
                rexConnected = true,
                rexApiRevision = initialStateFixture.host.rexApiRevision,
                rexServerVersion = initialStateFixture.host.rexServerVersion,
                bosunAvailable = true,
                sttAvailable = true,
            ),
        )
    override val connectionStatus: StateFlow<ConnectionStatus> = _connectionStatus.asStateFlow()

    private val _events = MutableSharedFlow<TransportEvent>(replay = 1, extraBufferCapacity = 64)
    override val events: SharedFlow<TransportEvent> = _events.asSharedFlow()

    private val _terminalEvents = MutableSharedFlow<TerminalStreamEvent>(extraBufferCapacity = 128)
    override val terminalEvents: SharedFlow<TerminalStreamEvent> = _terminalEvents.asSharedFlow()
    private val terminalSinks = TerminalSinkRegistry()

    /** Lossless, ordered delivery to the stream's sink; only control events hit the flow. */
    private fun emitTerminal(event: TerminalStreamEvent) {
        terminalSinks.dispatch(event)
        if (event !is TerminalStreamEvent.Data) {
            _terminalEvents.tryEmit(event)
        }
    }

    init {
        initialStateFixture.blocks.forEach { b -> blocks[b.blockId] = b }
        sessions.addAll(initialStateFixture.sessions)
        details.putAll(initialStateFixture.blockDetails)
        transcripts.putAll(
            RexJson.decodeFromString<DemoTranscriptsFixture>(transcriptsJson).byBlockId,
        )
        screens.putAll(RexJson.decodeFromString<DemoScreensFixture>(screensJson).byBlockId)
        diffs.putAll(RexJson.decodeFromString<DemoDiffsFixture>(diffsJson).byBlockId)
    }

    override fun start() {
        _events.tryEmit(TransportEvent.Snapshot(buildSnapshotLocked()))
    }

    override fun stop() {
        activeStreams.clear()
        scope.cancel()
    }

    override fun onAppForeground() = Unit

    private fun buildSnapshotLocked(): StateSnapshot {
        val sorted = PulseRules.sortCanonical(blocks.values.toList())
        return StateSnapshot(
            ok = true,
            protocolVersion = "rex-bridge.v1",
            mode = "demo",
            revision = revision.get(),
            generatedAt = initialStateFixture.generatedAt,
            host = initialStateFixture.host,
            attentionCount = PulseRules.attentionCount(sorted),
            counts = PulseRules.computeCounts(sorted),
            sessions = syncSessionPanesLocked(),
            blocks = sorted,
            voice = voiceState,
        )
    }

    private fun syncSessionPanesLocked(): List<SessionGroup> = sessions.map { s ->
        s.copy(
            windows =
                s.windows.map { w ->
                    w.copy(
                        panes =
                            w.panes.mapNotNull { p ->
                                val b = blocks[p.blockId] ?: return@mapNotNull null
                                p.copy(state = b.state, agent = b.agent, title = b.title)
                            },
                    )
                },
        )
    }

    override suspend fun checkHealth(): Result<HealthResponse> =
        Result.success(
            HealthResponse(
                ok = true,
                protocolVersion = "rex-bridge.v1",
                version = "0.1.0-demo",
                mode = "demo",
                rexConnected = true,
                rexApiRevision = initialStateFixture.host.rexApiRevision,
                rexServerVersion = initialStateFixture.host.rexServerVersion,
                bosunAvailable = true,
                sttAvailable = true,
                hostName = initialStateFixture.host.hostName,
                uptimeMs = 12_000L,
                now = Instant.now().toString(),
                capabilities = listOf(BLOCK_FILES_CAPABILITY),
            ),
        )

    override suspend fun fetchState(): Result<StateSnapshot> =
        synchronized(lock) { Result.success(buildSnapshotLocked()) }

    override suspend fun fetchBlockDetail(blockId: String): Result<BlockDetailResponse> =
        synchronized(lock) {
            val block =
                blocks[blockId]
                    ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
            val detail = details[blockId] ?: DemoBlockDetail()
            Result.success(
                BlockDetailResponse(
                    ok = true,
                    block = block,
                    process = detail.process,
                    oscHistory = detail.oscHistory,
                    ports = detail.ports,
                    modes = detail.modes,
                    size = detail.size,
                ),
            )
        }

    override suspend fun patchMeta(
        blockId: String,
        patch: MetaPatchRequest,
    ): Result<MetaPatchResponse> {
        val (meta, snap) =
            synchronized(lock) {
                val block =
                    blocks[blockId]
                        ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
                val nextUnread = patch.unread ?: block.unread
                val meta =
                    BlockMeta(
                        pinned = patch.pinned ?: block.pinned,
                        muted = patch.muted ?: block.muted,
                        unread = nextUnread,
                        unreadCount = if (!nextUnread) 0 else block.unreadCount.coerceAtLeast(1),
                    )
                blocks[blockId] = block.withMeta(meta)
                revision.incrementAndGet()
                meta to buildSnapshotLocked()
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(MetaPatchResponse(ok = true, blockId = blockId, meta = meta))
    }

    override suspend fun fetchTranscript(
        blockId: String,
        before: String?,
        limit: Int,
    ): Result<TranscriptResponse> =
        synchronized(lock) {
            val found =
                transcripts[blockId]
                    ?: TranscriptResponse(ok = true, blockId = blockId, source = "none")
            Result.success(found)
        }

    override suspend fun fetchScreen(
        blockId: String,
        format: String,
        lines: Int,
        unwrap: Boolean,
    ): Result<ScreenResponse> =
        synchronized(lock) {
            val found =
                screens[blockId]
                    ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
            Result.success(found)
        }

    override suspend fun sendMessage(
        blockId: String,
        request: SendRequest,
    ): Result<SendResponse> {
        val digest = "$blockId|${request.text}|${request.submit}"
        idempotencySends[request.idempotencyKey]?.let { (prevDigest, prevResp) ->
            if (prevDigest != digest) {
                return Result.failure(
                    RexApiException(
                        409,
                        "duplicate_idempotency_key",
                        "Same idempotencyKey reused with a different payload.",
                    ),
                )
            }
            return Result.success(prevResp.copy(status = "deduped"))
        }

        val block =
            synchronized(lock) { blocks[blockId] }
                ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))

        if (block.state == BlockState.BLOCKED && block.prompt != null) {
            return Result.failure(
                RexApiException(
                    409,
                    "agent_blocked",
                    "Pane is waiting on a prompt. Answer the docked prompt card instead.",
                ),
            )
        }

        val hasNewline = request.text.contains('\n') || request.text.contains('\r')
        if (
            hasNewline &&
                !block.mode2004 &&
                !request.flattenNewlines &&
                !request.allowUnsafeNewlines
        ) {
            return Result.failure(
                RexApiException(
                    409,
                    "mode_2004_off",
                    "Multi-line send refused because DEC bracketed paste mode 2004 is OFF.",
                ),
            )
        }

        val payload =
            if (request.flattenNewlines) {
                request.text.replace(Regex("\\r?\\n+"), " ")
            } else {
                request.text
            }
        val nowIso = Instant.now().toString()
        val userTurn =
            TranscriptTurn(
                turnId = "turn:demo-${idCounter.incrementAndGet()}",
                blockId = blockId,
                role = "user",
                text = payload,
                timestamp = nowIso,
            )

        val vtLine = "\n\u001b[38;2;91;157;255m> \u001b[0m$payload\n"
        val snap =
            synchronized(lock) {
                val curScreen = screens[blockId]
                if (curScreen != null) {
                    screens[blockId] = curScreen.copy(content = curScreen.content + vtLine)
                }
                if (block.hasTranscript) {
                    val curTr =
                        transcripts[blockId]
                            ?: TranscriptResponse(ok = true, blockId = blockId, source = "demo")
                    val nextTurns = curTr.turns + userTurn
                    transcripts[blockId] =
                        curTr.copy(turns = nextTurns, totalTurns = nextTurns.size)
                }
                blocks[blockId] =
                    block.copy(
                        state = if (block.hasTranscript) BlockState.WORKING else block.state,
                        lastWords = PulseRules.redactSecrets(payload).take(240),
                        unread = false,
                        unreadCount = 0,
                        updatedAt = nowIso,
                    )
                revision.incrementAndGet()
                buildSnapshotLocked()
            }

        if (block.hasTranscript) {
            _events.tryEmit(TransportEvent.TranscriptAppend(blockId, listOf(userTurn)))
        }
        emitTerminalBytes(blockId, vtLine)
        _events.tryEmit(TransportEvent.Snapshot(snap))

        // Simulate realistic assistant response in offline demo mode.
        if (block.hasTranscript) {
            scope.launch {
                delay(420L)
                val replyId = "turn:demo-${idCounter.incrementAndGet()}"
                val replyText =
                    "Queued in offline demo mode: received `${payload.take(64)}`. " +
                        "Live mode writes atomically via `com.superlogical.terminal.input`."
                val replyTurn =
                    TranscriptTurn(
                        turnId = replyId,
                        blockId = blockId,
                        role = "assistant",
                        text = replyText,
                        timestamp = Instant.now().toString(),
                        streaming = false,
                        model =
                            if (block.agent == AgentKind.CODEX) "gpt-5.3-codex"
                            else "claude-opus-4-6",
                        tools =
                            listOf(
                                TranscriptToolCall(
                                    toolId = "tool:demo-${idCounter.incrementAndGet()}",
                                    name = "DemoGuard",
                                    summary = "mode2004=${block.mode2004} · idempotent",
                                    status = "ok",
                                    outputPreview = "Simulated offline execution succeeded.",
                                ),
                            ),
                        durationMs = 420L,
                    )
                val replyVt = "\u001b[32m✓\u001b[0m $replyText\n"
                val nextSnap =
                    synchronized(lock) {
                        val curTr = transcripts[blockId]
                        if (curTr != null) {
                            val nextTurns = curTr.turns + replyTurn
                            transcripts[blockId] =
                                curTr.copy(turns = nextTurns, totalTurns = nextTurns.size)
                        }
                        screens[blockId]?.let { s ->
                            screens[blockId] = s.copy(content = s.content + replyVt)
                        }
                        blocks[blockId]?.let { b ->
                            blocks[blockId] =
                                b.copy(
                                    state = BlockState.DONE,
                                    lastWords = replyText.take(240),
                                    progress = 100,
                                    updatedAt = replyTurn.timestamp,
                                )
                        }
                        revision.incrementAndGet()
                        buildSnapshotLocked()
                    }
                _events.tryEmit(TransportEvent.TranscriptAppend(blockId, listOf(replyTurn)))
                emitTerminalBytes(blockId, replyVt)
                _events.tryEmit(TransportEvent.Snapshot(nextSnap))
            }
        }

        val response =
            SendResponse(
                ok = true,
                blockId = blockId,
                idempotencyKey = request.idempotencyKey,
                status = "sent",
                bytesWritten = payload.toByteArray(StandardCharsets.UTF_8).size,
                mode2004 = block.mode2004,
                draftCheckMs = 1L,
                sentAt = nowIso,
            )
        idempotencySends[request.idempotencyKey] = digest to response
        return Result.success(response)
    }

    override suspend fun sendKey(
        blockId: String,
        key: NamedKey,
        idempotencyKey: String?,
    ): Result<KeyResponse> {
        val snap =
            synchronized(lock) {
                val block =
                    blocks[blockId]
                        ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
                if (key == NamedKey.CTRL_C || key == NamedKey.ESCAPE) {
                    val label = if (key == NamedKey.CTRL_C) "^C" else "Esc"
                    val note = "\n\u001b[33m[$label sent]\u001b[0m\n"
                    screens[blockId]?.let { s ->
                        screens[blockId] = s.copy(content = s.content + note)
                    }
                    if (block.state == BlockState.WORKING) {
                        blocks[blockId] =
                            block.copy(
                                state = BlockState.IDLE,
                                progress = null,
                                lastWords = "Interrupted with $label (demo)",
                                updatedAt = Instant.now().toString(),
                            )
                        revision.incrementAndGet()
                    }
                    emitTerminalBytes(blockId, note)
                }
                buildSnapshotLocked()
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(
            KeyResponse(ok = true, blockId = blockId, key = key.wire, bytesWritten = 1),
        )
    }

    override suspend fun sendRawTerminalInput(blockId: String, data: String): Result<Unit> {
        if (data.isNotEmpty()) {
            val printable = if (data == "\r") "\n" else data.filter { it >= ' ' }
            if (printable.isNotEmpty()) {
                synchronized(lock) {
                    screens[blockId]?.let { s ->
                        screens[blockId] = s.copy(content = s.content + printable)
                    }
                }
                emitTerminalBytes(blockId, printable)
            }
        }
        return Result.success(Unit)
    }

    override suspend fun answerPrompt(
        blockId: String,
        request: PromptAnswerRequest,
    ): Result<PromptAnswerResponse> {
        idempotencyPrompts[request.idempotencyKey]?.let { prev ->
            return Result.success(prev.copy(status = "deduped"))
        }

        val prompt =
            synchronized(lock) { blocks[blockId]?.prompt }
                ?: return Result.failure(RexApiException(404, "not_found", "No active prompt."))

        if (prompt.promptId != request.promptId || prompt.fingerprint != request.fingerprint) {
            return Result.failure(
                RexApiException(409, "prompt_changed", "Prompt fingerprint changed."),
            )
        }
        val option =
            prompt.options.firstOrNull { it.optionId == request.optionId }
                ?: return Result.failure(RexApiException(404, "not_found", "Unknown optionId."))

        if (option.requiresConfirm && !request.confirmed) {
            return Result.failure(
                RexApiException(
                    409,
                    "confirm_required",
                    "Confirm before applying '${option.label}'.",
                ),
            )
        }

        var waited = 0L
        if (armingDelayEnabled) {
            val paintedAt =
                promptPaintedMonoMs.getOrPut(prompt.promptId) {
                    System.currentTimeMillis() - prompt.armDelayMs
                }
            val elapsed = System.currentTimeMillis() - paintedAt
            val remain = (prompt.armDelayMs - elapsed).coerceAtLeast(0L)
            if (remain > 0L) {
                delay(remain)
                waited = remain
            }
        }

        val nowIso = Instant.now().toString()
        val note = "\n\u001b[32m✓ Prompt answered:\u001b[0m ${option.label}\n"
        val snap =
            synchronized(lock) {
                val b =
                    blocks[blockId]
                        ?: return Result.failure(RexApiException(404, "not_found", "Missing block"))
                if (b.prompt?.fingerprint != request.fingerprint) {
                    return Result.failure(RexApiException(409, "prompt_changed", "Prompt drifted."))
                }
                blocks[blockId] =
                    b.copy(
                        state = BlockState.WORKING,
                        blockedKind = null,
                        prompt = null,
                        progress = 25,
                        elevatedChildStatus = false,
                        unread = false,
                        unreadCount = 0,
                        lastWords = "Approved: ${option.label} — resuming…",
                        updatedAt = nowIso,
                    )
                screens[blockId]?.let { s -> screens[blockId] = s.copy(content = s.content + note) }
                revision.incrementAndGet()
                buildSnapshotLocked()
            }
        emitTerminalBytes(blockId, note)
        _events.tryEmit(TransportEvent.Snapshot(snap))

        val resp =
            PromptAnswerResponse(
                ok = true,
                blockId = blockId,
                promptId = request.promptId,
                optionId = request.optionId,
                status = "accepted",
                verified = true,
                waitMs = waited,
            )
        idempotencyPrompts[request.idempotencyKey] = resp
        return Result.success(resp)
    }

    override suspend fun ownBlock(
        blockId: String,
        take: Boolean,
        cols: Int?,
        rows: Int?,
    ): Result<OwnResponse> =
        synchronized(lock) {
            val b =
                blocks[blockId]
                    ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
            val nextOwner = if (take) "client:android-demo" else initialStateFixture.host.hostId
            val nextCols = cols ?: b.cols
            val nextRows = rows ?: b.rows
            blocks[blockId] = b.copy(ownerClientId = nextOwner, cols = nextCols, rows = nextRows)
            Result.success(
                OwnResponse(
                    ok = true,
                    blockId = blockId,
                    owned = take,
                    ownerClientId = nextOwner,
                    cols = nextCols,
                    rows = nextRows,
                ),
            )
        }

    override suspend fun resizeBlock(
        blockId: String,
        cols: Int,
        rows: Int,
    ): Result<ResizeResponse> =
        synchronized(lock) {
            val b =
                blocks[blockId]
                    ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
            blocks[blockId] = b.copy(cols = cols, rows = rows)
            Result.success(ResizeResponse(ok = true, blockId = blockId, cols = cols, rows = rows))
        }

    override suspend fun fetchDiff(blockId: String): Result<DiffResponse> =
        synchronized(lock) {
            Result.success(
                diffs[blockId]
                    ?: DiffResponse(ok = true, blockId = blockId, git = null, files = emptyList()),
            )
        }

    override suspend fun focusMac(blockId: String): Result<FocusMacResponse> =
        Result.success(
            FocusMacResponse(
                ok = true,
                blockId = blockId,
                clientId = actionsFixture.clientId ?: "client:demo-mac",
            ),
        )

    override suspend fun fetchActions(query: String): Result<ActionsResponse> {
        val q = query.trim().lowercase()
        val list =
            if (q.isEmpty()) {
                actionsFixture.actions
            } else {
                actionsFixture.actions.filter {
                    it.label.lowercase().contains(q) ||
                        it.name.lowercase().contains(q) ||
                        it.description.lowercase().contains(q)
                }
            }
        return Result.success(actionsFixture.copy(actions = list))
    }

    override suspend fun performAction(
        action: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Boolean,
    ): Result<ActionPerformResponse> {
        val item =
            actionsFixture.actions.firstOrNull { it.name == action }
                ?: return Result.failure(
                    RexApiException(
                        403,
                        "verb_not_allowed",
                        "Action '$action' is not allowlisted.",
                    ),
                )
        if (item.destructive && !confirmed) {
            return Result.failure(
                RexApiException(409, "confirm_required", "Confirmation required for '$action'."),
            )
        }
        return Result.success(
            ActionPerformResponse(
                ok = true,
                action = action,
                performedAt = Instant.now().toString(),
            ),
        )
    }

    override suspend fun createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind?,
        backend: String?,
    ): Result<CreateBlockResponse> {
        val id = idCounter.incrementAndGet()
        val sid = "session:019af8a0-1$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val wid = "window:019af8a0-1$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val bid = "block:019af8a0-2$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val agent = preset ?: AgentKind.SHELL
        val sLabel = label?.takeIf { it.isNotBlank() } ?: "workspace-$id"
        val dir = cwd?.takeIf { it.isNotBlank() } ?: "/Users/dev/Developer/proj"

        val snap =
            synchronized(lock) {
                val block =
                    BlockSummary(
                        blockId = bid,
                        sessionId = sid,
                        windowId = wid,
                        sessionLabel = sLabel,
                        windowLabel = "Main",
                        title = "${agent.displayName} · $sLabel",
                        agent = agent,
                        agentApp = agent.wire,
                        state = BlockState.IDLE,
                        lastWords = "Ready in $dir",
                        cwd = dir,
                        hasTranscript = agent != AgentKind.SHELL,
                        updatedAt = Instant.now().toString(),
                    )
                blocks[bid] = block
                screens[bid] =
                    ScreenResponse(
                        ok = true,
                        blockId = bid,
                        content = "\u001b[36mdev@my-mac\u001b[0m $sLabel % ",
                    )
                sessions.add(
                    SessionGroup(
                        sessionId = sid,
                        label = sLabel,
                        revision = 1,
                        activeWindowId = wid,
                        windows =
                            listOf(
                                WindowGroup(
                                    windowId = wid,
                                    sessionId = sid,
                                    label = "Main",
                                    index = 0,
                                    focusedBlockId = bid,
                                    panes =
                                        listOf(
                                            PaneRect(
                                                blockId = bid,
                                                x = 0f,
                                                y = 0f,
                                                w = 1f,
                                                h = 1f,
                                                focused = true,
                                                state = BlockState.IDLE,
                                                agent = agent,
                                                title = block.title,
                                            ),
                                        ),
                                ),
                            ),
                    ),
                )
                revision.incrementAndGet()
                buildSnapshotLocked()
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(
            CreateBlockResponse(ok = true, sessionId = sid, windowId = wid, blockId = bid),
        )
    }

    override suspend fun createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> {
        val id = idCounter.incrementAndGet()
        val wid = "window:019af8a0-1$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val bid = "block:019af8a0-2$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val agent = preset ?: AgentKind.SHELL

        val snap =
            synchronized(lock) {
                val idx = sessions.indexOfFirst { it.sessionId == sessionId }
                if (idx < 0)
                    return Result.failure(RexApiException(404, "not_found", "Unknown session"))
                val s = sessions[idx]
                val wLabel = label?.takeIf { it.isNotBlank() } ?: "Tab ${s.windows.size + 1}"
                val block =
                    BlockSummary(
                        blockId = bid,
                        sessionId = sessionId,
                        windowId = wid,
                        sessionLabel = s.label,
                        windowLabel = wLabel,
                        title = "${agent.displayName} · $wLabel",
                        agent = agent,
                        agentApp = agent.wire,
                        state = BlockState.IDLE,
                        lastWords = "dev@my-mac % ",
                        cwd = cwd ?: "/Users/dev/Developer/proj/${s.label}",
                        hasTranscript = agent != AgentKind.SHELL,
                        updatedAt = Instant.now().toString(),
                    )
                blocks[bid] = block
                screens[bid] =
                    ScreenResponse(
                        ok = true,
                        blockId = bid,
                        content = "\u001b[36mdev@my-mac\u001b[0m ${s.label} % ",
                    )
                val newWin =
                    WindowGroup(
                        windowId = wid,
                        sessionId = sessionId,
                        label = wLabel,
                        index = s.windows.size,
                        focusedBlockId = bid,
                        panes =
                            listOf(
                                PaneRect(
                                    blockId = bid,
                                    x = 0f,
                                    y = 0f,
                                    w = 1f,
                                    h = 1f,
                                    focused = true,
                                    state = BlockState.IDLE,
                                    agent = agent,
                                    title = block.title,
                                ),
                            ),
                    )
                sessions[idx] = s.copy(windows = s.windows + newWin, activeWindowId = wid)
                revision.incrementAndGet()
                buildSnapshotLocked()
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(
            CreateBlockResponse(ok = true, sessionId = sessionId, windowId = wid, blockId = bid),
        )
    }

    override suspend fun splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> {
        val id = idCounter.incrementAndGet()
        val bid = "block:019af8a0-2$id-7000-8000-${UUID.randomUUID().toString().take(12)}"
        val agent = preset ?: AgentKind.SHELL
        val (sid, wid, snap) =
            synchronized(lock) {
                val origin =
                    blocks[blockId]
                        ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
                val block =
                    BlockSummary(
                        blockId = bid,
                        sessionId = origin.sessionId,
                        windowId = origin.windowId,
                        sessionLabel = origin.sessionLabel,
                        windowLabel = origin.windowLabel,
                        title = "Split · ${origin.windowLabel}",
                        agent = agent,
                        agentApp = agent.wire,
                        state = BlockState.IDLE,
                        lastWords = "Split $direction from ${origin.title}",
                        cwd = cwd ?: origin.cwd,
                        repo = origin.repo,
                        branch = origin.branch,
                        updatedAt = Instant.now().toString(),
                    )
                blocks[bid] = block
                screens[bid] =
                    ScreenResponse(
                        ok = true,
                        blockId = bid,
                        content = "\u001b[36mdev@my-mac\u001b[0m ${origin.repo ?: "~"} % ",
                    )
                val sIdx = sessions.indexOfFirst { it.sessionId == origin.sessionId }
                if (sIdx >= 0) {
                    val s = sessions[sIdx]
                    sessions[sIdx] =
                        s.copy(
                            windows =
                                s.windows.map { w ->
                                    if (w.windowId != origin.windowId) {
                                        w
                                    } else {
                                        val nextPanes =
                                            w.panes.flatMap { p ->
                                                if (p.blockId != blockId) {
                                                    listOf(p)
                                                } else if (direction == "down") {
                                                    val half = p.h / 2f
                                                    listOf(
                                                        p.copy(h = half, focused = false),
                                                        PaneRect(
                                                            blockId = bid,
                                                            x = p.x,
                                                            y = p.y + half,
                                                            w = p.w,
                                                            h = half,
                                                            focused = true,
                                                            state = BlockState.IDLE,
                                                            agent = agent,
                                                            title = block.title,
                                                        ),
                                                    )
                                                } else {
                                                    val half = p.w / 2f
                                                    listOf(
                                                        p.copy(w = half, focused = false),
                                                        PaneRect(
                                                            blockId = bid,
                                                            x = p.x + half,
                                                            y = p.y,
                                                            w = half,
                                                            h = p.h,
                                                            focused = true,
                                                            state = BlockState.IDLE,
                                                            agent = agent,
                                                            title = block.title,
                                                        ),
                                                    )
                                                }
                                            }
                                        w.copy(panes = nextPanes, focusedBlockId = bid)
                                    }
                                },
                        )
                }
                revision.incrementAndGet()
                Triple(origin.sessionId, origin.windowId, buildSnapshotLocked())
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(
            CreateBlockResponse(ok = true, sessionId = sid, windowId = wid, blockId = bid),
        )
    }

    override suspend fun closeBlock(
        blockId: String,
        confirmed: Boolean,
    ): Result<ClosePaneResponse> {
        val (emptyRemaining, snap) =
            synchronized(lock) {
                val b =
                    blocks[blockId]
                        ?: return Result.failure(RexApiException(404, "not_found", "Unknown block"))
                if (b.state.isActiveForCloseGuard && !confirmed) {
                    return Result.failure(
                        RexApiException(
                            409,
                            "confirm_required",
                            "Pane is ${b.state.wire}. Confirm before closing.",
                        ),
                    )
                }
                blocks.remove(blockId)
                val empty = blocks.values.none { it.sessionId == b.sessionId }
                revision.incrementAndGet()
                empty to buildSnapshotLocked()
            }
        _events.tryEmit(TransportEvent.Snapshot(snap))
        return Result.success(
            ClosePaneResponse(ok = true, blockId = blockId, emptySessionRemaining = emptyRemaining),
        )
    }

    override suspend fun search(
        query: String,
        scope: SearchScope,
        limit: Int,
    ): Result<SearchResponse> {
        val t0 = System.currentTimeMillis()
        val q = query.trim().lowercase()
        if (q.isEmpty()) {
            return Result.success(SearchResponse(ok = true, query = query, scope = scope.wire))
        }
        val (rosterHits, transcriptHits) =
            synchronized(lock) {
                val roster =
                    if (scope == SearchScope.TRANSCRIPTS) {
                        emptyList()
                    } else {
                        blocks.values
                            .mapNotNull { scoreRosterMatch(it, q) }
                            .sortedByDescending { it.score }
                            .take(limit)
                    }
                val trHits =
                    if (scope == SearchScope.ROSTER) {
                        emptyList()
                    } else {
                        val list = ArrayList<TranscriptSearchHit>()
                        for ((bid, tr) in transcripts) {
                            val block = blocks[bid] ?: continue
                            for (turn in tr.turns) {
                                val idx = turn.text.lowercase().indexOf(q)
                                if (idx >= 0) {
                                    val start = (idx - 36).coerceAtLeast(0)
                                    val end = (idx + q.length + 72).coerceAtMost(turn.text.length)
                                    val prefix = if (start > 0) "…" else ""
                                    val suffix = if (end < turn.text.length) "…" else ""
                                    val snippet = prefix + turn.text.substring(start, end) + suffix
                                    list.add(
                                        TranscriptSearchHit(
                                            blockId = bid,
                                            turnId = turn.turnId,
                                            role = turn.role,
                                            title = block.title,
                                            agent = block.agent,
                                            timestamp = turn.timestamp,
                                            snippet = snippet,
                                            matchStart = prefix.length + (idx - start),
                                            matchLength = q.length,
                                        ),
                                    )
                                    if (list.size >= limit) break
                                }
                            }
                            if (list.size >= limit) break
                        }
                        list
                    }
                roster to trHits
            }
        return Result.success(
            SearchResponse(
                ok = true,
                query = query,
                scope = scope.wire,
                capped = false,
                elapsedMs = (System.currentTimeMillis() - t0).coerceAtLeast(1L),
                rosterHits = rosterHits,
                transcriptHits = transcriptHits,
            ),
        )
    }

    override fun subscribeTerminal(
        blockId: String,
        streamId: Int,
        fit: Boolean,
        cols: Int?,
        rows: Int?,
        replayLines: Int,
        history: Int?,
        reset: Boolean,
        sink: TerminalSink?,
    ) {
        sink?.let { terminalSinks.register(streamId, it) }
        activeStreams[streamId] = blockId
        val screen = synchronized(lock) { screens[blockId] } ?: return
        emitTerminal(
            TerminalStreamEvent.Ready(
                blockId = blockId,
                streamId = streamId,
                cols = cols ?: screen.cols,
                rows = rows ?: screen.rows,
                mode2004 = screen.mode2004,
                altScreen = screen.altScreen,
                ownerClientId = screen.ownerClientId,
                snapshotSeq = screen.snapshotSeq,
                reset = true,
            ),
        )
        emitTerminal(
            TerminalStreamEvent.Data(
                blockId = blockId,
                streamId = streamId,
                bytes = screen.content.toByteArray(StandardCharsets.UTF_8),
            ),
        )
    }

    override fun unsubscribeTerminal(blockId: String, streamId: Int) {
        terminalSinks.unregister(streamId)
        activeStreams.remove(streamId)
    }

    override fun subscribeTranscript(blockId: String) = Unit

    override fun unsubscribeTranscript(blockId: String) = Unit

    override fun subscribeVoice() = Unit

    override fun unsubscribeVoice() = Unit

    override suspend fun fetchVoicePlace(): Result<VoicePlaceState> =
        synchronized(lock) { Result.success(voiceState) }

    override suspend fun fetchVoiceToken(
        device: String,
        kind: String,
    ): Result<VoiceTokenResponse> =
        Result.success(
            VoiceTokenResponse(
                ok = true,
                url = "wss://demo.local:8495",
                token = "demo-offline-token",
                room = "bosun",
                identity = device,
                demo = true,
            ),
        )

    override suspend fun claimVoice(): Result<VoiceClaimResponse> {
        synchronized(lock) {
            voiceState = voiceState.copy(place = VoicePlace.ROOM, call = "live", audio = "phone")
        }
        return Result.success(VoiceClaimResponse(ok = true, via = "demo", place = VoicePlace.ROOM))
    }

    override suspend fun attachVoice(request: VoiceAttachRequest): Result<VoiceAttachResponse> {
        synchronized(lock) {
            voiceState =
                voiceState.copy(
                    mode = request.mode,
                    attachedBlockId =
                        if (request.mode == VoiceMode.SESSION) request.blockId else null,
                    attachedSessionId =
                        if (request.mode == VoiceMode.SESSION) request.sessionId else null,
                )
            if (request.mode == VoiceMode.SESSION) {
                for ((k, b) in blocks) {
                    blocks[k] = b.copy(voiceAttached = k == request.blockId)
                }
            }
        }
        _events.tryEmit(TransportEvent.Snapshot(synchronized(lock) { buildSnapshotLocked() }))
        return Result.success(
            VoiceAttachResponse(
                ok = true,
                status = BosunAttachStatus.STARTED,
                mode = request.mode,
                blockId = request.blockId,
                sessionId = request.sessionId,
                message = "Attached in offline demo simulator.",
            ),
        )
    }

    override suspend fun stopAgentVoice(
        blockId: String?,
        confirmed: Boolean,
    ): Result<VoiceStopAgentResponse> {
        if (!confirmed) {
            return Result.failure(
                RexApiException(409, "confirm_required", "Confirm before sending guarded Esc."),
            )
        }
        if (blockId != null) {
            sendKey(blockId, NamedKey.ESCAPE)
        }
        return Result.success(
            VoiceStopAgentResponse(
                ok = true,
                blockId = blockId,
                action = "guarded_esc",
                message = "Sent guarded Esc (demo).",
            ),
        )
    }

    /**
     * Fakes a short upload with stepped progress; no bytes are read and nothing leaves the phone.
     */
    override suspend fun uploadBlockFile(
        blockId: String,
        source: UploadSource,
        onProgress: (bytesSent: Long) -> Unit,
    ): Result<BlockFileUploadResponse> {
        if (exceedsUploadLimit(source.sizeBytes)) {
            return Result.failure(UploadTooLargeException(source.sizeBytes ?: 0L))
        }

        val total = source.sizeBytes?.takeIf { it > 0L } ?: DEMO_UNKNOWN_UPLOAD_BYTES
        for (step in 1..DEMO_UPLOAD_STEPS) {
            delay(DEMO_UPLOAD_STEP_MS)
            onProgress(total * step / DEMO_UPLOAD_STEPS)
        }

        val safeName = source.name.replace('/', '_').ifBlank { "file" }
        return Result.success(
            BlockFileUploadResponse(
                ok = true,
                blockId = blockId,
                name = safeName,
                bytes = total,
                path = "/demo/files/$safeName",
            ),
        )
    }

    private fun emitTerminalBytes(blockId: String, text: String) {
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        for ((sid, bid) in activeStreams) {
            if (bid == blockId) {
                emitTerminal(TerminalStreamEvent.Data(blockId, sid, bytes))
            }
        }
    }

    companion object {
        private const val DEMO_UPLOAD_STEPS = 6
        private const val DEMO_UPLOAD_STEP_MS = 140L
        private const val DEMO_UNKNOWN_UPLOAD_BYTES = 256L * 1024L

        fun fromAssets(assets: AssetManager): DemoOfflineTransport =
            DemoOfflineTransport(
                stateJson = assets.open("demo-state.json").bufferedReader().use { it.readText() },
                transcriptsJson =
                    assets.open("demo-transcripts.json").bufferedReader().use { it.readText() },
                screensJson =
                    assets.open("demo-screens.json").bufferedReader().use { it.readText() },
                diffsJson = assets.open("demo-diffs.json").bufferedReader().use { it.readText() },
                actionsJson =
                    assets.open("demo-actions.json").bufferedReader().use { it.readText() },
            )
    }
}
