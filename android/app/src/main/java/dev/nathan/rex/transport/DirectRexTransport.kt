package dev.nathan.rex.transport

import dev.nathan.rex.BuildConfig
import dev.nathan.rex.data.RexPreferences
import dev.nathan.rex.model.ActionPerformResponse
import dev.nathan.rex.model.ActionsResponse
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockDetailResponse
import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.BosunAttachStatus
import dev.nathan.rex.model.ClosePaneResponse
import dev.nathan.rex.model.CreateBlockResponse
import dev.nathan.rex.model.DiffResponse
import dev.nathan.rex.model.FocusMacResponse
import dev.nathan.rex.model.HealthResponse
import dev.nathan.rex.model.HostInfo
import dev.nathan.rex.model.HostUrls
import dev.nathan.rex.model.KeyResponse
import dev.nathan.rex.model.ListeningPort
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.MetaPatchResponse
import dev.nathan.rex.model.OwnResponse
import dev.nathan.rex.model.PaneRect
import dev.nathan.rex.model.ProcessInfo
import dev.nathan.rex.model.ProcessNode
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptAnswerResponse
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.REX_API_REVISION
import dev.nathan.rex.model.ResizeResponse
import dev.nathan.rex.model.RexActionItem
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RexJson
import dev.nathan.rex.model.RosterSearchHit
import dev.nathan.rex.model.ScreenResponse
import dev.nathan.rex.model.SearchResponse
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SendRequest
import dev.nathan.rex.model.SendResponse
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.model.TerminalModes
import dev.nathan.rex.model.TerminalSize
import dev.nathan.rex.model.TranscriptResponse
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.model.VoiceAttachRequest
import dev.nathan.rex.model.VoiceAttachResponse
import dev.nathan.rex.model.VoiceClaimResponse
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.model.VoicePlaceState
import dev.nathan.rex.model.VoiceStopAgentResponse
import dev.nathan.rex.model.VoiceTokenResponse
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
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
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.floatOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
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
 * Zero-bridge fallback client speaking directly to Rex Server's built-in `tsnet` endpoint
 * (`wss://my-mac-rex.example.ts.net/api/control` using `rex.control.v1` snake_case rev 37 and
 * `/api/data` using `rex.data.terminal.v1` binary framing with `GHOSTSNP` skip & APC nonce checks).
 */
class DirectRexTransport(
    rawBaseUrl: String,
    private val bosunDirectUrl: String,
    private val preferences: RexPreferences?,
    private val httpClient: OkHttpClient = defaultDirectClient(),
) : RexTransport {
    private data class RpcResponse(val seq: Long, val payload: JsonObject)

    private class DataStreamState(
        val blockId: String,
        val sessionId: String,
        val streamId: Int,
        val fit: Boolean,
        val cols: Int?,
        val rows: Int?,
        val replayLines: Int,
    ) {
        @Volatile var socket: WebSocket? = null
        @Volatile var reconnectToken: ByteArray? = null
        @Volatile var framer: RexDataStreamFramer? = null
        @Volatile var unsubscribed = false
        @Volatile var welcomed = false
        @Volatile var reconnectJob: Job? = null
        val gen = AtomicLong(0L)
    }

    private val baseUrl: String = rawBaseUrl.trim().trimEnd('/')
    private val bosunBase: String = bosunDirectUrl.trim().trimEnd('/')
    private val hostLabel: String = HostUrls.shortLabel(baseUrl) ?: "No Rex URL"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val rpcCounter = AtomicLong(1L)
    private val pendingRpc = ConcurrentHashMap<String, CompletableDeferred<RpcResponse>>()
    private val dataStreams = ConcurrentHashMap<Int, DataStreamState>()

    private val sessionRevisions = ConcurrentHashMap<String, Long>()
    private val cachedSessions = ConcurrentHashMap<String, SessionGroup>()
    private val cachedBlocks = ConcurrentHashMap<String, BlockSummary>()
    private val cachedDetails = ConcurrentHashMap<String, BlockDetailResponse>()
    private val sentIdempotency = ConcurrentHashMap<String, Pair<String, SendResponse>>()

    private val connectLock = Any()
    private val controlGen = AtomicLong(0L)
    @Volatile private var started = false
    @Volatile private var controlSocket: WebSocket? = null
    @Volatile private var controlWelcomed = false
    @Volatile private var controlReconnectToken: String? = null
    @Volatile private var selfClientId: String? = null
    @Volatile private var bootstrapSeq: Long = 0L
    @Volatile private var snapshotRevision: Long = 1L
    @Volatile private var consecutiveFailures = 0

    private var reconnectJob: Job? = null
    private var pollJob: Job? = null
    private var welcomeWaiter: CompletableDeferred<Unit>? = null

    override val mode: TransportMode = TransportMode.DIRECT
    override val supportsTranscripts: Boolean = false
    override val supportsGitDiff: Boolean = false
    override val supportsTranscriptSearch: Boolean = false
    override val supportsServerPrompts: Boolean = false
    override val supportsVoiceProxy: Boolean = bosunBase.isNotBlank()

    private val _connectionStatus =
        MutableStateFlow(
            ConnectionStatus(
                phase = ConnectionPhase.DISCONNECTED,
                mode = TransportMode.DIRECT,
                hostName = hostLabel,
                urlMissing = baseUrl.isBlank(),
            ),
        )
    override val connectionStatus: StateFlow<ConnectionStatus> = _connectionStatus.asStateFlow()

    private val _events = MutableSharedFlow<TransportEvent>(extraBufferCapacity = 128)
    override val events: SharedFlow<TransportEvent> = _events.asSharedFlow()

    private val _terminalEvents = MutableSharedFlow<TerminalStreamEvent>(extraBufferCapacity = 256)
    override val terminalEvents: SharedFlow<TerminalStreamEvent> = _terminalEvents.asSharedFlow()
    private val terminalSinks = TerminalSinkRegistry()

    /** Lossless, ordered delivery to the stream's sink; only control events hit the flow. */
    private fun emitTerminal(event: TerminalStreamEvent) {
        terminalSinks.dispatch(event)
        if (event !is TerminalStreamEvent.Data) {
            _terminalEvents.tryEmit(event)
        }
    }

    override fun start() {
        if (started) return
        started = true
        consecutiveFailures = 0
        connectControl()
    }

    override fun stop() {
        started = false
        reconnectJob?.cancel()
        pollJob?.cancel()
        for (stream in dataStreams.values) {
            stream.unsubscribed = true
            stream.reconnectJob?.cancel()
            // Send WS close 1000 ONLY when truly unsubscribing (docs/protocol.md).
            stream.socket?.close(1000, "unsubscribe")
            stream.socket = null
        }
        dataStreams.clear()
        val prev =
            synchronized(connectLock) {
                controlGen.incrementAndGet()
                controlWelcomed = false
                welcomeWaiter = null
                controlSocket.also { controlSocket = null }
            }
        prev?.close(1000, "client stop")
        failAllPending(IllegalStateException("Transport stopped"))
        _connectionStatus.update {
            it.copy(phase = ConnectionPhase.DISCONNECTED, banner = ConnectionBanner.NONE)
        }
        scope.cancel()
    }

    override fun onAppForeground() {
        if (!started) return
        if (controlSocket == null && reconnectJob?.isActive != true) {
            connectControl()
        } else {
            scope.launch {
                val t0 = System.currentTimeMillis()
                runCatching { rpc("server.version", buildJsonObject {}, timeoutMs = 2_500L) }
                    .onSuccess {
                        val rtt = (System.currentTimeMillis() - t0).coerceAtLeast(0L)
                        _connectionStatus.update { s -> s.copy(rttMs = rtt) }
                    }
                    .onFailure {
                        controlSocket?.cancel()
                    }
            }
        }
    }

    private fun wsEndpoint(path: String): String {
        val wsBase =
            when {
                baseUrl.startsWith("https://", ignoreCase = true) -> "wss://" + baseUrl.substring(8)
                baseUrl.startsWith("http://", ignoreCase = true) -> "ws://" + baseUrl.substring(7)
                else -> "wss://$baseUrl"
            }
        return "$wsBase$path"
    }

    private fun connectControl() {
        val prev = synchronized(connectLock) { connectControlLocked() }
        prev?.cancel()
    }

    /** Caller must hold [connectLock] and cancel the returned prior socket after unlocking. */
    private fun connectControlLocked(): WebSocket? {
        if (!started) return null

        // OkHttp throws on a blank URL; stay idle and let the UI ask for one (urlMissing).
        if (baseUrl.isBlank()) return null

        reconnectJob?.cancel()
        pollJob?.cancel()
        val gen = controlGen.incrementAndGet()
        val prev = controlSocket
        controlSocket = null
        controlWelcomed = false

        _connectionStatus.update {
            it.copy(
                phase =
                    if (consecutiveFailures == 0) {
                        ConnectionPhase.CONNECTING
                    } else {
                        ConnectionPhase.RECONNECTING
                    },
            )
        }

        val waiter = CompletableDeferred<Unit>()
        welcomeWaiter = waiter

        // Explicitly disable compression on control handshake so hello stays uncompressed <512 B.
        val req =
            Request.Builder()
                .url(wsEndpoint("/api/control"))
                .header("Sec-WebSocket-Protocol", DirectRexProtocol.CONTROL_SUBPROTOCOL)
                .header("Accept-Encoding", "identity")
                .build()

        val ws =
            httpClient.newWebSocket(
                req,
                object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        if (gen != controlGen.get()) {
                            webSocket.close(1000, "superseded")
                            return
                        }
                        val hello =
                            DirectRexProtocol.buildControlHello(
                                clientName = "rex-android",
                                clientVersion = BuildConfig.VERSION_NAME,
                                reconnectToken = controlReconnectToken,
                            )
                        webSocket.send(hello)
                        scope.launch {
                            runCatching { withTimeout(5_000L) { waiter.await() } }
                                .onFailure { webSocket.cancel() }
                        }
                    }

                    override fun onMessage(webSocket: WebSocket, text: String) {
                        if (gen != controlGen.get()) return
                        handleControlText(gen, text)
                    }

                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        if (gen != controlGen.get()) return
                        onControlDropped(gen, reason.ifBlank { "closed ($code)" })
                    }

                    override fun onFailure(
                        webSocket: WebSocket,
                        t: Throwable,
                        response: Response?,
                    ) {
                        if (gen != controlGen.get()) return
                        if (response?.code == 403) {
                            onControlAuthDenied(gen, "Rex tsnet WhoIs rejected client (403).")
                        } else {
                            onControlDropped(gen, t.message ?: "control socket failed")
                        }
                    }
                },
            )
        if (gen == controlGen.get()) {
            controlSocket = ws
        } else {
            ws.close(1000, "superseded")
        }
        return prev
    }

    private fun handleControlText(gen: Long, text: String) {
        if (gen != controlGen.get()) return
        val obj = runCatching { RexJson.parseToJsonElement(text).jsonObject }.getOrNull() ?: return
        when (obj["type"]?.jsonPrimitive?.content) {
            "welcome" -> {
                val clientObj = runCatching { obj["client"]?.jsonObject }.getOrNull()
                selfClientId = clientObj?.get("id")?.jsonPrimitive?.content
                controlReconnectToken = clientObj?.get("reconnect_token")?.jsonPrimitive?.content
                val serverRev =
                    obj["api_server_revision"]?.jsonPrimitive?.intOrNull ?: REX_API_REVISION
                consecutiveFailures = 0
                synchronized(connectLock) {
                    if (gen != controlGen.get()) return
                    controlWelcomed = true
                    welcomeWaiter?.complete(Unit)
                }
                _connectionStatus.update {
                    it.copy(
                        phase = ConnectionPhase.CONNECTED,
                        banner = ConnectionBanner.NONE,
                        consecutiveFailures = 0,
                        detail = null,
                        rexConnected = true,
                        rexApiRevision = serverRev,
                    )
                }
                scope.launch {
                    bootstrapAndEnrich()
                    startStatusPollLoop()
                    dataStreams.values.forEach { st ->
                        if (!st.unsubscribed && st.socket == null) {
                            openDataStream(st)
                        }
                    }
                }
            }

            "response" -> {
                val id = obj["id"]?.jsonPrimitive?.content ?: return
                val waiter = pendingRpc.remove(id) ?: return
                val errObj = runCatching { obj["error"]?.jsonObject }.getOrNull()
                if (errObj != null) {
                    val code = errObj["code"]?.jsonPrimitive?.content ?: "rpc_error"
                    val msg = errObj["message"]?.jsonPrimitive?.content ?: "Rex RPC error"
                    val status = errObj["status"]?.jsonPrimitive?.intOrNull ?: 500
                    waiter.completeExceptionally(RexApiException(status, code, msg, status >= 500))
                } else {
                    val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: 0L
                    val payload =
                        runCatching { obj["payload"]?.jsonObject }.getOrNull() ?: buildJsonObject {}
                    waiter.complete(RpcResponse(seq, payload))
                }
            }

            "event" -> {
                val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: 0L
                if (seq > 0L && seq <= bootstrapSeq) {
                    // Drop events already reflected in session.bootstrap response
                    // (docs/protocol.md).
                    return
                }
                val name =
                    obj["event"]?.jsonPrimitive?.content ?: obj["name"]?.jsonPrimitive?.content
                val payload = runCatching { obj["payload"]?.jsonObject }.getOrNull()
                handleControlEvent(name.orEmpty(), payload)
            }
        }
    }

    private fun handleControlEvent(name: String, payload: JsonObject?) {
        when (name) {
            "block_owner_changed" -> {
                val blockId = payload?.get("block_id")?.jsonPrimitive?.content ?: return
                val owner =
                    payload["owner_client_id"]?.jsonPrimitive?.content?.takeIf { it != "null" }
                        ?: payload["owner"]?.jsonPrimitive?.content?.takeIf { it != "null" }
                cachedBlocks[blockId]?.let { existing ->
                    val updated = existing.copy(ownerClientId = owner)
                    cachedBlocks[blockId] = updated
                    emitSnapshot()
                }
            }

            "session.view",
            "session_changed",
            "window_changed",
            "block_created",
            "block_closed" -> {
                scope.launch { runCatching { bootstrapAndEnrich() } }
            }

            else -> {
                if (name.contains("status") || name.contains("title") || name.contains("exit")) {
                    scope.launch { runCatching { enrichBlocks() } }
                }
            }
        }
    }

    private suspend fun bootstrapAndEnrich() {
        val t0 = System.currentTimeMillis()
        val resp = runCatching {
            rpc(
                "session.bootstrap",
                buildJsonObject {
                    put("attach_all", true)
                    put("event_scope", "all")
                    put("server_status", true)
                },
            )
        }
            .getOrElse {
                return
            }

        val rtt = (System.currentTimeMillis() - t0).coerceAtLeast(0L)
        bootstrapSeq = maxOf(bootstrapSeq, resp.seq)

        val serverStatus = runCatching { resp.payload["server_status"]?.jsonObject }.getOrNull()
        val serverVersion =
            DirectRexProtocol.extractServerVersion(serverStatus).ifBlank {
                DirectRexProtocol.extractServerVersion(resp.payload)
            }
        _connectionStatus.update {
            it.copy(rttMs = rtt, rexServerVersion = serverVersion.ifBlank { it.rexServerVersion })
        }

        // Handle live rev-37 bootstrap shape (#15):
        // - `selected_session` wraps `{ session, view }`
        // - `attach_all.sessions` carries lightweight `{ session_id, label }` entries (follow up
        //   with `session.attach` + `session.view` for non-selected sessions!)
        // - Also supports flat `sessions[]` / `views[]` arrays.
        val viewObjects = ArrayList<Pair<JsonObject, String?>>()
        val inlineIds = HashSet<String>()

        runCatching { resp.payload["selected_session"]?.jsonObject }
            .getOrNull()
            ?.let { sel ->
                val sMeta = runCatching { sel["session"]?.jsonObject }.getOrNull()
                val vObj = runCatching { sel["view"]?.jsonObject }.getOrNull() ?: sel
                val sid =
                    vObj["session_id"]?.jsonPrimitive?.content
                        ?: sMeta?.get("session_id")?.jsonPrimitive?.content
                        ?: sMeta?.get("id")?.jsonPrimitive?.content
                val lbl =
                    sMeta?.get("label")?.jsonPrimitive?.content
                        ?: vObj["label"]?.jsonPrimitive?.content
                if (sid != null) {
                    inlineIds.add(sid)
                    viewObjects.add(vObj to lbl)
                }
            }

        val attachAllSessions = runCatching {
            resp.payload["attach_all"]?.jsonObject?.get("sessions")?.jsonArray
        }
            .getOrNull()
        val flatSessions =
            runCatching { resp.payload["sessions"]?.jsonArray }.getOrNull()
                ?: runCatching { resp.payload["views"]?.jsonArray }.getOrNull()
                ?: JsonArray(emptyList())

        for (elem in flatSessions) {
            val sObj = runCatching { elem.jsonObject }.getOrNull() ?: continue
            val sMeta = runCatching { sObj["session"]?.jsonObject }.getOrNull()
            val viewObj = runCatching { sObj["view"]?.jsonObject }.getOrNull() ?: sObj
            val sid =
                viewObj["session_id"]?.jsonPrimitive?.content
                    ?: viewObj["id"]?.jsonPrimitive?.content
                    ?: sMeta?.get("session_id")?.jsonPrimitive?.content
                    ?: continue
            val lbl =
                sMeta?.get("label")?.jsonPrimitive?.content ?: sObj["label"]?.jsonPrimitive?.content
            if (sid in inlineIds) continue
            if (viewObj["windows"] != null) {
                inlineIds.add(sid)
                viewObjects.add(viewObj to lbl)
            } else {
                val attached = fetchSessionViewFallback(sid)
                if (attached != null) {
                    inlineIds.add(sid)
                    viewObjects.add(attached to lbl)
                }
            }
        }

        if (attachAllSessions != null) {
            for (elem in attachAllSessions) {
                val entry = runCatching { elem.jsonObject }.getOrNull() ?: continue
                val sid =
                    entry["session_id"]?.jsonPrimitive?.content
                        ?: entry["id"]?.jsonPrimitive?.content
                        ?: continue
                if (sid in inlineIds) continue
                val lbl = entry["label"]?.jsonPrimitive?.content
                val attached = fetchSessionViewFallback(sid)
                if (attached != null) {
                    inlineIds.add(sid)
                    viewObjects.add(attached to lbl)
                }
            }
        }

        val seenSessions = HashSet<String>()
        val seenBlocks = HashSet<String>()

        for ((viewObj, fallbackLabel) in viewObjects) {
            val sessionId =
                viewObj["session_id"]?.jsonPrimitive?.content
                    ?: viewObj["id"]?.jsonPrimitive?.content
                    ?: continue
            val rev = viewObj["revision"]?.jsonPrimitive?.longOrNull ?: 0L
            seenSessions.add(sessionId)

            val prevRev = sessionRevisions[sessionId]
            if (prevRev != null && rev < prevRev) {
                continue
            }
            sessionRevisions[sessionId] = rev

            val label =
                viewObj["label"]?.jsonPrimitive?.content
                    ?: viewObj["name"]?.jsonPrimitive?.content
                    ?: fallbackLabel
                    ?: sessionId
            val activeWindowId =
                viewObj["active_window_id"]?.jsonPrimitive?.content?.takeIf { it != "null" }
            val windowsArr =
                runCatching { viewObj["windows"]?.jsonArray }.getOrNull() ?: JsonArray(emptyList())

            val windows = ArrayList<dev.nathan.rex.model.WindowGroup>()
            windowsArr.forEachIndexed { idx, wElem ->
                val wObj = runCatching { wElem.jsonObject }.getOrNull() ?: return@forEachIndexed
                val windowId =
                    wObj["window_id"]?.jsonPrimitive?.content
                        ?: wObj["id"]?.jsonPrimitive?.content
                        ?: return@forEachIndexed
                val wLabel =
                    wObj["label"]?.jsonPrimitive?.content
                        ?: wObj["title"]?.jsonPrimitive?.content
                        ?: "Window ${idx + 1}"
                val focusedBlockId =
                    wObj["focused_block_id"]?.jsonPrimitive?.content?.takeIf { it != "null" }
                val panes =
                    parsePanes(wObj, sessionId, windowId, label, wLabel, focusedBlockId, seenBlocks)
                windows.add(
                    dev.nathan.rex.model.WindowGroup(
                        windowId = windowId,
                        sessionId = sessionId,
                        label = wLabel,
                        index = wObj["index"]?.jsonPrimitive?.intOrNull ?: idx,
                        focusedBlockId = focusedBlockId,
                        panes = panes,
                    ),
                )
            }

            cachedSessions[sessionId] =
                SessionGroup(
                    sessionId = sessionId,
                    label = label,
                    revision = rev,
                    activeWindowId = activeWindowId,
                    windows = windows,
                )
        }

        cachedSessions.keys.retainAll(seenSessions)
        cachedBlocks.keys.retainAll(seenBlocks)

        enrichBlocks()
        emitSnapshot()
    }

    private suspend fun fetchSessionViewFallback(sessionId: String): JsonObject? {
        runCatching {
            rpc("session.attach", buildJsonObject { put("session_id", sessionId) })
        }
        val viewResp =
            runCatching {
                rpc("session.view", buildJsonObject { put("session_id", sessionId) })
            }
                .getOrNull() ?: return null
        return runCatching { viewResp.payload["view"]?.jsonObject }.getOrNull() ?: viewResp.payload
    }

    private fun parsePanes(
        wObj: JsonObject,
        sessionId: String,
        windowId: String,
        sessionLabel: String,
        windowLabel: String,
        focusedBlockId: String?,
        seenBlocks: MutableSet<String>,
    ): List<PaneRect> {
        val result = ArrayList<PaneRect>()
        val layersArr = runCatching { wObj["layers"]?.jsonArray }.getOrNull()
        val entries: List<Pair<String, JsonObject>> =
            if (layersArr != null) {
                layersArr.flatMap { lElem ->
                    val lObj =
                        runCatching { lElem.jsonObject }.getOrNull() ?: return@flatMap emptyList()
                    val kind = lObj["kind"]?.jsonPrimitive?.content ?: "tiled"
                    // Live rev-37 exposes leaves `{ rect, block_id }` inside `layer.layout` (#15).
                    val layoutLeaves = DirectRexProtocol.extractLayoutLeaves(lObj["layout"])
                    if (layoutLeaves.isNotEmpty()) {
                        layoutLeaves.map { kind to it }
                    } else {
                        val blocks =
                            runCatching { lObj["blocks"]?.jsonArray }.getOrNull()
                                ?: runCatching { lObj["panes"]?.jsonArray }.getOrNull()
                                ?: return@flatMap emptyList()
                        blocks.mapNotNull { b -> runCatching { kind to b.jsonObject }.getOrNull() }
                    }
                }
            } else {
                val layoutLeaves = DirectRexProtocol.extractLayoutLeaves(wObj["layout"])
                if (layoutLeaves.isNotEmpty()) {
                    layoutLeaves.map { "tiled" to it }
                } else {
                    val blocks =
                        runCatching { wObj["blocks"]?.jsonArray }.getOrNull()
                            ?: runCatching { wObj["panes"]?.jsonArray }.getOrNull()
                            ?: JsonArray(emptyList())
                    blocks.mapNotNull { b -> runCatching { "tiled" to b.jsonObject }.getOrNull() }
                }
            }

        for ((layerKind, bObj) in entries) {
            val blockId =
                bObj["block_id"]?.jsonPrimitive?.content
                    ?: bObj["id"]?.jsonPrimitive?.content
                    ?: continue
            seenBlocks.add(blockId)
            val rect = runCatching { bObj["rect"]?.jsonObject }.getOrNull() ?: bObj
            val title =
                bObj["title"]?.jsonPrimitive?.content ?: cachedBlocks[blockId]?.title ?: windowLabel
            val localMeta = preferences?.getLocalBlockMeta(blockId) ?: BlockMeta()
            val prev = cachedBlocks[blockId]
            val summary =
                (prev
                        ?: BlockSummary(
                            blockId = blockId,
                            sessionId = sessionId,
                            windowId = windowId,
                        ))
                    .copy(
                        sessionId = sessionId,
                        windowId = windowId,
                        sessionLabel = sessionLabel,
                        windowLabel = windowLabel,
                        title = title,
                        hasTranscript = false,
                        ownerClientId =
                            bObj["owner_client_id"]?.jsonPrimitive?.content?.takeIf { it != "null" }
                                ?: prev?.ownerClientId,
                        updatedAt =
                            prev?.updatedAt?.ifBlank { Instant.now().toString() }
                                ?: Instant.now().toString(),
                    )
                    .withMeta(localMeta)
            cachedBlocks[blockId] = summary

            result.add(
                PaneRect(
                    blockId = blockId,
                    layer = if (layerKind == "floating") "floating" else "tiled",
                    x = rect["x"]?.jsonPrimitive?.floatOrNull ?: 0f,
                    y = rect["y"]?.jsonPrimitive?.floatOrNull ?: 0f,
                    w = rect["w"]?.jsonPrimitive?.floatOrNull ?: 1f,
                    h = rect["h"]?.jsonPrimitive?.floatOrNull ?: 1f,
                    focused = blockId == focusedBlockId,
                    state = summary.state,
                    agent = summary.agent,
                    title = summary.title,
                ),
            )
        }
        return result
    }

    private suspend fun enrichBlocks() {
        for (block in cachedBlocks.values.toList()) {
            val args = buildJsonObject {
                put("session_id", block.sessionId)
                put("block_id", block.blockId)
            }
            val proc = runCatching {
                rpc("com.superlogical.terminal.process", args).payload
            }
                .getOrNull()
                ?.let(::parseProcessInfo)
            val rawOsc = runCatching {
                rpc("com.superlogical.terminal.program_status", args).payload
            }
                .getOrNull()
                ?.let(DirectRexProtocol::parseOscProgramStatus)
                .orEmpty()
            val normOsc = PulseRules.normalizeOscRecords(rawOsc, proc)
            val ports = runCatching {
                rpc("com.superlogical.terminal.ports", args).payload
            }
                .getOrNull()
                ?.let(::parsePorts)
                .orEmpty()
            val modes =
                runCatching { rpc("com.superlogical.terminal.modes", args).payload }
                    .getOrNull()
                    ?.let(::parseModes) ?: TerminalModes(bracketedPaste2004 = block.mode2004)
            val size =
                runCatching { rpc("com.superlogical.terminal.size", args).payload }
                    .getOrNull()
                    ?.let(::parseSize) ?: TerminalSize(cols = block.cols, rows = block.rows)

            val cwd = proc?.preferredCwd() ?: block.cwd
            val appName =
                normOsc.records.lastOrNull { !it.stale }?.effectiveApp?.ifBlank { null }
                    ?: proc?.foreground?.argv0?.ifBlank { null }
                    ?: proc?.foreground?.name?.ifBlank { null }
                    ?: block.agentApp
            val agent = inferAgent(appName)
            val updated =
                block.copy(
                    agent = agent,
                    agentApp = appName,
                    state = normOsc.effectiveState,
                    blockedKind = normOsc.blockedKind,
                    progress = normOsc.progress,
                    lastWords =
                        PulseRules.redactSecrets(
                                normOsc.message ?: block.lastWords.ifBlank { cwd },
                            )
                            .take(240),
                    cwd = cwd,
                    ports = ports.map { it.port }.sorted(),
                    lastExit = proc?.lastExit ?: block.lastExit,
                    mode2004 = modes.bracketedPaste2004,
                    cols = size.cols,
                    rows = size.rows,
                    elevatedChildStatus = normOsc.elevatedChildStatus,
                    updatedAt =
                        normOsc.records.lastOrNull { !it.stale }?.updatedAt?.ifBlank { null }
                            ?: block.updatedAt,
                )
            cachedBlocks[block.blockId] = updated
            cachedDetails[block.blockId] =
                BlockDetailResponse(
                    ok = true,
                    block = updated,
                    process = proc ?: ProcessInfo(),
                    oscHistory = normOsc.records,
                    ports = ports,
                    modes = modes,
                    size = size,
                )
        }
        syncPaneStatuses()
    }

    private fun syncPaneStatuses() {
        for ((sid, session) in cachedSessions) {
            cachedSessions[sid] =
                session.copy(
                    windows =
                        session.windows.map { w ->
                            w.copy(
                                panes =
                                    w.panes.map { p ->
                                        val b = cachedBlocks[p.blockId]
                                        if (b != null) {
                                            p.copy(
                                                state = b.state,
                                                agent = b.agent,
                                                title = b.title,
                                            )
                                        } else {
                                            p
                                        }
                                    },
                            )
                        },
                )
        }
    }

    private fun startStatusPollLoop() {
        pollJob?.cancel()
        pollJob = scope.launch {
            while (isActive && started && controlSocket != null) {
                delay(4_000L)
                runCatching {
                    enrichBlocks()
                    emitSnapshot()
                }
            }
        }
    }

    private fun buildCurrentSnapshot(): StateSnapshot {
        val sorted = PulseRules.sortCanonical(cachedBlocks.values.toList())
        val status = _connectionStatus.value
        return StateSnapshot(
            ok = true,
            protocolVersion = "rex.control.v1",
            mode = "live",
            revision = snapshotRevision++,
            generatedAt = Instant.now().toString(),
            host =
                HostInfo(
                    hostId = "host:$hostLabel",
                    hostName = hostLabel,
                    tailnetUrl = "",
                    directRexUrl = baseUrl,
                    rexApiRevision = status.rexApiRevision,
                    rexServerVersion = status.rexServerVersion,
                    rexConnected = status.phase == ConnectionPhase.CONNECTED,
                ),
            attentionCount = PulseRules.attentionCount(sorted),
            counts = PulseRules.computeCounts(sorted),
            sessions = cachedSessions.values.sortedBy { it.label },
            blocks = sorted,
            voice = VoicePlaceState(place = VoicePlace.OFF),
        )
    }

    private fun emitSnapshot() {
        _events.tryEmit(TransportEvent.Snapshot(buildCurrentSnapshot()))
    }

    private suspend fun ensureControlReady(timeoutMs: Long): WebSocket {
        if (!started) {
            throw RexApiException(503, "rex_unavailable", "Not connected to Rex.")
        }
        var prevToCancel: WebSocket? = null
        val waiter =
            synchronized(connectLock) {
                val current = welcomeWaiter
                if (
                    controlSocket == null ||
                        current == null ||
                        (current.isCompleted && !controlWelcomed)
                ) {
                    prevToCancel = connectControlLocked()
                }
                welcomeWaiter
            }
        prevToCancel?.cancel()
        val activeWaiter =
            waiter ?: throw RexApiException(503, "rex_unavailable", "Not connected to Rex.")
        try {
            withTimeout(timeoutMs) { activeWaiter.await() }
        } catch (err: RexApiException) {
            throw err
        } catch (err: Throwable) {
            throw RexApiException(
                503,
                "rex_unavailable",
                err.message ?: "Timed out waiting for Rex handshake.",
                true,
            )
        }
        return controlSocket
            ?: throw RexApiException(503, "rex_unavailable", "Not connected to Rex.", true)
    }

    private suspend fun rpc(
        method: String,
        payload: JsonObject,
        timeoutMs: Long = 8_000L,
    ): RpcResponse {
        val ws = ensureControlReady(timeoutMs)
        val id = rpcCounter.getAndIncrement().toString()
        val deferred = CompletableDeferred<RpcResponse>()
        pendingRpc[id] = deferred
        val frame = buildJsonObject {
            put("type", "request")
            put("id", id)
            put("method", method)
            put("payload", payload)
        }
            .toString()
        if (!ws.send(frame)) {
            pendingRpc.remove(id)
            throw RexApiException(503, "rex_unavailable", "Control socket send failed.", true)
        }
        return try {
            withTimeout(timeoutMs) { deferred.await() }
        } finally {
            pendingRpc.remove(id)
        }
    }

    private fun onControlAuthDenied(gen: Long, message: String) {
        pollJob?.cancel()
        val waiter =
            synchronized(connectLock) {
                if (gen != controlGen.get()) return
                controlSocket = null
                controlWelcomed = false
                welcomeWaiter
            }
        waiter?.completeExceptionally(RexApiException(403, "auth_required", message))
        failAllPending(RexApiException(403, "auth_required", message))
        consecutiveFailures++
        _connectionStatus.update {
            it.copy(
                phase = ConnectionPhase.AUTH_ERROR,
                banner = ConnectionBanner.AUTH_DENIED,
                consecutiveFailures = consecutiveFailures,
                detail = message,
                rttMs = null,
                rexConnected = false,
            )
        }
        scheduleControlReconnect(KeepalivePolicy.BACKOFF_MAX_MS)
    }

    private fun onControlDropped(gen: Long, reason: String) {
        pollJob?.cancel()
        val waiter =
            synchronized(connectLock) {
                if (gen != controlGen.get()) return
                controlSocket = null
                controlWelcomed = false
                welcomeWaiter
            }
        waiter?.completeExceptionally(IllegalStateException(reason))
        failAllPending(RexApiException(503, "rex_unavailable", reason, true))
        if (!started) return
        consecutiveFailures++
        val fails = consecutiveFailures
        _connectionStatus.update {
            it.copy(
                phase =
                    if (fails >= KeepalivePolicy.HEALTH_PROBE_AFTER_FAILS) {
                        ConnectionPhase.UNREACHABLE
                    } else {
                        ConnectionPhase.RECONNECTING
                    },
                banner =
                    if (fails >= KeepalivePolicy.HEALTH_PROBE_AFTER_FAILS) {
                        ConnectionBanner.UNREACHABLE
                    } else {
                        ConnectionBanner.RECONNECTING
                    },
                consecutiveFailures = fails,
                detail = reason,
                rttMs = null,
                rexConnected = false,
            )
        }
        scheduleControlReconnect(KeepalivePolicy.nextBackoffMs(fails - 1))
    }

    private fun scheduleControlReconnect(delayMs: Long) {
        if (!started) return
        reconnectJob?.cancel()
        reconnectJob = scope.launch {
            delay(delayMs)
            if (started) connectControl()
        }
    }

    private fun failAllPending(error: Throwable) {
        for ((id, d) in pendingRpc) {
            if (pendingRpc.remove(id, d)) {
                d.completeExceptionally(error)
            }
        }
    }

    // `rex.data.terminal.v1` binary streaming with HELLO / RESUME / WELCOME / REJECT + GHOSTSNP
    // skip.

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
        val sessionId = cachedBlocks[blockId]?.sessionId ?: return
        dataStreams.remove(streamId)?.let { old ->
            old.unsubscribed = true
            old.reconnectJob?.cancel()
            old.socket?.close(1000, "resubscribe")
        }
        val st = DataStreamState(blockId, sessionId, streamId, fit, cols, rows, replayLines)
        dataStreams[streamId] = st
        scope.launch { openDataStream(st) }
    }

    override fun unsubscribeTerminal(blockId: String, streamId: Int) {
        terminalSinks.unregister(streamId)
        val st = dataStreams.remove(streamId) ?: return
        st.unsubscribed = true
        st.reconnectJob?.cancel()
        // Close 1000 ONLY on true unsubscribe so unclean drops stay resumable for 60 s.
        st.socket?.close(1000, "unsubscribe")
        st.socket = null
        if (st.fit) {
            scope.launch { ownBlock(blockId, take = false) }
        }
    }

    private suspend fun openDataStream(st: DataStreamState, forceFreshTicket: Boolean = false) {
        if (st.unsubscribed || !started) return
        val existingToken = if (forceFreshTicket) null else st.reconnectToken
        val existingBytes = if (forceFreshTicket) 0L else (st.framer?.bytesConsumed ?: 0L)

        val handshakeFrame: ByteArray =
            if (existingToken != null) {
                DirectRexProtocol.encodeDataResume(existingToken, existingBytes)
            } else {
                val resp = runCatching {
                    rpc(
                        "data.connect",
                        buildJsonObject {
                            put("session_id", st.sessionId)
                            put("block_id", st.blockId)
                        },
                    )
                }
                    .getOrElse { err ->
                        emitTerminal(
                            TerminalStreamEvent.Error(
                                st.blockId,
                                st.streamId,
                                err.message ?: "data.connect failed",
                            ),
                        )
                        return
                    }
                val ticketStr = resp.payload["ticket"]?.jsonPrimitive?.content ?: return
                val ticketBytes = runCatching {
                    DirectRexProtocol.decodeBase64Url16(ticketStr)
                }
                    .getOrElse {
                        return
                    }
                DirectRexProtocol.encodeDataHello(ticketBytes)
            }

        val req =
            Request.Builder()
                .url(wsEndpoint("/api/data"))
                .header("Sec-WebSocket-Protocol", DirectRexProtocol.DATA_SUBPROTOCOL)
                .header("Accept-Encoding", "identity")
                .build()

        val streamGen = st.gen.incrementAndGet()
        st.socket?.cancel()
        st.socket = null
        st.welcomed = false
        val ws =
            httpClient.newWebSocket(
                req,
                object : WebSocketListener() {
                    override fun onOpen(webSocket: WebSocket, response: Response) {
                        if (st.unsubscribed || streamGen != st.gen.get()) {
                            webSocket.close(1000, "unsubscribe")
                            return
                        }
                        webSocket.send(handshakeFrame.toByteString())
                    }

                    override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                        if (st.unsubscribed || streamGen != st.gen.get()) return
                        val raw = bytes.toByteArray()
                        if (!st.welcomed) {
                            handleDataHandshakeReply(st, existingToken != null, raw, webSocket)
                            return
                        }
                        val framer = st.framer ?: return
                        val out = framer.feed(raw)
                        for (apc in out.apcMessages) {
                            handleAuthenticatedApc(st, apc)
                        }
                        if (out.snapshotSkippedJustNow) {
                            scope.launch { seedHistoryFromFormat(st) }
                        }
                        if (out.vtBytes.isNotEmpty()) {
                            emitTerminal(
                                TerminalStreamEvent.Data(st.blockId, st.streamId, out.vtBytes),
                            )
                        }
                    }

                    override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                        if (!st.unsubscribed && started && streamGen == st.gen.get()) {
                            scheduleDataResume(st, forceFresh = false)
                        }
                    }

                    override fun onFailure(
                        webSocket: WebSocket,
                        t: Throwable,
                        response: Response?,
                    ) {
                        if (!st.unsubscribed && started && streamGen == st.gen.get()) {
                            scheduleDataResume(st, forceFresh = false)
                        }
                    }
                },
            )
        if (!st.unsubscribed && streamGen == st.gen.get()) {
            st.socket = ws
        } else {
            ws.close(1000, "superseded")
        }
    }

    private fun handleDataHandshakeReply(
        st: DataStreamState,
        wasResume: Boolean,
        raw: ByteArray,
        ws: WebSocket,
    ) {
        if (raw.isEmpty()) {
            ws.cancel()
            return
        }
        when (raw[0]) {
            DirectRexProtocol.OPCODE_WELCOME -> {
                val welcome = runCatching { DirectRexProtocol.decodeDataWelcome(raw) }.getOrNull()
                if (welcome == null) {
                    ws.cancel()
                    return
                }
                st.reconnectToken = welcome.reconnectToken
                st.welcomed = true
                if (!wasResume || st.framer == null) {
                    st.framer =
                        RexDataStreamFramer(
                            channelNonce = welcome.channelNonce,
                            expectInitialSnapshotCheck = true,
                        )
                }
            }

            DirectRexProtocol.OPCODE_REJECT -> {
                val reject = runCatching { DirectRexProtocol.decodeDataReject(raw) }.getOrNull()
                val reason = reject?.reason
                ws.cancel()
                val forceFresh =
                    reason == DirectRexProtocol.REJECT_CLOSED_OR_UNDERCOUNT ||
                        reason == DirectRexProtocol.REJECT_MALFORMED_OR_OVERCOUNT
                // On 0x01 bad/expired/used, keep previous token only if not resuming with it.
                if (forceFresh) {
                    st.reconnectToken = null
                    st.framer = null
                }
                scheduleDataResume(st, forceFresh = forceFresh || !wasResume)
            }

            else -> ws.cancel()
        }
    }

    private fun handleAuthenticatedApc(st: DataStreamState, apc: RexDataStreamFramer.ApcMessage) {
        when (apc.type) {
            "resize" -> {
                // Trust control `block_owner_changed` over stale APC resize.owner (protocol.md).
                emitTerminal(
                    TerminalStreamEvent.Meta(
                        blockId = st.blockId,
                        streamId = st.streamId,
                        cols = apc.payload["cols"]?.jsonPrimitive?.intOrNull,
                        rows = apc.payload["rows"]?.jsonPrimitive?.intOrNull,
                    ),
                )
            }

            "child_exited" -> {
                emitTerminal(
                    TerminalStreamEvent.Meta(
                        blockId = st.blockId,
                        streamId = st.streamId,
                        exitCode = apc.payload["code"]?.jsonPrimitive?.intOrNull,
                    ),
                )
            }
        }
    }

    private suspend fun seedHistoryFromFormat(st: DataStreamState) {
        val screen =
            fetchScreen(st.blockId, format = "vt", lines = st.replayLines, unwrap = true)
                .getOrNull()
        val block = cachedBlocks[st.blockId]
        emitTerminal(
            TerminalStreamEvent.Ready(
                blockId = st.blockId,
                streamId = st.streamId,
                cols = screen?.cols ?: block?.cols ?: 120,
                rows = screen?.rows ?: block?.rows ?: 40,
                mode2004 = screen?.mode2004 ?: block?.mode2004 ?: true,
                altScreen = screen?.altScreen ?: false,
                ownerClientId = block?.ownerClientId,
                snapshotSeq = screen?.snapshotSeq ?: 0L,
                reset = true,
            ),
        )
        val content = screen?.content.orEmpty()
        if (content.isNotEmpty()) {
            emitTerminal(
                TerminalStreamEvent.Data(
                    st.blockId,
                    st.streamId,
                    content.toByteArray(StandardCharsets.UTF_8),
                ),
            )
        }
    }

    private fun scheduleDataResume(st: DataStreamState, forceFresh: Boolean) {
        if (st.unsubscribed || !started) return
        st.socket = null
        st.reconnectJob?.cancel()
        st.reconnectJob = scope.launch {
            delay(1_000L)
            openDataStream(st, forceFreshTicket = forceFresh)
        }
    }

    override fun subscribeTranscript(blockId: String) = Unit

    override fun unsubscribeTranscript(blockId: String) = Unit

    override fun subscribeVoice() = Unit

    override fun unsubscribeVoice() = Unit

    override suspend fun checkHealth(): Result<HealthResponse> = runCatching {
        val t0 = System.currentTimeMillis()
        val ver = rpc("server.version", buildJsonObject {}, timeoutMs = 4_000L)
        val rtt = (System.currentTimeMillis() - t0).coerceAtLeast(0L)
        val serverVer = DirectRexProtocol.extractServerVersion(ver.payload)
        _connectionStatus.update { it.copy(rttMs = rtt, rexServerVersion = serverVer) }
        HealthResponse(
            ok = true,
            protocolVersion = "rex.control.v1",
            version = BuildConfig.VERSION_NAME,
            mode = "live",
            rexConnected = true,
            rexApiRevision = REX_API_REVISION,
            rexServerVersion = serverVer,
            bosunAvailable = bosunBase.isNotBlank(),
            sttAvailable = false,
            hostName = hostLabel,
            now = Instant.now().toString(),
        )
    }

    override suspend fun fetchState(): Result<StateSnapshot> = runCatching {
        bootstrapAndEnrich()
        buildCurrentSnapshot()
    }

    override suspend fun fetchBlockDetail(blockId: String): Result<BlockDetailResponse> =
        runCatching {
            cachedDetails[blockId]
                ?: cachedBlocks[blockId]?.let { BlockDetailResponse(ok = true, block = it) }
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        }

    override suspend fun patchMeta(
        blockId: String,
        patch: MetaPatchRequest,
    ): Result<MetaPatchResponse> = runCatching {
        val current = preferences?.getLocalBlockMeta(blockId) ?: BlockMeta()
        val next =
            current.copy(
                pinned = patch.pinned ?: current.pinned,
                muted = patch.muted ?: current.muted,
                unread = patch.unread ?: current.unread,
                unreadCount = if (patch.unread == false) 0 else current.unreadCount,
            )
        preferences?.saveLocalBlockMeta(blockId, next)
        cachedBlocks[blockId]?.let { cachedBlocks[blockId] = it.withMeta(next) }
        emitSnapshot()
        MetaPatchResponse(ok = true, blockId = blockId, meta = next)
    }

    override suspend fun fetchTranscript(
        blockId: String,
        before: String?,
        limit: Int,
    ): Result<TranscriptResponse> =
        Result.success(TranscriptResponse(ok = true, blockId = blockId, source = "none"))

    override suspend fun fetchScreen(
        blockId: String,
        format: String,
        lines: Int,
        unwrap: Boolean,
    ): Result<ScreenResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        val resp =
            rpc(
                "com.superlogical.terminal.format",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                    put(
                        "args",
                        buildJsonObject {
                            put("format", format)
                            put("lines", lines)
                            put("unwrap", unwrap)
                        },
                    )
                },
            )
        ScreenResponse(
            ok = true,
            blockId = blockId,
            format = format,
            cols = resp.payload["cols"]?.jsonPrimitive?.intOrNull ?: block.cols,
            rows = resp.payload["rows"]?.jsonPrimitive?.intOrNull ?: block.rows,
            mode2004 = block.mode2004,
            ownerClientId = block.ownerClientId,
            snapshotSeq = resp.seq,
            content =
                resp.payload["content"]?.jsonPrimitive?.content
                    ?: resp.payload["output"]?.jsonPrimitive?.content.orEmpty(),
        )
    }

    override suspend fun sendMessage(
        blockId: String,
        request: SendRequest,
    ): Result<SendResponse> = runCatching {
        val digest = "${blockId}|${request.text}|${request.submit}"
        sentIdempotency[request.idempotencyKey]?.let { (prevDigest, prevResp) ->
            if (prevDigest != digest) {
                throw RexApiException(
                    409,
                    "duplicate_idempotency_key",
                    "Idempotency key reused with a different payload.",
                )
            }
            return@runCatching prevResp.copy(status = "deduped")
        }

        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        if (block.state == dev.nathan.rex.model.BlockState.BLOCKED) {
            throw RexApiException(
                409,
                "agent_blocked",
                "Pane is blocked on a prompt. Use Terminal key controls in Direct mode.",
            )
        }

        // Invariant 4: always query DEC mode 2004 before multi-line paste!
        val modes = runCatching {
            parseModes(
                rpc(
                        "com.superlogical.terminal.modes",
                        buildJsonObject {
                            put("session_id", block.sessionId)
                            put("block_id", blockId)
                        },
                    )
                    .payload,
            )
        }
            .getOrDefault(TerminalModes(bracketedPaste2004 = block.mode2004))

        val hasNewline = request.text.contains('\n') || request.text.contains('\r')
        if (
            hasNewline &&
                !modes.bracketedPaste2004 &&
                !request.flattenNewlines &&
                !request.allowUnsafeNewlines
        ) {
            throw RexApiException(
                409,
                "mode_2004_off",
                "Multi-line send blocked because DEC bracketed paste mode 2004 is OFF.",
            )
        }

        val payloadText =
            if (request.flattenNewlines) {
                request.text.replace(Regex("\\r?\\n+"), " ")
            } else {
                request.text
            }
        val parts = buildJsonArray {
            add(buildJsonObject { put("paste", payloadText) })
            if (request.submit) {
                // Rex quirk: key name is "enter", never "return".
                add(buildJsonObject { put("key", "enter") })
            }
        }
        val resp =
            rpc(
                "com.superlogical.terminal.input",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                    put("args", buildJsonObject { put("parts", parts) })
                },
            )
        val result =
            SendResponse(
                ok = true,
                blockId = blockId,
                idempotencyKey = request.idempotencyKey,
                status = "sent",
                bytesWritten =
                    resp.payload["bytes_written"]?.jsonPrimitive?.intOrNull
                        ?: payloadText.toByteArray().size,
                mode2004 = modes.bracketedPaste2004,
                sentAt = Instant.now().toString(),
            )
        sentIdempotency[request.idempotencyKey] = digest to result
        result
    }

    override suspend fun sendKey(
        blockId: String,
        key: NamedKey,
        idempotencyKey: String?,
    ): Result<KeyResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        val resp =
            rpc(
                "com.superlogical.terminal.input",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                    put(
                        "args",
                        buildJsonObject {
                            put(
                                "parts",
                                buildJsonArray { add(buildJsonObject { put("key", key.wire) }) },
                            )
                        },
                    )
                },
            )
        KeyResponse(
            ok = true,
            blockId = blockId,
            key = key.wire,
            bytesWritten = resp.payload["bytes_written"]?.jsonPrimitive?.intOrNull ?: 1,
        )
    }

    override suspend fun sendRawTerminalInput(blockId: String, data: String): Result<Unit> =
        runCatching {
            val block =
                cachedBlocks[blockId]
                    ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
            rpc(
                "com.superlogical.terminal.write",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                    put("args", buildJsonObject { put("data", data) })
                },
            )
            Unit
        }

    override suspend fun answerPrompt(
        blockId: String,
        request: PromptAnswerRequest,
    ): Result<PromptAnswerResponse> =
        Result.failure(
            RexApiException(
                409,
                "bridge_required",
                "Verified server-side prompt answers require Bridge mode. Use Terminal keys in Direct mode.",
            ),
        )

    override suspend fun ownBlock(
        blockId: String,
        take: Boolean,
        cols: Int?,
        rows: Int?,
    ): Result<OwnResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        if (take) {
            rpc(
                "session.own_block",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                    put("mode", "take")
                },
            )
            if (cols != null && rows != null) {
                resizeBlock(blockId, cols, rows)
            }
        } else {
            rpc(
                "session.disown_block",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("block_id", blockId)
                },
            )
        }
        OwnResponse(
            ok = true,
            blockId = blockId,
            owned = take,
            ownerClientId = if (take) selfClientId else null,
            cols = cols ?: block.cols,
            rows = rows ?: block.rows,
        )
    }

    override suspend fun resizeBlock(
        blockId: String,
        cols: Int,
        rows: Int,
    ): Result<ResizeResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        rpc(
            "com.superlogical.terminal.resize",
            buildJsonObject {
                put("session_id", block.sessionId)
                put("block_id", blockId)
                put(
                    "args",
                    buildJsonObject {
                        put("cols", cols)
                        put("rows", rows)
                    },
                )
            },
        )
        ResizeResponse(ok = true, blockId = blockId, cols = cols, rows = rows)
    }

    override suspend fun fetchDiff(blockId: String): Result<DiffResponse> =
        Result.success(DiffResponse(ok = true, blockId = blockId, git = null, files = emptyList()))

    override suspend fun focusMac(blockId: String): Result<FocusMacResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        val clients = rpc("client.list", buildJsonObject {}).payload["clients"]?.jsonArray
        val macClientId =
            clients
                ?.mapNotNull { runCatching { it.jsonObject }.getOrNull() }
                ?.firstOrNull { it["id"]?.jsonPrimitive?.content != selfClientId }
                ?.get("id")
                ?.jsonPrimitive
                ?.content
                ?: throw RexApiException(404, "not_found", "No desktop Rex client online.")
        rpc(
            "client.perform",
            buildJsonObject {
                put("client_id", macClientId)
                put("action", "session.select")
                put("session_id", block.sessionId)
                put("window_id", block.windowId)
                put("block_id", blockId)
            },
        )
        FocusMacResponse(ok = true, blockId = blockId, clientId = macClientId)
    }

    override suspend fun fetchActions(query: String): Result<ActionsResponse> {
        val q = query.trim().lowercase()
        val filtered =
            if (q.isEmpty()) {
                ALLOWLISTED_DIRECT_ACTIONS
            } else {
                ALLOWLISTED_DIRECT_ACTIONS.filter {
                    it.label.lowercase().contains(q) ||
                        it.name.lowercase().contains(q) ||
                        it.description.lowercase().contains(q)
                }
            }
        return Result.success(
            ActionsResponse(ok = true, clientLabel = hostLabel, actions = filtered),
        )
    }

    override suspend fun performAction(
        action: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Boolean,
    ): Result<ActionPerformResponse> = runCatching {
        val item =
            ALLOWLISTED_DIRECT_ACTIONS.firstOrNull { it.name == action }
                ?: throw RexApiException(403, "verb_not_allowed", "Action '$action' not allowed.")
        if (item.destructive && !confirmed) {
            throw RexApiException(409, "confirm_required", "Confirm before running '$action'.")
        }
        rpc(
            "client.perform",
            buildJsonObject {
                put("action", action)
                sessionId?.let { put("session_id", it) }
                windowId?.let { put("window_id", it) }
                blockId?.let { put("block_id", it) }
            },
        )
        ActionPerformResponse(ok = true, action = action, performedAt = Instant.now().toString())
    }

    private fun buildShellBlockSpec(cwd: String?, preset: AgentKind?): JsonObject =
        buildJsonObject {
            put("flavor", "com.superlogical.terminal.shell")
            val cleanCwd = cwd?.trim()?.takeIf { it.isNotEmpty() }
            val initialInput = preset?.takeIf { it != AgentKind.SHELL }?.let { "${it.wire}\n" }
            if (cleanCwd != null || initialInput != null) {
                put(
                    "options",
                    buildJsonObject {
                        if (cleanCwd != null) put("cwd", cleanCwd)
                        if (initialInput != null) {
                            put("login", true)
                            put("initial_input", initialInput)
                        }
                    },
                )
            }
        }

    private fun extractCreatedIds(
        payload: JsonObject,
        fallbackSessionId: String = "",
        fallbackWindowId: String = "",
    ): CreateBlockResponse {
        val firstWin = runCatching {
            payload["initial_windows"]?.jsonArray?.firstOrNull()?.jsonObject
        }
            .getOrNull()
        val sessionId =
            payload["session_id"]?.jsonPrimitive?.content
                ?: runCatching {
                    payload["session"]?.jsonObject?.get("session_id")?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: fallbackSessionId
        val windowId =
            payload["window_id"]?.jsonPrimitive?.content
                ?: runCatching {
                    payload["window"]?.jsonObject?.get("window_id")?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: firstWin?.get("window_id")?.jsonPrimitive?.content
                ?: fallbackWindowId
        val blockId =
            payload["block_id"]?.jsonPrimitive?.content
                ?: runCatching {
                    payload["block"]?.jsonObject?.get("block_id")?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: runCatching {
                    payload["block_ids"]?.jsonArray?.firstOrNull()?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: runCatching {
                    firstWin?.get("block_ids")?.jsonArray?.firstOrNull()?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: runCatching {
                    payload["created_block_ids"]?.jsonArray?.firstOrNull()?.jsonPrimitive?.content
                }
                    .getOrNull()
                ?: ""
        return CreateBlockResponse(
            ok = true,
            sessionId = sessionId,
            windowId = windowId,
            blockId = blockId,
        )
    }

    override suspend fun createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind?,
        backend: String?,
    ): Result<CreateBlockResponse> = runCatching {
        val blockSpec = buildShellBlockSpec(cwd, preset)
        val resp =
            rpc(
                "session.create",
                buildJsonObject {
                    label?.takeIf { it.isNotBlank() }?.let { put("label", it) }
                    put(
                        "initial_windows",
                        buildJsonArray {
                            add(
                                buildJsonObject {
                                    put("layout", buildJsonObject { put("block", blockSpec) })
                                },
                            )
                        },
                    )
                },
            )
        val created = extractCreatedIds(resp.payload)
        if (created.sessionId.isNotBlank()) {
            runCatching {
                rpc("session.attach", buildJsonObject { put("session_id", created.sessionId) })
            }
        }
        bootstrapAndEnrich()
        created
    }

    override suspend fun createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> = runCatching {
        val blockSpec = buildShellBlockSpec(cwd, preset)
        val resp =
            rpc(
                "session.new_window",
                buildJsonObject {
                    put("session_id", sessionId)
                    label?.takeIf { it.isNotBlank() }?.let { put("window_label", it) }
                    put("layout", buildJsonObject { put("block", blockSpec) })
                    put("focus", false)
                },
            )
        bootstrapAndEnrich()
        extractCreatedIds(resp.payload, fallbackSessionId = sessionId)
    }

    override suspend fun splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind?,
    ): Result<CreateBlockResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        val blockSpec = buildShellBlockSpec(cwd ?: block.cwd.takeIf { it.isNotBlank() }, preset)
        val wireDirection = if (direction == "right") "horizontal" else "vertical"
        val resp =
            rpc(
                "session.new_split",
                buildJsonObject {
                    put("session_id", block.sessionId)
                    put("anchor_id", blockId)
                    put("direction", wireDirection)
                    put("side", "after")
                    put("layout", buildJsonObject { put("block", blockSpec) })
                    put("focus", false)
                },
            )
        bootstrapAndEnrich()
        extractCreatedIds(
            resp.payload,
            fallbackSessionId = block.sessionId,
            fallbackWindowId = block.windowId,
        )
    }

    override suspend fun closeBlock(
        blockId: String,
        confirmed: Boolean,
    ): Result<ClosePaneResponse> = runCatching {
        val block =
            cachedBlocks[blockId]
                ?: throw RexApiException(404, "not_found", "Unknown block $blockId")
        if (block.state.isActiveForCloseGuard && !confirmed) {
            throw RexApiException(
                409,
                "confirm_required",
                "Confirm before closing an active pane.",
            )
        }
        rpc(
            "block.close",
            buildJsonObject {
                put("session_id", block.sessionId)
                put("block_id", blockId)
            },
        )
        cachedBlocks.remove(blockId)
        val remainingInSession = cachedBlocks.values.count { it.sessionId == block.sessionId }
        emitSnapshot()
        ClosePaneResponse(
            ok = true,
            blockId = blockId,
            emptySessionRemaining = remainingInSession == 0,
        )
    }

    override suspend fun search(
        query: String,
        scope: SearchScope,
        limit: Int,
    ): Result<SearchResponse> {
        val q = query.trim().lowercase()
        val hits =
            if (q.isEmpty()) {
                emptyList()
            } else {
                cachedBlocks.values
                    .mapNotNull { b -> scoreRosterMatch(b, q) }
                    .sortedByDescending { it.score }
                    .take(limit)
            }
        return Result.success(
            SearchResponse(ok = true, query = query, scope = "roster", rosterHits = hits),
        )
    }

    // Optional direct Bosun realtime token/place fetch over tailnet :8496 when reachable.

    override suspend fun fetchVoicePlace(): Result<VoicePlaceState> = bosunGet("/voice/place")

    override suspend fun fetchVoiceToken(
        device: String,
        kind: String,
    ): Result<VoiceTokenResponse> {
        val d = URLEncoder.encode(device, StandardCharsets.UTF_8.name())
        val k = URLEncoder.encode(kind, StandardCharsets.UTF_8.name())
        return bosunGet("/lk-token?device=$d&kind=$k")
    }

    override suspend fun claimVoice(): Result<VoiceClaimResponse> =
        withContext(Dispatchers.IO) {
            val claim = bosunPost<VoiceClaimResponse>("/voice/claim", "{}")
            if (
                claim.isFailure && (claim.exceptionOrNull() as? RexApiException)?.httpStatus == 404
            ) {
                bosunPost("/wake", "{}")
            } else {
                claim
            }
        }

    override suspend fun attachVoice(request: VoiceAttachRequest): Result<VoiceAttachResponse> =
        Result.success(
            VoiceAttachResponse(
                ok = false,
                status = BosunAttachStatus.FAILED,
                mode = request.mode,
                message = "Session-bound bosun attach requires Bridge mode.",
            ),
        )

    override suspend fun stopAgentVoice(
        blockId: String?,
        confirmed: Boolean,
    ): Result<VoiceStopAgentResponse> {
        if (!confirmed) {
            return Result.failure(
                RexApiException(409, "confirm_required", "Confirm before sending Esc to agent."),
            )
        }
        val target =
            blockId ?: return Result.failure(RexApiException(400, "invalid_request", "No block"))
        return sendKey(target, NamedKey.ESCAPE).map {
            VoiceStopAgentResponse(ok = true, blockId = target, message = "Sent Esc directly.")
        }
    }

    private suspend inline fun <reified T> bosunGet(path: String): Result<T> =
        withContext(Dispatchers.IO) {
            try {
                if (bosunBase.isBlank()) {
                    return@withContext Result.failure(
                        RexApiException(503, "bosun_unavailable", "Bosun URL not configured."),
                    )
                }
                val req = Request.Builder().url("$bosunBase$path").get().build()
                httpClient.newCall(req).execute().use { resp ->
                    val raw = resp.body?.string().orEmpty()
                    if (!resp.isSuccessful) {
                        return@withContext Result.failure(
                            RexApiException(
                                resp.code,
                                "bosun_http_${resp.code}",
                                "HTTP ${resp.code}",
                            ),
                        )
                    }
                    Result.success(RexJson.decodeFromString<T>(raw))
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                Result.failure(t)
            }
        }

    private suspend inline fun <reified T> bosunPost(path: String, json: String): Result<T> =
        withContext(Dispatchers.IO) {
            try {
                if (bosunBase.isBlank()) {
                    return@withContext Result.failure(
                        RexApiException(503, "bosun_unavailable", "Bosun URL not configured."),
                    )
                }
                val req =
                    Request.Builder()
                        .url("$bosunBase$path")
                        .post(json.toRequestBody(JSON_MEDIA_TYPE))
                        .build()
                httpClient.newCall(req).execute().use { resp ->
                    val raw = resp.body?.string().orEmpty()
                    if (!resp.isSuccessful) {
                        return@withContext Result.failure(
                            RexApiException(
                                resp.code,
                                "bosun_http_${resp.code}",
                                "HTTP ${resp.code}",
                            ),
                        )
                    }
                    Result.success(RexJson.decodeFromString<T>(raw))
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                Result.failure(t)
            }
        }

    private fun parseProcessNode(obj: JsonObject?): ProcessNode? {
        if (obj == null) return null
        val pid = obj["pid"]?.jsonPrimitive?.intOrNull ?: return null
        return ProcessNode(
            pid = pid,
            name = obj["name"]?.jsonPrimitive?.content.orEmpty(),
            argv0 = obj["argv0"]?.jsonPrimitive?.content.orEmpty(),
            path = obj["path"]?.jsonPrimitive?.content?.takeIf { it != "null" },
            cwd = obj["cwd"]?.jsonPrimitive?.content?.takeIf { it != "null" },
        )
    }

    private fun parseProcessInfo(obj: JsonObject): ProcessInfo {
        val ancestors = runCatching {
            obj["ancestors"]?.jsonArray
        }
            .getOrNull()
            ?.mapNotNull { parseProcessNode(runCatching { it.jsonObject }.getOrNull()) }
            .orEmpty()
        return ProcessInfo(
            lastExit = obj["last_exit"]?.jsonPrimitive?.intOrNull,
            home = obj["home"]?.jsonPrimitive?.content?.takeIf { it != "null" },
            child = parseProcessNode(runCatching { obj["child"]?.jsonObject }.getOrNull()),
            foreground =
                parseProcessNode(runCatching { obj["foreground"]?.jsonObject }.getOrNull()),
            ancestors = ancestors,
        )
    }

    private fun parsePorts(obj: JsonObject): List<ListeningPort> {
        val arr = runCatching { obj["ports"]?.jsonArray }.getOrNull() ?: return emptyList()
        return arr.mapNotNull { elem ->
            val pObj = runCatching { elem.jsonObject }.getOrNull() ?: return@mapNotNull null
            val port = pObj["port"]?.jsonPrimitive?.intOrNull ?: return@mapNotNull null
            ListeningPort(
                port = port,
                protocol = pObj["protocol"]?.jsonPrimitive?.content ?: "tcp",
                address = pObj["address"]?.jsonPrimitive?.content ?: "127.0.0.1",
                pid = pObj["pid"]?.jsonPrimitive?.intOrNull ?: 0,
                processName = pObj["process_name"]?.jsonPrimitive?.content.orEmpty(),
                url = HostUrls.macPortUrl(port, preferences?.bridgeUrl.orEmpty(), baseUrl),
            )
        }
    }

    private fun parseModes(obj: JsonObject): TerminalModes =
        TerminalModes(
            bracketedPaste2004 =
                obj["bracketed_paste"]?.jsonPrimitive?.booleanOrNull
                    ?: obj["mode_2004"]?.jsonPrimitive?.booleanOrNull
                    ?: true,
            altScreen = obj["alt_screen"]?.jsonPrimitive?.booleanOrNull ?: false,
            applicationCursor = obj["application_cursor"]?.jsonPrimitive?.booleanOrNull ?: false,
            focusEvents = obj["focus_events"]?.jsonPrimitive?.booleanOrNull ?: false,
            mouseTracking = obj["mouse_tracking"]?.jsonPrimitive?.booleanOrNull ?: false,
            kittyKeyboard = obj["kitty_keyboard"]?.jsonPrimitive?.booleanOrNull ?: false,
        )

    private fun parseSize(obj: JsonObject): TerminalSize =
        TerminalSize(
            cols = obj["cols"]?.jsonPrimitive?.intOrNull ?: 120,
            rows = obj["rows"]?.jsonPrimitive?.intOrNull ?: 40,
            cellWidthPx = obj["cell_width_px"]?.jsonPrimitive?.intOrNull ?: 7,
            cellHeightPx = obj["cell_height_px"]?.jsonPrimitive?.intOrNull ?: 14,
        )

    private fun inferAgent(app: String): AgentKind {
        val lower = app.lowercase()
        return when {
            lower.contains("claude") -> AgentKind.CLAUDE
            lower.contains("codex") -> AgentKind.CODEX
            lower.contains("agy") || lower.contains("antigravity") -> AgentKind.AGY
            else -> AgentKind.SHELL
        }
    }

    companion object {
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()

        private val ALLOWLISTED_DIRECT_ACTIONS =
            listOf(
                RexActionItem(
                    name = "session.select",
                    category = "session",
                    label = "Show session on Mac",
                    description = "Focuses this pane inside Rex.app on Mac.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "session.new_window",
                    category = "session",
                    label = "New window in session",
                    description = "Creates a new terminal window in the active session.",
                    requiresBlock = false,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.split.right",
                    category = "pane",
                    label = "Split pane right",
                    description = "Opens a horizontal split next to this pane.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.split.down",
                    category = "pane",
                    label = "Split pane down",
                    description = "Opens a vertical split below this pane.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.zoom.toggle",
                    category = "pane",
                    label = "Toggle pane zoom",
                    description = "Expands or restores the pane on Mac.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.equalize",
                    category = "pane",
                    label = "Equalize split sizes",
                    description = "Resets tiled split proportions.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.scroll.bottom",
                    category = "pane",
                    label = "Jump Mac pane to bottom",
                    description = "Scrolls the desktop viewport to the latest line.",
                    requiresBlock = true,
                    destructive = false,
                ),
                RexActionItem(
                    name = "pane.close",
                    category = "pane",
                    label = "Close pane",
                    description = "Terminates the terminal block (requires confirmation).",
                    requiresBlock = true,
                    destructive = true,
                ),
            )

        fun defaultDirectClient(): OkHttpClient =
            OkHttpClient.Builder()
                .connectTimeout(6, TimeUnit.SECONDS)
                .readTimeout(0, TimeUnit.MILLISECONDS)
                .writeTimeout(15, TimeUnit.SECONDS)
                .pingInterval(20, TimeUnit.SECONDS)
                .build()
    }
}

internal fun scoreRosterMatch(block: BlockSummary, queryLower: String): RosterSearchHit? {
    val candidates =
        listOf(
            Triple("title", block.title, 100.0),
            Triple("branch", block.branch.orEmpty(), 85.0),
            Triple("repo", block.repo.orEmpty(), 80.0),
            Triple("session", "${block.sessionLabel} ${block.windowLabel}", 70.0),
            Triple("port", block.ports.joinToString(" ") { ":$it" }, 75.0),
            Triple("lastWords", block.lastWords, 50.0),
        )
    for ((field, value, weight) in candidates) {
        if (value.isBlank()) continue
        val idx = value.lowercase().indexOf(queryLower)
        if (idx >= 0) {
            val bonus = if (idx == 0) 20.0 else 0.0
            return RosterSearchHit(
                blockId = block.blockId,
                sessionId = block.sessionId,
                title = block.title,
                sessionLabel = block.sessionLabel,
                windowLabel = block.windowLabel,
                agent = block.agent,
                state = block.state,
                branch = block.branch,
                ports = block.ports,
                matchField = field,
                snippet = value.take(140),
                score = weight + bonus - idx * 0.1,
            )
        }
    }
    return null
}
