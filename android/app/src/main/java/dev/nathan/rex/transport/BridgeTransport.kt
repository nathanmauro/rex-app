package dev.nathan.rex.transport

import dev.nathan.rex.BuildConfig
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
import dev.nathan.rex.model.HostUrls
import dev.nathan.rex.model.KeyResponse
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.MetaPatchResponse
import dev.nathan.rex.model.OwnResponse
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptAnswerResponse
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.ResizeResponse
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RexJson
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
import java.io.IOException
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString

/**
 * Primary dual-transport client talking to `rex-bridge` (`rex-bridge.v1` camelCase REST + `WS /ws`
 * multiplexed text control & binary `[0x01][streamId:u8][utf8/vt]` frames).
 */
class BridgeTransport(
    rawBaseUrl: String,
    private val httpClient: OkHttpClient = defaultOkHttpClient(),
) : RexTransport {
    private data class TerminalSub(
        val blockId: String,
        val streamId: Int,
        val fit: Boolean,
        val cols: Int?,
        val rows: Int?,
        val replayLines: Int,
        val history: Int?,
        val reset: Boolean,
    )

    private val baseUrl: String = rawBaseUrl.trim().trimEnd('/')
    private val hostLabel: String = HostUrls.shortLabel(baseUrl) ?: "No bridge URL"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    // Shares the connection pool; a 64 MiB phone upload needs far more than the 15 s write budget.
    private val uploadClient: OkHttpClient by lazy {
        httpClient
            .newBuilder()
            .writeTimeout(UPLOAD_WRITE_TIMEOUT_S, TimeUnit.SECONDS)
            .readTimeout(UPLOAD_READ_TIMEOUT_S, TimeUnit.SECONDS)
            .build()
    }

    override val mode: TransportMode = TransportMode.BRIDGE
    override val supportsTranscripts: Boolean = true
    override val supportsGitDiff: Boolean = true
    override val supportsTranscriptSearch: Boolean = true
    override val supportsServerPrompts: Boolean = true
    override val supportsVoiceProxy: Boolean = true

    private val _connectionStatus =
        MutableStateFlow(
            ConnectionStatus(
                phase = ConnectionPhase.DISCONNECTED,
                mode = TransportMode.BRIDGE,
                hostName = hostLabel,
                urlMissing = baseUrl.isBlank(),
            ),
        )
    override val connectionStatus: StateFlow<ConnectionStatus> = _connectionStatus.asStateFlow()

    private val _events = MutableSharedFlow<TransportEvent>(extraBufferCapacity = 128)
    override val events: SharedFlow<TransportEvent> = _events.asSharedFlow()

    private val _terminalEvents = MutableSharedFlow<TerminalStreamEvent>(extraBufferCapacity = 256)
    override val terminalEvents: SharedFlow<TerminalStreamEvent> = _terminalEvents.asSharedFlow()

    private val terminalSubsByStream = ConcurrentHashMap<Int, TerminalSub>()
    private val terminalSinks = TerminalSinkRegistry()
    private val transcriptSubs = ConcurrentHashMap.newKeySet<String>()
    @Volatile private var voiceSubscribed = false

    private val socketLock = Any()
    private val socketGen = AtomicLong(0L)
    @Volatile private var started = false
    @Volatile private var activeSocket: WebSocket? = null
    @Volatile private var lastRevision: Long? = null
    @Volatile private var lastInboundMs = 0L
    @Volatile private var awaitingPongSinceMs = 0L
    @Volatile private var pendingPingTs = 0L
    @Volatile private var wakeDeadlineArmed = false
    @Volatile private var consecutiveFailures = 0

    private var reconnectJob: Job? = null
    private var keepaliveJob: Job? = null

    override fun start() {
        if (started) {
            return
        }
        started = true
        consecutiveFailures = 0
        connectWebSocket()
    }

    override fun stop() {
        started = false
        reconnectJob?.cancel()
        reconnectJob = null
        keepaliveJob?.cancel()
        keepaliveJob = null
        val prev =
            synchronized(socketLock) {
                socketGen.incrementAndGet()
                activeSocket.also { activeSocket = null }
            }
        prev?.close(1000, "client stop")
        _connectionStatus.update {
            it.copy(phase = ConnectionPhase.DISCONNECTED, banner = ConnectionBanner.NONE)
        }
        scope.cancel()
    }

    override fun onAppForeground() {
        if (!started) {
            return
        }
        val socket = activeSocket
        if (socket != null && _connectionStatus.value.phase == ConnectionPhase.CONNECTED) {
            // Arm shorter 2.5 s wake pong check without ever claiming voice or sending drafts.
            wakeDeadlineArmed = true
            sendPing(socket)
        } else if (reconnectJob?.isActive != true && activeSocket == null) {
            connectWebSocket()
        }
    }

    private fun wsUrl(): String {
        val wsBase =
            when {
                baseUrl.startsWith("https://", ignoreCase = true) -> "wss://" + baseUrl.substring(8)
                baseUrl.startsWith("http://", ignoreCase = true) -> "ws://" + baseUrl.substring(7)
                else -> "wss://$baseUrl"
            }
        return "$wsBase/ws"
    }

    private fun connectWebSocket() {
        // OkHttp throws on a blank URL; stay idle and let the UI ask for one (urlMissing).
        if (baseUrl.isBlank()) {
            return
        }

        val prev =
            synchronized(socketLock) {
                if (!started) {
                    return
                }
                reconnectJob?.cancel()
                keepaliveJob?.cancel()
                val gen = socketGen.incrementAndGet()
                val old = activeSocket
                activeSocket = null

                val initialPhase =
                    if (consecutiveFailures == 0) ConnectionPhase.CONNECTING
                    else ConnectionPhase.RECONNECTING
                _connectionStatus.update { it.copy(phase = initialPhase) }

                val request = Request.Builder().url(wsUrl()).build()
                val socket =
                    httpClient.newWebSocket(
                        request,
                        object : WebSocketListener() {
                            override fun onOpen(webSocket: WebSocket, response: Response) {
                                if (gen != socketGen.get()) {
                                    webSocket.close(1000, "superseded")
                                    return
                                }
                                lastInboundMs = System.currentTimeMillis()
                                awaitingPongSinceMs = 0L
                                sendHello(webSocket)
                                startKeepaliveLoop(webSocket)
                            }

                            override fun onMessage(webSocket: WebSocket, text: String) {
                                if (gen != socketGen.get()) return
                                markInbound()
                                handleTextFrame(webSocket, text)
                            }

                            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                                if (gen != socketGen.get()) return
                                markInbound()
                                handleBinaryFrame(bytes)
                            }

                            override fun onClosing(
                                webSocket: WebSocket,
                                code: Int,
                                reason: String,
                            ) {
                                webSocket.close(code, reason)
                            }

                            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                                if (gen != socketGen.get()) return
                                onSocketDropped(reason.ifBlank { "closed ($code)" })
                            }

                            override fun onFailure(
                                webSocket: WebSocket,
                                t: Throwable,
                                response: Response?,
                            ) {
                                if (gen != socketGen.get()) return
                                val httpCode = response?.code
                                if (httpCode == 403) {
                                    handleAuthDenied("Tailscale authentication rejected (403).")
                                } else {
                                    onSocketDropped(t.message ?: "connection failed")
                                }
                            }
                        },
                    )
                if (gen == socketGen.get()) {
                    activeSocket = socket
                } else {
                    socket.close(1000, "superseded")
                }
                old
            }
        prev?.cancel()
    }

    private fun markInbound() {
        lastInboundMs = System.currentTimeMillis()
        awaitingPongSinceMs = 0L
    }

    private fun sendHello(socket: WebSocket) {
        val payload = buildJsonObject {
            put("t", "hello")
            put("clientName", "rex-android")
            put("clientVersion", BuildConfig.VERSION_NAME)
            put("platform", "android")
            lastRevision?.let { put("lastRevision", it) }
        }
        socket.send(payload.toString())
    }

    private fun sendPing(socket: WebSocket) {
        val now = System.currentTimeMillis()
        pendingPingTs = now
        awaitingPongSinceMs = now
        val payload = buildJsonObject {
            put("t", "ping")
            put("ts", now)
        }
        socket.send(payload.toString())
    }

    private fun startKeepaliveLoop(socket: WebSocket) {
        keepaliveJob?.cancel()
        keepaliveJob = scope.launch {
            val pollStepMs = 1_000L
            while (isActive && socket === activeSocket && started) {
                val expectedAt = System.currentTimeMillis() + pollStepMs
                delay(pollStepMs)
                val now = System.currentTimeMillis()

                // Frozen-timer guard: if wall clock jumped > 2 s past scheduled wake (Doze /
                // lock), fire an immediate ping instead of falsely marking the link dead.
                if (KeepalivePolicy.isTimerFrozen(expectedAt, now)) {
                    wakeDeadlineArmed = true
                    sendPing(socket)
                    continue
                }

                val pendingSince = awaitingPongSinceMs
                if (pendingSince > 0L) {
                    val deadline =
                        if (wakeDeadlineArmed) {
                            KeepalivePolicy.PONG_TIMEOUT_WAKE_MS
                        } else {
                            KeepalivePolicy.PONG_TIMEOUT_MS
                        }
                    if (now - pendingSince >= deadline) {
                        wakeDeadlineArmed = false
                        socket.cancel()
                        onSocketDropped("pong timeout (${deadline}ms)")
                        return@launch
                    }
                } else if (now - lastInboundMs >= KeepalivePolicy.SILENCE_PING_MS) {
                    wakeDeadlineArmed = false
                    sendPing(socket)
                }
            }
        }
    }

    private fun resubscribeActiveStreams(socket: WebSocket) {
        for (sub in terminalSubsByStream.values) {
            sendSubscribeTerminal(socket, sub)
        }
        for (blockId in transcriptSubs) {
            socket.send(
                buildJsonObject {
                    put("t", "subscribe_transcript")
                    put("blockId", blockId)
                }
                    .toString(),
            )
        }
        if (voiceSubscribed) {
            socket.send(buildJsonObject { put("t", "subscribe_voice") }.toString())
        }
    }

    private fun handleBinaryFrame(bytes: ByteString) {
        val raw = bytes.toByteArray()
        if (raw.size < 2) {
            return
        }
        if (raw[0] != KeepalivePolicy.BINARY_KIND_TERMINAL) {
            return
        }
        val streamId = raw[1].toInt() and 0xFF
        if (!terminalSubsByStream.containsKey(streamId)) {
            return
        }
        // Direct, ordered, lossless hand-off to the stream's VtSession (no bounded SharedFlow).
        terminalSinks.dispatchBytes(streamId, raw, 2, raw.size - 2)
    }

    private fun emitTerminal(event: TerminalStreamEvent) {
        terminalSinks.dispatch(event)
        _terminalEvents.tryEmit(event)
    }

    private fun handleTextFrame(socket: WebSocket?, text: String) {
        val obj = runCatching { RexJson.parseToJsonElement(text).jsonObject }.getOrNull() ?: return
        val type = obj["t"]?.jsonPrimitive?.content ?: return

        when (type) {
            "welcome" -> {
                consecutiveFailures = 0
                wakeDeadlineArmed = false
                _connectionStatus.update {
                    it.copy(
                        phase = ConnectionPhase.CONNECTED,
                        serverMode = obj["mode"]?.jsonPrimitive?.content ?: it.serverMode,
                        hostName = obj["hostName"]?.jsonPrimitive?.content ?: it.hostName,
                        rexConnected = obj["rexConnected"]?.jsonPrimitive?.booleanOrNull ?: true,
                        rexApiRevision =
                            obj["rexApiRevision"]?.jsonPrimitive?.intOrNull ?: it.rexApiRevision,
                        consecutiveFailures = 0,
                        banner = ConnectionBanner.NONE,
                        detail = null,
                        herdrConnected =
                            obj["herdrConnected"]?.jsonPrimitive?.booleanOrNull
                                ?: it.herdrConnected,
                        herdrVersion =
                            obj["herdrVersion"]?.jsonPrimitive?.contentOrNull ?: it.herdrVersion,
                        historyTiers =
                            it.historyTiers || hasCapability(obj, HISTORY_TIERS_CAPABILITY),
                        blockFiles = it.blockFiles || hasCapability(obj, BLOCK_FILES_CAPABILITY),
                    )
                }
                resubscribeActiveStreams(socket ?: return)
                sendPing(socket)
                // Health is where `block-files` is advertised; re-read it each connect so a
                // bridge upgraded in place lights up the attach button without an app restart.
                scope.launch { checkHealth() }
            }

            "pong" -> {
                val echoedTs = obj["ts"]?.jsonPrimitive?.longOrNull ?: pendingPingTs
                val rtt = (System.currentTimeMillis() - echoedTs).coerceAtLeast(0L)
                wakeDeadlineArmed = false
                awaitingPongSinceMs = 0L
                _connectionStatus.update { it.copy(rttMs = rtt) }
            }

            "snapshot" -> {
                val stateElem = obj["state"] ?: return
                val snapshot =
                    runCatching { RexJson.decodeFromJsonElement<StateSnapshot>(stateElem) }
                        .getOrNull() ?: return
                lastRevision = snapshot.revision
                val normalized =
                    snapshot.copy(
                        blocks = PulseRules.sortCanonical(snapshot.blocks),
                        attentionCount = PulseRules.attentionCount(snapshot.blocks),
                        counts = PulseRules.computeCounts(snapshot.blocks),
                    )
                _connectionStatus.update {
                    it.copy(
                        hostName = normalized.host.hostName.ifBlank { it.hostName },
                        serverMode = normalized.mode,
                        rexConnected = normalized.host.rexConnected,
                        rexApiRevision = normalized.host.rexApiRevision,
                        rexServerVersion = normalized.host.rexServerVersion,
                    )
                }
                _events.tryEmit(TransportEvent.Snapshot(normalized))
            }

            "block_upsert" -> {
                val rev = obj["revision"]?.jsonPrimitive?.longOrNull ?: 0L
                val block =
                    obj["block"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<BlockSummary>(it) }.getOrNull()
                    } ?: return
                val counts =
                    obj["counts"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<StateCounts>(it) }.getOrNull()
                    } ?: StateCounts()
                val attention = obj["attentionCount"]?.jsonPrimitive?.intOrNull ?: 0
                lastRevision = rev
                _events.tryEmit(TransportEvent.BlockUpsert(rev, block, attention, counts))
            }

            "block_removed" -> {
                val rev = obj["revision"]?.jsonPrimitive?.longOrNull ?: 0L
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val sessionId = obj["sessionId"]?.jsonPrimitive?.content.orEmpty()
                val windowId = obj["windowId"]?.jsonPrimitive?.content.orEmpty()
                val attention = obj["attentionCount"]?.jsonPrimitive?.intOrNull ?: 0
                val counts =
                    obj["counts"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<StateCounts>(it) }.getOrNull()
                    } ?: StateCounts()
                lastRevision = rev
                _events.tryEmit(
                    TransportEvent.BlockRemoved(
                        rev,
                        blockId,
                        sessionId,
                        windowId,
                        attention,
                        counts,
                    ),
                )
            }

            "sessions_changed" -> {
                val rev = obj["revision"]?.jsonPrimitive?.longOrNull ?: 0L
                val sessionsElem = obj["sessions"] as? JsonArray ?: return
                val sessions =
                    runCatching { RexJson.decodeFromJsonElement<List<SessionGroup>>(sessionsElem) }
                        .getOrNull() ?: return
                lastRevision = rev
                _events.tryEmit(TransportEvent.SessionsChanged(rev, sessions))
            }

            "meta_updated" -> {
                val rev = obj["revision"]?.jsonPrimitive?.longOrNull ?: 0L
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val meta =
                    obj["meta"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<BlockMeta>(it) }.getOrNull()
                    } ?: return
                lastRevision = rev
                _events.tryEmit(TransportEvent.MetaUpdated(rev, blockId, meta))
            }

            "terminal_ready" -> {
                val ready = decodeTerminalReady(obj) ?: return
                emitTerminal(ready)
            }

            "terminal_meta" -> {
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val streamId = obj["streamId"]?.jsonPrimitive?.intOrNull ?: return
                val exitedObj = runCatching { obj["exited"]?.jsonObject }.getOrNull()
                emitTerminal(
                    TerminalStreamEvent.Meta(
                        blockId = blockId,
                        streamId = streamId,
                        cols = obj["cols"]?.jsonPrimitive?.intOrNull,
                        rows = obj["rows"]?.jsonPrimitive?.intOrNull,
                        mode2004 = obj["mode2004"]?.jsonPrimitive?.booleanOrNull,
                        altScreen = obj["altScreen"]?.jsonPrimitive?.booleanOrNull,
                        ownerClientId =
                            obj["ownerClientId"]?.jsonPrimitive?.content?.takeIf { it != "null" },
                        exitCode = exitedObj?.get("code")?.jsonPrimitive?.intOrNull,
                    ),
                )
            }

            "terminal_error" -> {
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val streamId = obj["streamId"]?.jsonPrimitive?.intOrNull ?: return
                val err = obj["error"]?.jsonPrimitive?.content ?: "Terminal stream error."
                emitTerminal(TerminalStreamEvent.Error(blockId, streamId, err))
            }

            "transcript_append" -> {
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val turnsElem = obj["turns"] as? JsonArray ?: return
                val turns =
                    runCatching { RexJson.decodeFromJsonElement<List<TranscriptTurn>>(turnsElem) }
                        .getOrNull() ?: return
                _events.tryEmit(TransportEvent.TranscriptAppend(blockId, turns))
            }

            "transcript_update" -> {
                val blockId = obj["blockId"]?.jsonPrimitive?.content ?: return
                val turn =
                    obj["turn"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<TranscriptTurn>(it) }
                            .getOrNull()
                    } ?: return
                _events.tryEmit(TransportEvent.TranscriptUpdate(blockId, turn))
            }

            "voice_place" -> {
                val voice =
                    obj["voice"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<VoicePlaceState>(it) }
                            .getOrNull()
                    } ?: return
                _events.tryEmit(TransportEvent.VoicePlaceUpdated(voice))
            }

            "voice_caption" -> {
                val segment =
                    obj["segment"]?.let {
                        runCatching { RexJson.decodeFromJsonElement<VoiceCaptionSegment>(it) }
                            .getOrNull()
                    } ?: return
                _events.tryEmit(TransportEvent.VoiceCaptionReceived(segment))
            }

            "voice_warning" -> {
                _events.tryEmit(
                    TransportEvent.VoiceWarning(
                        code = obj["code"]?.jsonPrimitive?.content.orEmpty(),
                        blockId = obj["blockId"]?.jsonPrimitive?.content?.takeIf { it != "null" },
                        message = obj["message"]?.jsonPrimitive?.content.orEmpty(),
                        at = obj["at"]?.jsonPrimitive?.content.orEmpty(),
                    ),
                )
            }

            "search_hit" -> {
                val searchId = obj["searchId"]?.jsonPrimitive?.content ?: return
                val kind = obj["kind"]?.jsonPrimitive?.content ?: return
                val hitElem = obj["hit"] ?: return
                if (kind == "roster") {
                    runCatching { RexJson.decodeFromJsonElement<RosterSearchHit>(hitElem) }
                        .getOrNull()
                        ?.let { _events.tryEmit(TransportEvent.SearchRosterHit(searchId, it)) }
                } else if (kind == "transcript") {
                    runCatching { RexJson.decodeFromJsonElement<TranscriptSearchHit>(hitElem) }
                        .getOrNull()
                        ?.let { _events.tryEmit(TransportEvent.SearchTranscriptHit(searchId, it)) }
                }
            }

            "search_done" -> {
                val searchId = obj["searchId"]?.jsonPrimitive?.content ?: return
                _events.tryEmit(
                    TransportEvent.SearchDone(
                        searchId = searchId,
                        capped = obj["capped"]?.jsonPrimitive?.booleanOrNull ?: false,
                        elapsedMs = obj["elapsedMs"]?.jsonPrimitive?.longOrNull ?: 0L,
                        totalHits = obj["totalHits"]?.jsonPrimitive?.intOrNull ?: 0,
                    ),
                )
            }

            "error" -> {
                _events.tryEmit(
                    TransportEvent.ProtocolError(
                        code = obj["code"]?.jsonPrimitive?.content ?: "error",
                        message = obj["message"]?.jsonPrimitive?.content ?: "Protocol error",
                        refType = obj["refType"]?.jsonPrimitive?.content?.takeIf { it != "null" },
                    ),
                )
            }
        }
    }

    private fun handleAuthDenied(message: String) {
        keepaliveJob?.cancel()
        activeSocket = null
        consecutiveFailures++
        _connectionStatus.update {
            it.copy(
                phase = ConnectionPhase.AUTH_ERROR,
                consecutiveFailures = consecutiveFailures,
                banner = ConnectionBanner.AUTH_DENIED,
                detail = message,
                rttMs = null,
            )
        }
        // Slow retry after 403 so we never spin fast against Tailscale auth rejection.
        scheduleReconnect(KeepalivePolicy.BACKOFF_MAX_MS)
    }

    private fun onSocketDropped(reason: String) {
        keepaliveJob?.cancel()
        activeSocket = null
        if (!started) {
            return
        }
        consecutiveFailures++
        val fails = consecutiveFailures
        val backoff = KeepalivePolicy.nextBackoffMs(fails - 1)

        _connectionStatus.update {
            it.copy(
                phase =
                    if (fails >= KeepalivePolicy.HEALTH_PROBE_AFTER_FAILS) {
                        ConnectionPhase.UNREACHABLE
                    } else {
                        ConnectionPhase.RECONNECTING
                    },
                consecutiveFailures = fails,
                banner =
                    if (fails >= KeepalivePolicy.HEALTH_PROBE_AFTER_FAILS) {
                        ConnectionBanner.UNREACHABLE
                    } else {
                        ConnectionBanner.RECONNECTING
                    },
                detail = reason,
                rttMs = null,
            )
        }

        if (fails >= KeepalivePolicy.HEALTH_PROBE_AFTER_FAILS) {
            scope.launch { probeHealthAfterFailures() }
        }
        scheduleReconnect(backoff)
    }

    private suspend fun probeHealthAfterFailures() {
        val probe = checkHealth()
        probe.onFailure { err ->
            val apiErr = err as? RexApiException
            if (apiErr?.httpStatus == 403) {
                _connectionStatus.update {
                    it.copy(
                        phase = ConnectionPhase.AUTH_ERROR,
                        banner = ConnectionBanner.AUTH_DENIED,
                        detail = apiErr.message.ifBlank { "Tailscale identity denied (403)." },
                    )
                }
            } else {
                _connectionStatus.update {
                    it.copy(
                        phase = ConnectionPhase.UNREACHABLE,
                        banner = ConnectionBanner.UNREACHABLE,
                        detail = err.message ?: "Host unreachable. Check Tailscale VPN.",
                    )
                }
            }
        }
    }

    private fun scheduleReconnect(delayMs: Long) {
        if (!started) return
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            delay(delayMs)
            if (started) {
                connectWebSocket()
            }
        }
    }

    private fun sendSubscribeTerminal(socket: WebSocket, sub: TerminalSub) {
        val frame = buildJsonObject {
            put("t", "subscribe_terminal")
            put("blockId", sub.blockId)
            put("streamId", sub.streamId)
            put("mode", if (sub.fit) "fit" else "watch")
            sub.cols?.let { put("cols", it) }
            sub.rows?.let { put("rows", it) }
            // Older bridges only read `replayLines`; tiered bridges read `history` too.
            put("replayLines", sub.replayLines)
            sub.history?.let { put("history", it) }
            if (sub.reset) {
                put("reset", true)
            }
        }
        socket.send(frame.toString())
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
        val tiered = history != null && _connectionStatus.value.historyTiers
        val sub =
            TerminalSub(
                blockId = blockId,
                streamId = streamId,
                fit = fit,
                cols = cols,
                rows = rows,
                replayLines = if (tiered) history!! else replayLines,
                history = history,
                reset = reset,
            )
        // Register the sink BEFORE the subscribe frame so no seed byte can race past it.
        sink?.let { terminalSinks.register(streamId, it) }
        terminalSubsByStream[streamId] = sub
        activeSocket?.let { sendSubscribeTerminal(it, sub) }
        if (reset) {
            // A WS reconnect must replay a normal subscribe, not another forced reseed.
            terminalSubsByStream[streamId] = sub.copy(reset = false)
        }
    }

    override fun unsubscribeTerminal(blockId: String, streamId: Int) {
        terminalSubsByStream.remove(streamId)
        terminalSinks.unregister(streamId)
        activeSocket?.send(
            buildJsonObject {
                put("t", "unsubscribe_terminal")
                put("blockId", blockId)
                put("streamId", streamId)
            }
                .toString(),
        )
    }

    /** Feeds a WS text frame without a socket (JVM tests of the decode path). */
    internal fun ingestTextFrame(text: String) {
        handleTextFrame(null, text)
    }

    /** Feeds a WS binary frame without a socket (JVM tests of the VT byte path). */
    internal fun ingestBinaryFrame(bytes: ByteArray) {
        handleBinaryFrame(bytes.toByteString())
    }

    override fun subscribeTranscript(blockId: String) {
        transcriptSubs.add(blockId)
        activeSocket?.send(
            buildJsonObject {
                put("t", "subscribe_transcript")
                put("blockId", blockId)
            }
                .toString(),
        )
    }

    override fun unsubscribeTranscript(blockId: String) {
        transcriptSubs.remove(blockId)
        activeSocket?.send(
            buildJsonObject {
                put("t", "unsubscribe_transcript")
                put("blockId", blockId)
            }
                .toString(),
        )
    }

    override fun subscribeVoice() {
        voiceSubscribed = true
        activeSocket?.send(buildJsonObject { put("t", "subscribe_voice") }.toString())
    }

    override fun unsubscribeVoice() {
        voiceSubscribed = false
        activeSocket?.send(buildJsonObject { put("t", "unsubscribe_voice") }.toString())
    }

    // REST calls (`camelCase`, full percent-encoded UUIDv7 IDs).

    override suspend fun checkHealth(): Result<HealthResponse> =
        getJson<HealthResponse>("/api/health").onSuccess { h ->
            _connectionStatus.update {
                it.copy(
                    hostName = h.hostName.ifBlank { it.hostName },
                    serverMode = h.mode,
                    rexConnected = h.rexConnected,
                    rexApiRevision = h.rexApiRevision,
                    rexServerVersion = h.rexServerVersion,
                    bosunAvailable = h.bosunAvailable,
                    sttAvailable = h.sttAvailable,
                    herdrConnected = h.herdrConnected ?: it.herdrConnected,
                    herdrVersion = h.herdrVersion ?: it.herdrVersion,
                    historyTiers = it.historyTiers || HISTORY_TIERS_CAPABILITY in h.capabilities,
                    blockFiles = BLOCK_FILES_CAPABILITY in h.capabilities,
                )
            }
        }

    override suspend fun fetchState(): Result<StateSnapshot> =
        getJson<StateSnapshot>("/api/state").map { snap ->
            snap.copy(
                blocks = PulseRules.sortCanonical(snap.blocks),
                attentionCount = PulseRules.attentionCount(snap.blocks),
                counts = PulseRules.computeCounts(snap.blocks),
            )
        }

    override suspend fun fetchBlockDetail(blockId: String): Result<BlockDetailResponse> =
        getJson("/api/blocks/${encodePath(blockId)}")

    override suspend fun patchMeta(
        blockId: String,
        patch: MetaPatchRequest,
    ): Result<MetaPatchResponse> {
        val body = buildJsonObject {
            patch.pinned?.let { put("pinned", it) }
            patch.muted?.let { put("muted", it) }
            patch.unread?.let { put("unread", it) }
        }
            .toString()
        return requestJson("PATCH", "/api/blocks/${encodePath(blockId)}/meta", body)
    }

    override suspend fun fetchTranscript(
        blockId: String,
        before: String?,
        limit: Int,
    ): Result<TranscriptResponse> {
        val query = buildString {
            append("?limit=").append(limit.coerceIn(1, 100))
            if (!before.isNullOrBlank()) {
                append("&before=").append(encodeQuery(before))
            }
        }
        return getJson("/api/blocks/${encodePath(blockId)}/transcript$query")
    }

    override suspend fun fetchScreen(
        blockId: String,
        format: String,
        lines: Int,
        unwrap: Boolean,
    ): Result<ScreenResponse> =
        getJson(
            "/api/blocks/${encodePath(blockId)}/screen?format=${encodeQuery(format)}&lines=$lines&unwrap=$unwrap",
        )

    override suspend fun sendMessage(
        blockId: String,
        request: SendRequest,
    ): Result<SendResponse> =
        requestJson(
            "POST",
            "/api/blocks/${encodePath(blockId)}/send",
            RexJson.encodeToString(request),
        )

    override suspend fun sendKey(
        blockId: String,
        key: NamedKey,
        idempotencyKey: String?,
    ): Result<KeyResponse> {
        val body = buildJsonObject {
            put("key", key.wire)
            idempotencyKey?.let { put("idempotencyKey", it) }
        }
            .toString()
        return requestJson("POST", "/api/blocks/${encodePath(blockId)}/key", body)
    }

    override suspend fun sendRawTerminalInput(blockId: String, data: String): Result<Unit> {
        val socket = activeSocket
        return if (socket != null) {
            val sent =
                socket.send(
                    buildJsonObject {
                        put("t", "terminal_input_raw")
                        put("blockId", blockId)
                        put("data", data)
                    }
                        .toString(),
                )
            if (sent) Result.success(Unit)
            else Result.failure(IllegalStateException("Socket closed"))
        } else {
            Result.failure(IllegalStateException("Not connected"))
        }
    }

    override suspend fun answerPrompt(
        blockId: String,
        request: PromptAnswerRequest,
    ): Result<PromptAnswerResponse> =
        requestJson(
            "POST",
            "/api/blocks/${encodePath(blockId)}/prompt/answer",
            RexJson.encodeToString(request),
        )

    override suspend fun ownBlock(
        blockId: String,
        take: Boolean,
        cols: Int?,
        rows: Int?,
    ): Result<OwnResponse> {
        val body = buildJsonObject {
            put("mode", if (take) "take" else "release")
            cols?.let { put("cols", it) }
            rows?.let { put("rows", it) }
        }
            .toString()
        return requestJson("POST", "/api/blocks/${encodePath(blockId)}/own", body)
    }

    override suspend fun resizeBlock(
        blockId: String,
        cols: Int,
        rows: Int,
    ): Result<ResizeResponse> {
        val body = buildJsonObject {
            put("cols", cols)
            put("rows", rows)
        }
            .toString()
        return requestJson("POST", "/api/blocks/${encodePath(blockId)}/resize", body)
    }

    override suspend fun fetchDiff(blockId: String): Result<DiffResponse> =
        getJson("/api/blocks/${encodePath(blockId)}/diff")

    override suspend fun focusMac(blockId: String): Result<FocusMacResponse> =
        requestJson("POST", "/api/blocks/${encodePath(blockId)}/focus-mac", "{}")

    override suspend fun fetchActions(query: String): Result<ActionsResponse> {
        val suffix = if (query.isBlank()) "" else "?q=${encodeQuery(query)}"
        return getJson("/api/actions$suffix")
    }

    override suspend fun performAction(
        action: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Boolean,
    ): Result<ActionPerformResponse> {
        val body = buildJsonObject {
            put("action", action)
            sessionId?.let { put("sessionId", it) }
            windowId?.let { put("windowId", it) }
            blockId?.let { put("blockId", it) }
            if (confirmed) put("confirmed", true)
        }
            .toString()
        return requestJson("POST", "/api/actions/perform", body)
    }

    override suspend fun createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind?,
        backend: String?,
    ): Result<CreateBlockResponse> {
        val body = buildJsonObject {
            label?.takeIf { it.isNotBlank() }?.let { put("label", it) }
            cwd?.takeIf { it.isNotBlank() }?.let { put("cwd", it) }
            preset?.let { put("preset", it.wire) }
            backend?.takeIf { it.isNotBlank() }?.let { put("backend", it) }
        }
            .toString()
        return requestJson("POST", "/api/sessions", body)
    }

    override suspend fun createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> {
        val body = buildJsonObject {
            label?.takeIf { it.isNotBlank() }?.let { put("label", it) }
            cwd?.takeIf { it.isNotBlank() }?.let { put("cwd", it) }
            preset?.let { put("preset", it.wire) }
        }
            .toString()
        return requestJson("POST", "/api/sessions/${encodePath(sessionId)}/windows", body)
    }

    override suspend fun splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> {
        val body = buildJsonObject {
            put("direction", direction)
            cwd?.takeIf { it.isNotBlank() }?.let { put("cwd", it) }
            preset?.let { put("preset", it.wire) }
        }
            .toString()
        return requestJson("POST", "/api/blocks/${encodePath(blockId)}/split", body)
    }

    override suspend fun closeBlock(
        blockId: String,
        confirmed: Boolean,
    ): Result<ClosePaneResponse> {
        val body = buildJsonObject { put("confirmed", confirmed) }.toString()
        return requestJson("POST", "/api/blocks/${encodePath(blockId)}/close", body)
    }

    override suspend fun search(
        query: String,
        scope: SearchScope,
        limit: Int,
    ): Result<SearchResponse> =
        getJson(
            "/api/search?q=${encodeQuery(query)}&scope=${scope.wire}&limit=${limit.coerceIn(1, 200)}",
        )

    override suspend fun fetchVoicePlace(): Result<VoicePlaceState> = getJson("/api/voice/place")

    override suspend fun fetchVoiceToken(
        device: String,
        kind: String,
    ): Result<VoiceTokenResponse> =
        getJson("/api/voice/token?device=${encodeQuery(device)}&kind=${encodeQuery(kind)}")

    override suspend fun claimVoice(): Result<VoiceClaimResponse> =
        requestJson("POST", "/api/voice/claim", "{}")

    override suspend fun attachVoice(request: VoiceAttachRequest): Result<VoiceAttachResponse> =
        requestJson("POST", "/api/voice/attach", RexJson.encodeToString(request))

    override suspend fun stopAgentVoice(
        blockId: String?,
        confirmed: Boolean,
    ): Result<VoiceStopAgentResponse> {
        val body = buildJsonObject {
            blockId?.let { put("blockId", it) }
            put("confirmed", confirmed)
        }
            .toString()
        return requestJson("POST", "/api/voice/stop-agent", body)
    }

    override suspend fun uploadBlockFile(
        blockId: String,
        source: UploadSource,
        onProgress: (bytesSent: Long) -> Unit,
    ): Result<BlockFileUploadResponse> {
        if (exceedsUploadLimit(source.sizeBytes)) {
            return Result.failure(UploadTooLargeException(source.sizeBytes ?: 0L))
        }

        val request = buildBlockFileRequest(baseUrl, blockId, source, onProgress)
        return try {
            Result.success(executeUpload(request))
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            Result.failure(t)
        }
    }

    /** Enqueued (not `execute`d) so cancelling the coroutine cancels the socket write too. */
    private suspend fun executeUpload(request: Request): BlockFileUploadResponse =
        suspendCancellableCoroutine { cont ->
            val call = uploadClient.newCall(request)
            cont.invokeOnCancellation { call.cancel() }

            call.enqueue(
                object : Callback {
                    override fun onFailure(call: Call, e: IOException) {
                        cont.resumeWithException(e)
                    }

                    override fun onResponse(call: Call, response: Response) {
                        val outcome = runCatching { decodeUploadResponse(response) }
                        cont.resumeWith(outcome)
                    }
                },
            )
        }

    private fun decodeUploadResponse(response: Response): BlockFileUploadResponse =
        response.use { resp ->
            val raw = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                throw bridgeApiError(resp.code, raw)
            }
            decodeBlockFileResponse(raw)
        }

    private suspend inline fun <reified T> getJson(path: String): Result<T> =
        requestJson("GET", path, null)

    private suspend inline fun <reified T> requestJson(
        method: String,
        path: String,
        jsonBody: String?,
    ): Result<T> =
        withContext(Dispatchers.IO) {
            try {
                val builder = Request.Builder().url("$baseUrl$path")
                if (method == "GET") {
                    builder.get()
                } else {
                    val body = (jsonBody ?: "{}").toRequestBody(JSON_MEDIA_TYPE)
                    builder.method(method, body)
                }
                httpClient.newCall(builder.build()).execute().use { resp ->
                    val raw = resp.body?.string().orEmpty()
                    if (!resp.isSuccessful) {
                        return@withContext Result.failure(bridgeApiError(resp.code, raw))
                    }
                    Result.success(RexJson.decodeFromString<T>(raw))
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                Result.failure(t)
            }
        }

    private fun encodePath(segment: String): String = percentEncode(segment)

    private fun encodeQuery(value: String): String =
        URLEncoder.encode(value, StandardCharsets.UTF_8.name())

    companion object {
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()
        const val HISTORY_TIERS_CAPABILITY = "history-tiers"
        const val UPLOAD_WRITE_TIMEOUT_S = 180L
        // Covers the Mac-side copy after the last byte lands.
        const val UPLOAD_READ_TIMEOUT_S = 120L

        private fun hasCapability(obj: JsonObject, capability: String): Boolean {
            val caps = obj["capabilities"] as? JsonArray ?: return false
            return caps.any { (it as? JsonPrimitive)?.contentOrNull == capability }
        }

        /** Pure decode of a `terminal_ready` frame; tolerant of every optional field. */
        fun decodeTerminalReady(obj: JsonObject): TerminalStreamEvent.Ready? {
            val blockId = obj["blockId"]?.jsonPrimitive?.contentOrNull ?: return null
            val streamId = obj["streamId"]?.jsonPrimitive?.intOrNull ?: return null
            return TerminalStreamEvent.Ready(
                blockId = blockId,
                streamId = streamId,
                cols = obj["cols"]?.jsonPrimitive?.intOrNull ?: 120,
                rows = obj["rows"]?.jsonPrimitive?.intOrNull ?: 40,
                mode2004 = obj["mode2004"]?.jsonPrimitive?.booleanOrNull ?: true,
                altScreen = obj["altScreen"]?.jsonPrimitive?.booleanOrNull ?: false,
                ownerClientId = obj["ownerClientId"]?.jsonPrimitive?.contentOrNull,
                snapshotSeq = obj["snapshotSeq"]?.jsonPrimitive?.longOrNull ?: 0L,
                reset = obj["reset"]?.jsonPrimitive?.booleanOrNull ?: true,
                historyLines = obj["historyLines"]?.jsonPrimitive?.intOrNull,
                hasMoreHistory = obj["hasMoreHistory"]?.jsonPrimitive?.booleanOrNull,
            )
        }

        fun defaultOkHttpClient(): OkHttpClient =
            OkHttpClient.Builder()
                .connectTimeout(6, TimeUnit.SECONDS)
                .readTimeout(28, TimeUnit.SECONDS)
                .writeTimeout(15, TimeUnit.SECONDS)
                .retryOnConnectionFailure(true)
                .build()
    }
}
