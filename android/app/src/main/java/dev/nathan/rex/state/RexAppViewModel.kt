package dev.nathan.rex.state

import android.app.Application
import android.content.Intent
import android.net.Uri
import android.os.SystemClock
import androidx.compose.runtime.Immutable
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.nathan.rex.data.RexPreferences
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BackendFilter
import dev.nathan.rex.model.BlockDetailResponse
import dev.nathan.rex.model.BlockMeta
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.DEFAULT_BRIDGE_EMULATOR_URL
import dev.nathan.rex.model.DEFAULT_BRIDGE_TAILNET_URL
import dev.nathan.rex.model.DEFAULT_DIRECT_REX_URL
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.DiffResponse
import dev.nathan.rex.model.HomeView
import dev.nathan.rex.model.MetaPatchRequest
import dev.nathan.rex.model.PromptAnswerRequest
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PulseFilter
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.RexActionItem
import dev.nathan.rex.model.RexApiException
import dev.nathan.rex.model.RosterSearchHit
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.SendRequest
import dev.nathan.rex.model.SettingsSection
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.model.TAILSCALE_PACKAGE
import dev.nathan.rex.model.ThemeId
import dev.nathan.rex.model.TranscriptSearchHit
import dev.nathan.rex.model.TranscriptTurn
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.transport.BridgeTransport
import dev.nathan.rex.transport.ConnectionPhase
import dev.nathan.rex.transport.ConnectionStatus
import dev.nathan.rex.transport.DemoOfflineTransport
import dev.nathan.rex.transport.DirectRexTransport
import dev.nathan.rex.transport.NamedKey
import dev.nathan.rex.transport.RexTransport
import dev.nathan.rex.transport.TerminalStreamEvent
import dev.nathan.rex.transport.TransportEvent
import dev.nathan.rex.voice.BosunLiveKitEngine
import dev.nathan.rex.voice.DemoVoiceEngine
import dev.nathan.rex.voice.OnDeviceSpeechController
import dev.nathan.rex.voice.VoiceEngine
import dev.nathan.rex.voice.VoiceUiState
import dev.nathan.rex.voice.VoiceWarningItem
import dev.nathan.rex.vt.VtSession
import dev.nathan.rex.vt.VtSnapshot
import dev.nathan.rex.watch.PromptWatchService
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

sealed interface ComposerBanner {
    data object None : ComposerBanner

    data class InputBusy(val draftPreview: String?, val pendingText: String) : ComposerBanner

    data class Mode2004Off(val pendingText: String) : ComposerBanner

    data class AgentBlocked(val message: String) : ComposerBanner

    data class Error(val code: String, val message: String) : ComposerBanner
}

@Immutable
data class HealthCheckResult(
    val ok: Boolean,
    val summary: String,
)

@Immutable
data class RexUiState(
    val themeId: ThemeId = ThemeId.CHARCOAL,
    val transportMode: TransportMode = TransportMode.BRIDGE,
    val bridgeUrl: String = DEFAULT_BRIDGE_TAILNET_URL,
    val directRexUrl: String = DEFAULT_DIRECT_REX_URL,
    val bosunDirectUrl: String = "",
    val bosunDeviceId: String = "pixel-app",
    val pushToTalkDefault: Boolean = false,
    val promptWatchEnabled: Boolean = true,
    val liveChipEnabled: Boolean = true,
    val connection: ConnectionStatus = ConnectionStatus(),
    val supportsTranscripts: Boolean = true,
    val supportsGitDiff: Boolean = true,
    val supportsTranscriptSearch: Boolean = true,
    val supportsServerPrompts: Boolean = true,
    val snapshot: StateSnapshot = StateSnapshot(),
    val homeView: HomeView = HomeView.PULSE,
    val activeFilter: PulseFilter = PulseFilter.ALL,
    val activeAgents: Set<AgentKind> = emptySet(),
    val activeSessionIds: Set<String> = emptySet(),
    val backendFilter: BackendFilter = BackendFilter.ALL,
    val collapsedSections: Set<String> = emptySet(),
    val selectedBlockId: String? = null,
    /** Text or files from another app's share sheet, until a session is picked for them. */
    val pendingShare: SharedPayload? = null,
    val detailTab: DetailTab = DetailTab.STREAM,
    val showSearch: Boolean = false,
    val showSettings: Boolean = false,
    val settingsSection: SettingsSection? = null,
    val showVoiceSheet: Boolean = false,
    val showHostSheet: Boolean = false,
    val showNewSessionSheet: Boolean = false,
    val highlightedBlockId: String? = null,
    // Detail tab state (keyed by full UUIDv7 blockId).
    val transcriptsByBlock: Map<String, List<TranscriptTurn>> = emptyMap(),
    val detailsByBlock: Map<String, BlockDetailResponse> = emptyMap(),
    val diffsByBlock: Map<String, DiffResponse> = emptyMap(),
    val actions: List<RexActionItem> = emptyList(),
    val actionQuery: String = "",
    // VT output deliberately lives OUTSIDE this state (see RexAppViewModel.vtSnapshot) so PTY
    // bytes recompose the terminal view only, never the root.
    val terminalFitMode: Boolean = false,
    /** The take in [terminalFitMode] came from raising the keyboard, so leaving gives it back. */
    val terminalFitByKeyboard: Boolean = false,
    val terminalFontSp: Float = 12.5f,
    val terminalWrapLines: Boolean = true,
    val quickKeysExpanded: Boolean = true,
    val openOnTerminal: Boolean = true,
    /** The Terminal tab's keyboard types straight into the terminal instead of a message box. */
    val terminalDirectTyping: Boolean = true,
    val terminalKeyboardSuggestions: Boolean = true,
    /** Raising the terminal's keyboard takes the session and fits it to the phone. */
    val terminalAutoFit: Boolean = true,
    val ctrlHold: ModifierHold = ModifierHold.OFF,
    val altHold: ModifierHold = ModifierHold.OFF,
    // Composer state — drafts strictly keyed by FULL blockId, NEVER auto-sent!
    val draftsByBlock: Map<String, String> = emptyMap(),
    val isSending: Boolean = false,
    val composerBanner: ComposerBanner = ComposerBanner.None,
    val isDictating: Boolean = false,
    val dictationPartial: String = "",
    val isSpeakingTts: Boolean = false,
    // Prompt confirm anti-thumb-shift machine.
    val promptConfirm: PromptConfirmState = PromptConfirmState(),
    // Search state.
    val searchQuery: String = "",
    val searchScope: SearchScope = SearchScope.ALL,
    val isSearching: Boolean = false,
    val searchElapsedMs: Long = 0,
    val searchCapped: Boolean = false,
    val rosterHits: List<RosterSearchHit> = emptyList(),
    val transcriptHits: List<TranscriptSearchHit> = emptyList(),
    // Voice state (starts strictly OFF!).
    val voice: VoiceUiState = VoiceUiState(),
    // Feedback & settings diagnostics.
    val toastMessage: String? = null,
    val healthCheckResult: HealthCheckResult? = null,
    val isTestingHealth: Boolean = false,
    val pendingCloseBlockId: String? = null,
    val pendingDestructiveAction: RexActionItem? = null,
) {
    val selectedBlock: BlockSummary?
        get() = selectedBlockId?.let { id -> snapshot.blocks.firstOrNull { it.blockId == id } }

    val hasActiveFilters: Boolean
        get() =
            activeFilter != PulseFilter.ALL ||
                activeAgents.isNotEmpty() ||
                activeSessionIds.isNotEmpty() ||
                backendFilter != BackendFilter.ALL

    /** Herdr chrome (source pills, `All | Rex | Herdr`) shows only when Herdr is in play. */
    val showHerdrChrome: Boolean
        get() =
            snapshot.host.herdrConnected == true ||
                connection.herdrConnected == true ||
                snapshot.blocks.any { it.isHerdr }

    val filteredBlocks: List<BlockSummary>
        get() =
            snapshot.blocks.filter { block ->
                activeFilter.matches(block) &&
                    backendFilter.matches(block) &&
                    (activeAgents.isEmpty() || block.agent in activeAgents) &&
                    (activeSessionIds.isEmpty() || block.sessionId in activeSessionIds)
            }
}

/** Bytes for one block's terminal on the live-typing stream, stamped by [LiveTypingGate]. */
private data class TerminalInput(val blockId: String, val data: String, val stamp: Int)

/** At most one "typing did not go through" toast in this long, however many keys fail. */
private const val TYPING_NOTICE_GAP_MS = 3_000L

class RexAppViewModel(application: Application) : AndroidViewModel(application) {
    private val prefs = RexPreferences(application)
    private val speech = OnDeviceSpeechController(application)
    private val streamIdGen = AtomicInteger(1)
    private val rosterStore = RosterStore(viewModelScope)
    private val activeVtSession = MutableStateFlow<VtSession?>(null)

    /** Terminal output for the open block, isolated from [uiState] (A4). */
    @OptIn(ExperimentalCoroutinesApi::class)
    val vtSnapshot: StateFlow<VtSnapshot> =
        activeVtSession
            .flatMapLatest { session -> session?.snapshot ?: flowOf(VtSnapshot()) }
            .stateIn(viewModelScope, SharingStarted.Eagerly, VtSnapshot())

    /** Focused roster slices for screens that only need part of the roster (A7). */
    val rosterOrder: StateFlow<List<String>> = rosterStore.order
    val rosterById: StateFlow<Map<String, BlockSummary>> = rosterStore.byId

    private var transport: RexTransport
    private var voiceEngine: VoiceEngine

    private val uploader =
        AttachmentUploader(
            scope = viewModelScope,
            resolver = application.contentResolver,
            transportProvider = { transport },
            onUploaded = ::appendUploadedPath,
        )

    /** Composer attachment chips per block, isolated from [uiState] like [vtSnapshot]. */
    val attachments: StateFlow<Map<String, List<ComposerAttachment>>> = uploader.attachments

    /** Live typing and its key bar keys, one ordered stream so nothing overtakes a keystroke. */
    private val terminalInputQueue = Channel<TerminalInput>(Channel.UNLIMITED)
    private val typingGate = LiveTypingGate()
    private var lastTypingNoticeMs = 0L

    private val _liveTypingEvents = MutableSharedFlow<LiveTypingEvent>(extraBufferCapacity = 16)

    /** Tells the open Terminal tab's keyboard to forget what it typed. */
    val liveTypingEvents: SharedFlow<LiveTypingEvent> = _liveTypingEvents.asSharedFlow()

    private var transportJobs = ArrayList<Job>()
    private var voiceJob: Job? = null
    private var searchJob: Job? = null
    private var toastJob: Job? = null
    private var activeTerminalStreamId: Int? = null
    private var activeTerminalBlockId: String? = null
    private var activeTranscriptBlockId: String? = null
    private var attentionCycleIndex = 0

    // Tracks pending deep-link block navigation until the first snapshot arrives.
    private var pendingRouteBlockId: String? = null
    private var pendingRouteTab: DetailTab? = null
    private var lastDemoBridgeFallbackAttempted = false

    private val _uiState =
        MutableStateFlow(
            RexUiState(
                themeId = prefs.themeId,
                transportMode = prefs.transportMode,
                bridgeUrl = prefs.bridgeUrl,
                directRexUrl = prefs.directRexUrl,
                bosunDirectUrl = prefs.bosunDirectUrl,
                bosunDeviceId = prefs.bosunDeviceId,
                pushToTalkDefault = prefs.pushToTalkDefault,
                promptWatchEnabled = prefs.promptWatchEnabled,
                liveChipEnabled = prefs.liveChipEnabled,
                collapsedSections = prefs.getCollapsedSections(),
                terminalFontSp = prefs.terminalFontSp,
                terminalWrapLines = prefs.terminalWrapLines,
                quickKeysExpanded = prefs.quickKeysExpanded,
                openOnTerminal = prefs.openOnTerminal,
                terminalDirectTyping = prefs.terminalDirectTyping,
                terminalKeyboardSuggestions = prefs.terminalKeyboardSuggestions,
                terminalAutoFit = prefs.terminalAutoFit,
                draftsByBlock = prefs.allDrafts(),
            ),
        )
    val uiState: StateFlow<RexUiState> = _uiState.asStateFlow()

    init {
        viewModelScope.launch {
            for (input in terminalInputQueue) {
                deliverTerminalInput(input)
            }
        }
        viewModelScope.launch {
            var prevById: Map<String, BlockSummary> = emptyMap()
            rosterStore.snapshot.collect { snap ->
                prevById = applyRosterSnapshot(snap, prevById)
            }
        }
        transport = createTransport(prefs.transportMode, prefs.bridgeUrl, prefs.directRexUrl)
        voiceEngine = createVoiceEngine(prefs.transportMode == TransportMode.DEMO)
        attachTransport(transport)
        attachVoiceEngine(voiceEngine)
        transport.start()

        viewModelScope.launch {
            speech.isDictating.collect { active ->
                _uiState.update { it.copy(isDictating = active) }
            }
        }
        viewModelScope.launch {
            speech.isSpeakingTts.collect { speaking ->
                _uiState.update { it.copy(isSpeakingTts = speaking) }
            }
        }

        // Looks for the phone's Gemini speech model. Presses use the system recognizer until it
        // is there, and on phones that never get it.
        speech.prepareDictation(::showToast)
    }

    fun onAppForeground() {
        // Only arm WS wake pong check. NEVER auto-send drafts or auto-claim Bosun voice!
        transport.onAppForeground()

        // The watch's own notification can turn it off; pick that up, and start it if it is due.
        _uiState.update { it.copy(promptWatchEnabled = prefs.promptWatchEnabled) }
        PromptWatchService.sync(getApplication())
    }

    fun applyLaunchIntent(intent: Intent?) {
        val shared = SharedPayloads.fromIntent(intent)

        if (shared != null) {
            _uiState.update { it.copy(pendingShare = shared) }
            return
        }

        val cmd = DeepLinkRouter.fromIntent(intent) ?: return

        cmd.themeId?.let { setTheme(it, persist = true) }

        val wantsDemo = cmd.demoMode == true
        val bridgeOverride = cmd.bridgeUrl
        if (wantsDemo && bridgeOverride == null) {
            switchTransport(TransportMode.DEMO, persist = false)
        } else if (bridgeOverride != null) {
            lastDemoBridgeFallbackAttempted = false
            _uiState.update { it.copy(bridgeUrl = bridgeOverride) }
            switchTransport(
                mode = TransportMode.BRIDGE,
                bridgeUrlOverride = bridgeOverride,
                forceDemoVoice = wantsDemo,
                persist = false,
            )
            if (wantsDemo) {
                // If caller launched with rex_demo=true + bridge URL while demo bridge isn't up,
                // probe briefly and fall back cleanly to bundled offline fixtures so QA stays
                // green.
                viewModelScope.launch {
                    val health = transport.checkHealth()
                    if (health.isFailure && !lastDemoBridgeFallbackAttempted) {
                        lastDemoBridgeFallbackAttempted = true
                        switchTransport(TransportMode.DEMO, persist = false)
                        showToast("Demo bridge unreachable — using offline fixtures")
                    }
                }
            }
        } else if (cmd.demoMode == false && _uiState.value.transportMode == TransportMode.DEMO) {
            switchTransport(TransportMode.BRIDGE, persist = false)
        }

        if (cmd.filter != null || cmd.agents != null || cmd.sessionId != null) {
            _uiState.update { cur ->
                cur.copy(
                    activeFilter = cmd.filter ?: cur.activeFilter,
                    activeAgents = cmd.agents ?: cur.activeAgents,
                    activeSessionIds = cmd.sessionId?.let { setOf(it) } ?: cur.activeSessionIds,
                )
            }
        }

        when (cmd.route) {
            "pulse" -> {
                closeDetailAndModals()
                _uiState.update { it.copy(homeView = HomeView.PULSE) }
            }

            "spaces" -> {
                closeDetailAndModals()
                _uiState.update { it.copy(homeView = HomeView.SPACES) }
            }

            "session" -> {
                val targetId = cmd.blockId ?: _uiState.value.snapshot.blocks.firstOrNull()?.blockId
                if (targetId != null) {
                    _uiState.update { it.copy(showSearch = false, showSettings = false) }
                    if (_uiState.value.snapshot.blocks.any { it.blockId == targetId }) {
                        pendingRouteBlockId = null
                        pendingRouteTab = null
                        openBlock(targetId, explicitTab = cmd.tab)
                    } else {
                        // Defer resource fetches until the initial WS snapshot delivers this block
                        // so cold deep-link launches don't fire duplicate REST/WS requests.
                        pendingRouteBlockId = targetId
                        pendingRouteTab = cmd.tab
                    }
                }
            }

            "search" -> {
                _uiState.update {
                    it.copy(
                        showSearch = true,
                        showSettings = false,
                        searchScope = cmd.searchScope ?: it.searchScope,
                    )
                }
                if (cmd.query != null) {
                    onSearchQueryChange(cmd.query, immediate = true)
                }
            }

            "settings" -> {
                _uiState.update {
                    it.copy(
                        showSettings = true,
                        showSearch = false,
                        settingsSection = cmd.settingsSection,
                    )
                }
            }

            "voice" -> {
                // SAFETY: Display Voice Sheet UI ONLY — NEVER auto-connect or claim bosun.active!
                cmd.voiceMode?.let { mode ->
                    val targetBlock =
                        cmd.blockId?.let { id ->
                            _uiState.value.snapshot.blocks.firstOrNull { it.blockId == id }
                        }
                    if (mode == VoiceMode.SESSION && targetBlock != null) {
                        voiceEngine.setMode(
                            mode,
                            targetBlock.blockId,
                            targetBlock.sessionId,
                            targetBlock.title,
                        )
                    } else {
                        voiceEngine.setMode(mode, null, null, null)
                    }
                }
                _uiState.update { it.copy(showVoiceSheet = true) }
            }
        }

        cmd.voiceSheetOpen?.let { open ->
            _uiState.update { it.copy(showVoiceSheet = open) }
        }
    }

    private fun closeDetailAndModals() {
        detachActiveBlockStreams()
        _uiState.update {
            it.copy(
                selectedBlockId = null,
                showSearch = false,
                showSettings = false,
                showHostSheet = false,
                composerBanner = ComposerBanner.None,
            )
        }
    }

    private fun createTransport(
        mode: TransportMode,
        bridgeUrl: String,
        directRexUrl: String,
    ): RexTransport =
        when (mode) {
            TransportMode.DEMO ->
                DemoOfflineTransport.fromAssets(getApplication<Application>().assets)
            TransportMode.DIRECT ->
                DirectRexTransport(
                    rawBaseUrl = directRexUrl,
                    bosunDirectUrl = prefs.bosunDirectUrl,
                    preferences = prefs,
                )
            TransportMode.BRIDGE -> BridgeTransport(rawBaseUrl = bridgeUrl)
        }

    private fun createVoiceEngine(useDemo: Boolean): VoiceEngine =
        if (useDemo) {
            val captions = (transport as? DemoOfflineTransport)?.initialVoiceCaptions.orEmpty()
            DemoVoiceEngine(
                initialCaptions = captions,
                initialDeviceId = prefs.bosunDeviceId,
                initialPttDefault = prefs.pushToTalkDefault,
            )
        } else {
            BosunLiveKitEngine(
                context = getApplication(),
                transportProvider = { transport },
                deviceIdProvider = { prefs.bosunDeviceId },
                initialPttDefault = prefs.pushToTalkDefault,
                initialMode = prefs.defaultVoiceMode,
            )
        }

    fun switchTransport(
        mode: TransportMode,
        bridgeUrlOverride: String? = null,
        directUrlOverride: String? = null,
        forceDemoVoice: Boolean = false,
        persist: Boolean = true,
    ) {
        val nextBridge = (bridgeUrlOverride ?: _uiState.value.bridgeUrl).trim().trimEnd('/')
        val nextDirect = (directUrlOverride ?: _uiState.value.directRexUrl).trim().trimEnd('/')
        if (persist) {
            prefs.transportMode = mode
            prefs.bridgeUrl = nextBridge
            prefs.directRexUrl = nextDirect

            // The watch follows the saved bridge, never a launch override.
            PromptWatchService.sync(getApplication())
        }

        detachActiveBlockStreams()
        transportJobs.forEach { it.cancel() }
        transportJobs.clear()
        transport.stop()

        val nextTransport = createTransport(mode, nextBridge, nextDirect)
        transport = nextTransport

        val shouldUseDemoVoice = mode == TransportMode.DEMO || forceDemoVoice
        if (voiceEngine.state.value.isDemo != shouldUseDemoVoice) {
            voiceJob?.cancel()
            voiceEngine.disconnect()
            voiceEngine.release()
            voiceEngine = createVoiceEngine(shouldUseDemoVoice)
            attachVoiceEngine(voiceEngine)
        }

        _uiState.update {
            it.copy(
                transportMode = mode,
                bridgeUrl = nextBridge,
                directRexUrl = nextDirect,
                supportsTranscripts = nextTransport.supportsTranscripts,
                supportsGitDiff = nextTransport.supportsGitDiff,
                supportsTranscriptSearch = nextTransport.supportsTranscriptSearch,
                supportsServerPrompts = nextTransport.supportsServerPrompts,
                healthCheckResult = null,
                composerBanner = ComposerBanner.None,
            )
        }

        attachTransport(nextTransport)
        nextTransport.start()

        // Re-load detail data if a block was already open (never auto-sends drafts!).
        _uiState.value.selectedBlockId?.let { openBlockId ->
            openBlock(openBlockId, explicitTab = _uiState.value.detailTab)
        }
    }

    private fun attachTransport(t: RexTransport) {
        transportJobs += viewModelScope.launch {
            t.connectionStatus.collect { status ->
                val wasConnected = _uiState.value.connection.phase == ConnectionPhase.CONNECTED
                _uiState.update { it.copy(connection = status) }
                if (wasConnected && status.phase != ConnectionPhase.CONNECTED) {
                    // WS closed: the bridge drops our take; mirror it and release best-effort.
                    releaseTakenPty(toast = null)

                    // Keystrokes sent just before the drop may never have arrived.
                    if (typingGate.connectionChanged()) {
                        loseTypedText("Connection dropped: check the terminal line")
                    }
                }
            }
        }
        transportJobs += viewModelScope.launch {
            t.events.collect(::handleTransportEvent)
        }
        transportJobs += viewModelScope.launch {
            t.terminalEvents.collect(::handleTerminalEvent)
        }
    }

    private fun attachVoiceEngine(engine: VoiceEngine) {
        voiceJob?.cancel()
        voiceJob = viewModelScope.launch {
            engine.state.collect { vState ->
                _uiState.update { it.copy(voice = vState) }
            }
        }
    }

    private fun handleTransportEvent(event: TransportEvent) {
        val nowMs = SystemClock.elapsedRealtime()
        when (event) {
            is TransportEvent.Snapshot -> {
                val normalized = event.state
                rosterStore.replace(normalized)
                voiceEngine.onExternalVoicePlace(normalized.voice)

                // If running in live demo bridge mode, swap to DemoVoiceEngine automatically so
                // live Mac Bosun calls are never touched during demo sessions.
                if (normalized.mode == "demo" && !voiceEngine.state.value.isDemo) {
                    voiceJob?.cancel()
                    voiceEngine.disconnect()
                    voiceEngine.release()
                    voiceEngine = createVoiceEngine(useDemo = true)
                    attachVoiceEngine(voiceEngine)
                }

                pendingRouteBlockId?.let { pendingId ->
                    if (normalized.blocks.any { it.blockId == pendingId }) {
                        val tab = pendingRouteTab
                        pendingRouteBlockId = null
                        pendingRouteTab = null
                        openBlock(pendingId, explicitTab = tab)
                    }
                }
            }

            // Roster deltas are batched for 50 ms and deduplicated by RosterStore (A7).
            is TransportEvent.BlockUpsert -> rosterStore.upsert(event.revision, event.block)

            is TransportEvent.BlockRemoved -> {
                rosterStore.remove(event.revision, event.blockId)
                _uiState.update { cur ->
                    if (cur.selectedBlockId == event.blockId) cur.copy(selectedBlockId = null)
                    else cur
                }
            }

            is TransportEvent.SessionsChanged ->
                rosterStore.replaceSessions(event.revision, event.sessions)

            is TransportEvent.MetaUpdated ->
                rosterStore.updateMeta(event.revision, event.blockId, event.meta)

            is TransportEvent.TranscriptAppend -> {
                _uiState.update { cur ->
                    val existing = cur.transcriptsByBlock[event.blockId].orEmpty()
                    val existingIds = existing.mapTo(HashSet()) { it.turnId }
                    val appended = existing + event.turns.filter { it.turnId !in existingIds }
                    cur.copy(
                        transcriptsByBlock = cur.transcriptsByBlock + (event.blockId to appended),
                    )
                }
            }

            is TransportEvent.TranscriptUpdate -> {
                _uiState.update { cur ->
                    val existing = cur.transcriptsByBlock[event.blockId].orEmpty()
                    val updated =
                        if (existing.any { it.turnId == event.turn.turnId }) {
                            existing.map { if (it.turnId == event.turn.turnId) event.turn else it }
                        } else {
                            existing + event.turn
                        }
                    cur.copy(
                        transcriptsByBlock = cur.transcriptsByBlock + (event.blockId to updated),
                    )
                }
            }

            is TransportEvent.VoicePlaceUpdated -> voiceEngine.onExternalVoicePlace(event.voice)

            is TransportEvent.VoiceCaptionReceived -> voiceEngine.onExternalCaption(event.segment)

            is TransportEvent.VoiceWarning ->
                voiceEngine.onExternalWarning(
                    VoiceWarningItem(
                        code = event.code,
                        message = event.message,
                        blockId = event.blockId,
                        at = event.at,
                    ),
                )

            is TransportEvent.SearchRosterHit -> Unit
            is TransportEvent.SearchTranscriptHit -> Unit
            is TransportEvent.SearchDone -> Unit
            is TransportEvent.ProtocolError -> showToast("${event.code}: ${event.message}")
        }
    }

    private fun handleTerminalEvent(event: TerminalStreamEvent) {
        // VT bytes and Ready/Meta flow straight into the active VtSession (lossless, off-main);
        // the shared flow only surfaces errors here.
        if (event.blockId != activeTerminalBlockId || event.streamId != activeTerminalStreamId) {
            return
        }
        if (event is TerminalStreamEvent.Error) {
            showToast("Terminal: ${event.message}")
        }
    }

    /**
     * Folds a roster publication into [uiState]: runs once per 50 ms batch at most, and notes
     * prompts only for blocks whose instance actually changed.
     */
    private fun applyRosterSnapshot(
        snap: StateSnapshot,
        prevById: Map<String, BlockSummary>,
    ): Map<String, BlockSummary> {
        val nowMs = SystemClock.elapsedRealtime()
        val byId = rosterStore.byId.value
        _uiState.update { cur ->
            var pm = cur.promptConfirm
            for (b in snap.blocks) {
                if (b.prompt != null && prevById[b.blockId] !== b) {
                    pm = pm.noteSeen(b.prompt, nowMs)
                }
            }
            cur.copy(snapshot = snap, promptConfirm = pm)
        }

        watchTranscriptOnceItExists(prevById, byId)

        return byId
    }

    /**
     * The open session got its transcript after it was opened: a new agent had written nothing yet.
     * The bridge drops a subscription to a transcript that does not exist and ignores a second one,
     * so the dead one is let go before subscribing again.
     */
    private fun watchTranscriptOnceItExists(
        prevById: Map<String, BlockSummary>,
        byId: Map<String, BlockSummary>,
    ) {
        val blockId = _uiState.value.selectedBlockId ?: return
        val appeared = StreamStatus.transcriptAppeared(prevById[blockId], byId[blockId])

        if (!appeared || !transport.supportsTranscripts) {
            return
        }

        if (activeTranscriptBlockId == blockId) {
            transport.unsubscribeTranscript(blockId)
        }

        watchTranscript(blockId)
    }

    /** Subscribes to a block's transcript and loads what it holds so far. */
    private fun watchTranscript(blockId: String) {
        activeTranscriptBlockId = blockId
        transport.subscribeTranscript(blockId)

        viewModelScope.launch {
            transport.fetchTranscript(blockId).onSuccess { resp ->
                _uiState.update { cur ->
                    cur.copy(
                        transcriptsByBlock = cur.transcriptsByBlock + (blockId to resp.turns),
                    )
                }
            }
        }
    }

    // Navigation & Filtering.

    fun setHomeView(view: HomeView) {
        _uiState.update { it.copy(homeView = view) }
    }

    fun setBackendFilter(filter: BackendFilter) {
        _uiState.update { it.copy(backendFilter = filter) }
    }

    /**
     * App went to the background: a taken Herdr/Rex PTY is released so the Mac pane snaps back to
     * its own size (Take never resumes implicitly).
     */
    fun onAppBackground() {
        releaseTakenPty("Released PTY (app backgrounded)")
    }

    private fun releaseTakenPty(toast: String?) {
        val blockId = activeTerminalBlockId ?: return
        if (!_uiState.value.terminalFitMode) {
            return
        }
        _uiState.update { it.copy(terminalFitMode = false, terminalFitByKeyboard = false) }
        val owner = transport
        viewModelScope.launch {
            owner.ownBlock(blockId, take = false)
            toast?.let { showToast(it) }
        }
    }

    /**
     * The terminal's keyboard came up: take the session and fit it to the phone, unless the setting
     * is off or the session is already taken. A failed take leaves typing in Observe.
     */
    fun fitForTyping(blockId: String, cols: Int, rows: Int) {
        val state = _uiState.value
        val onTerminal =
            state.selectedBlockId == blockId &&
                state.detailTab == DetailTab.TERMINAL &&
                activeTerminalBlockId == blockId

        if (!state.terminalAutoFit || state.terminalFitMode || !onTerminal) {
            return
        }

        _uiState.update { it.copy(terminalFitMode = true, terminalFitByKeyboard = true) }

        val owner = transport
        viewModelScope.launch {
            owner.ownBlock(blockId, take = true, cols = cols, rows = rows).onFailure {
                _uiState.update { cur ->
                    if (cur.terminalFitByKeyboard && cur.selectedBlockId == blockId) {
                        cur.copy(terminalFitMode = false, terminalFitByKeyboard = false)
                    } else {
                        cur
                    }
                }
            }
        }
    }

    /** Gives back only a take the keyboard made; one tapped by hand stays. */
    private fun releaseKeyboardFit() {
        if (_uiState.value.terminalFitByKeyboard) {
            releaseTakenPty(toast = null)
        }
    }

    fun setFilter(filter: PulseFilter) {
        _uiState.update { it.copy(activeFilter = filter) }
    }

    fun toggleAgentFilter(agent: AgentKind) {
        _uiState.update { cur ->
            val next =
                if (agent in cur.activeAgents) {
                    cur.activeAgents - agent
                } else {
                    cur.activeAgents + agent
                }
            cur.copy(activeAgents = next)
        }
    }

    fun toggleSessionFilter(sessionId: String) {
        _uiState.update { cur ->
            val next =
                if (sessionId in cur.activeSessionIds) {
                    cur.activeSessionIds - sessionId
                } else {
                    cur.activeSessionIds + sessionId
                }
            cur.copy(activeSessionIds = next)
        }
    }

    fun clearFilters() {
        _uiState.update {
            it.copy(
                activeFilter = PulseFilter.ALL,
                activeAgents = emptySet(),
                activeSessionIds = emptySet(),
                backendFilter = BackendFilter.ALL,
            )
        }
    }

    fun toggleSectionCollapsed(sectionKey: String) {
        _uiState.update { cur ->
            val next =
                if (sectionKey in cur.collapsedSections) {
                    cur.collapsedSections - sectionKey
                } else {
                    cur.collapsedSections + sectionKey
                }
            prefs.setCollapsedSections(next)
            cur.copy(collapsedSections = next)
        }
    }

    /** Cycles through non-muted `blocked` blocks (falling back to `error` when none blocked). */
    fun jumpToNextAttention() {
        val targets = PulseRules.attentionTargets(_uiState.value.snapshot.blocks)
        if (targets.isEmpty()) {
            showToast("All clear — no panes waiting")
            return
        }
        val target = targets[attentionCycleIndex % targets.size]
        attentionCycleIndex = (attentionCycleIndex + 1) % targets.size
        _uiState.update { it.copy(highlightedBlockId = target.blockId) }
        openBlock(target.blockId)
    }

    fun openBlock(blockId: String, explicitTab: DetailTab? = null) {
        val block = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId }
        val hasStream = block?.hasTranscript == true && transport.supportsTranscripts
        val resolvedTab =
            when {
                explicitTab != null ->
                    if (explicitTab == DetailTab.STREAM && !transport.supportsTranscripts) {
                        DetailTab.TERMINAL
                    } else {
                        explicitTab
                    }
                hasStream && !_uiState.value.openOnTerminal -> DetailTab.STREAM
                else -> DetailTab.TERMINAL
            }

        val switchingBlock = activeTerminalBlockId != blockId
        if (switchingBlock) {
            detachActiveBlockStreams()

            // The next session's keyboard starts empty, so nothing from this one holds it back.
            typingGate.reset()
        }

        _uiState.update { cur ->
            var pm = cur.promptConfirm
            block?.prompt?.let { pm = pm.noteSeen(it, SystemClock.elapsedRealtime()) }
            cur.copy(
                selectedBlockId = blockId,
                detailTab = resolvedTab,
                showSearch = false,
                showSettings = false,
                terminalFitMode = false, // Watch mode ALWAYS default (Invariant 7)!
                terminalFitByKeyboard = false,
                ctrlHold = ModifierHold.OFF,
                altHold = ModifierHold.OFF,
                composerBanner = ComposerBanner.None,
                promptConfirm = pm,
            )
        }

        // Load transcript & watch JSONL when supported.
        if (transport.supportsTranscripts && (block == null || block.hasTranscript)) {
            watchTranscript(blockId)
        }

        // Subscribe terminal in Watch mode (never calls own_block by default!).
        if (resolvedTab == DetailTab.TERMINAL || switchingBlock) {
            ensureTerminalSubscribed(blockId, fit = false)
        }

        // Load Inspect data & mark unread cleared when visiting detail.
        loadInspectData(blockId)
        if (block?.unread == true) {
            markRead(blockId)
        }
    }

    fun selectDetailTab(tab: DetailTab) {
        val blockId = _uiState.value.selectedBlockId ?: return
        val effective =
            if (tab == DetailTab.STREAM && !transport.supportsTranscripts) {
                showToast("Stream tab requires Bridge mode")
                DetailTab.TERMINAL
            } else {
                tab
            }
        if (effective != DetailTab.TERMINAL) {
            releaseKeyboardFit()
        }

        _uiState.update { it.copy(detailTab = effective) }
        when (effective) {
            DetailTab.TERMINAL ->
                ensureTerminalSubscribed(blockId, fit = _uiState.value.terminalFitMode)
            DetailTab.INSPECT -> loadInspectData(blockId)
            DetailTab.STREAM -> {
                if (transport.supportsTranscripts) {
                    viewModelScope.launch {
                        transport.fetchTranscript(blockId).onSuccess { resp ->
                            _uiState.update { cur ->
                                cur.copy(
                                    transcriptsByBlock =
                                        cur.transcriptsByBlock + (blockId to resp.turns),
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    fun navigateBackFromDetail() {
        detachActiveBlockStreams()
        _uiState.update {
            it.copy(
                selectedBlockId = null,
                composerBanner = ComposerBanner.None,
                terminalFitMode = false,
                terminalFitByKeyboard = false,
                ctrlHold = ModifierHold.OFF,
                altHold = ModifierHold.OFF,
            )
        }
    }

    private fun ensureTerminalSubscribed(blockId: String, fit: Boolean) {
        if (
            activeTerminalBlockId == blockId &&
                activeTerminalStreamId != null &&
                _uiState.value.terminalFitMode == fit
        ) {
            return
        }
        activeTerminalStreamId?.let { prevSid ->
            activeTerminalBlockId?.let { prevBid ->
                transport.unsubscribeTerminal(prevBid, prevSid)
            }
        }
        activeVtSession.value?.close()
        val nextStreamId = ((streamIdGen.getAndIncrement() - 1) % 250) + 1
        activeTerminalStreamId = nextStreamId
        activeTerminalBlockId = blockId

        val owner = transport
        val session =
            VtSession(
                blockId = blockId,
                streamId = nextStreamId,
                scope = viewModelScope,
                initialHistory = VtSession.HISTORY_TIERS[0],
                onResubscribe = { history ->
                    // Overflow recovery or a deeper history tier: same stream, forced reseed.
                    owner.subscribeTerminal(
                        blockId = blockId,
                        streamId = nextStreamId,
                        fit = fit,
                        history = history,
                        reset = true,
                    )
                },
            )
        activeVtSession.value = session
        // The session is registered as the stream's sink before the subscribe frame is sent.
        transport.subscribeTerminal(
            blockId = blockId,
            streamId = nextStreamId,
            fit = fit,
            history = session.historyTier,
            sink = session,
        )
    }

    /** "Load earlier": next history tier (200 -> 800 -> 2000) on bridges that offer it. */
    fun loadEarlierTerminalHistory() {
        activeVtSession.value?.loadEarlierHistory()
    }

    /** User scrolled near the top of the local window: publish 400 more local lines. */
    fun expandTerminalWindow() {
        activeVtSession.value?.expandWindow()
    }

    /** User is back at the bottom: shrink to the 200-line follow window. */
    fun resetTerminalWindow() {
        activeVtSession.value?.resetWindow()
    }

    private fun detachActiveBlockStreams() {
        val prevBid = activeTerminalBlockId
        val prevSid = activeTerminalStreamId
        val wasFit = _uiState.value.terminalFitMode
        activeTerminalBlockId = null
        activeTerminalStreamId = null
        activeVtSession.value?.close()
        activeVtSession.value = null
        if (prevBid != null && prevSid != null) {
            transport.unsubscribeTerminal(prevBid, prevSid)
            if (wasFit) {
                val owner = transport
                viewModelScope.launch { owner.ownBlock(prevBid, take = false) }
            }
        }
        activeTranscriptBlockId?.let { bid ->
            activeTranscriptBlockId = null
            transport.unsubscribeTranscript(bid)
        }
    }

    private fun loadInspectData(blockId: String) {
        viewModelScope.launch {
            transport.fetchBlockDetail(blockId).onSuccess { detail ->
                _uiState.update { cur ->
                    cur.copy(detailsByBlock = cur.detailsByBlock + (blockId to detail))
                }
            }
        }
        if (transport.supportsGitDiff) {
            viewModelScope.launch {
                transport.fetchDiff(blockId).onSuccess { diff ->
                    _uiState.update { cur ->
                        cur.copy(diffsByBlock = cur.diffsByBlock + (blockId to diff))
                    }
                }
            }
        }
        viewModelScope.launch {
            transport.fetchActions(_uiState.value.actionQuery).onSuccess { resp ->
                _uiState.update { it.copy(actions = resp.actions) }
            }
        }
    }

    // Terminal controls (Watch default, explicit Fit toggle).

    fun toggleTerminalFit(cols: Int, rows: Int) {
        val blockId = _uiState.value.selectedBlockId ?: return
        val nextFit = !_uiState.value.terminalFitMode
        // A take by hand is the user's, and a release by hand ends the keyboard's.
        _uiState.update { it.copy(terminalFitMode = nextFit, terminalFitByKeyboard = false) }
        viewModelScope.launch {
            transport
                .ownBlock(
                    blockId = blockId,
                    take = nextFit,
                    cols = if (nextFit) cols else null,
                    rows = if (nextFit) rows else null,
                )
                .onSuccess {
                    showToast(
                        if (nextFit) {
                            "Fit active (${cols}×${rows})"
                        } else {
                            "Watch mode (Mac pane size preserved)"
                        },
                    )
                }
                .onFailure { err ->
                    _uiState.update { it.copy(terminalFitMode = !nextFit) }
                    showToast(err.message ?: "Failed to toggle Fit mode")
                }
        }
    }

    fun updateTerminalFontSp(nextSp: Float) {
        val clamped = nextSp.coerceIn(8f, 22f)
        prefs.terminalFontSp = clamped
        _uiState.update { it.copy(terminalFontSp = clamped) }
    }

    fun toggleTerminalWrap() {
        val next = !_uiState.value.terminalWrapLines
        prefs.terminalWrapLines = next
        _uiState.update { it.copy(terminalWrapLines = next) }
    }

    fun toggleQuickKeysExpanded() {
        val next = !_uiState.value.quickKeysExpanded
        prefs.quickKeysExpanded = next
        _uiState.update { it.copy(quickKeysExpanded = next) }
    }

    /** A tap on the key bar: Ctrl and Alt arm or release, every other key is sent. */
    fun pressBarKey(key: BarKey, blockIdOverride: String? = null) {
        when (key) {
            BarKey.CTRL -> _uiState.update { it.copy(ctrlHold = it.ctrlHold.afterTap()) }
            BarKey.ALT -> _uiState.update { it.copy(altHold = it.altHold.afterTap()) }

            else -> {
                val state = _uiState.value
                val stroke = encodeBarKey(key, state.ctrlHold.active, state.altHold.active)
                val blockId = blockIdOverride ?: state.selectedBlockId

                when {
                    stroke == null -> Unit

                    // Typed text goes over the socket; a key sent over HTTP could overtake it.
                    blockId != null && isLiveTyping(blockId) -> typeStroke(stroke, blockId)

                    else -> sendStroke(stroke, blockIdOverride)
                }
            }
        }
    }

    /** A long press on Ctrl or Alt locks it until it is tapped again. */
    fun lockBarModifier(key: BarKey) {
        when (key) {
            BarKey.CTRL -> _uiState.update { it.copy(ctrlHold = it.ctrlHold.afterLongPress()) }
            BarKey.ALT -> _uiState.update { it.copy(altHold = it.altHold.afterLongPress()) }
            else -> Unit
        }
    }

    /**
     * A character typed while Ctrl or Alt is held goes to the terminal as a chord. Returns false
     * when no modifier applies, and the character belongs in the draft.
     */
    fun typeWithModifiers(ch: Char, blockIdOverride: String? = null): Boolean {
        val state = _uiState.value
        val stroke =
            encodeTypedChar(ch, state.ctrlHold.active, state.altHold.active) ?: return false

        sendStroke(stroke, blockIdOverride)

        return true
    }

    /**
     * Keystrokes from the terminal's own keyboard, already terminal bytes. One character typed
     * while Ctrl or Alt is held on the key bar becomes that chord instead.
     */
    fun typeIntoTerminal(bytes: String, blockIdOverride: String? = null) {
        if (bytes.isEmpty()) {
            return
        }

        val blockId = blockIdOverride ?: _uiState.value.selectedBlockId ?: return
        val state = _uiState.value
        val chord =
            bytes.singleOrNull()?.let { ch ->
                encodeTypedChar(ch, state.ctrlHold.active, state.altHold.active)
            }

        typeStroke(chord ?: KeyStroke.Raw(bytes), blockId)
    }

    /**
     * Text the terminal's keyboard pasted. It never presses Enter: bracketed when the terminal
     * reads pastes (mode 2004), its line breaks flattened to spaces when it does not.
     */
    fun pasteIntoTerminal(blockId: String, text: String) {
        val block = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId }
        val screen = activeVtSession.value?.takeIf { activeTerminalBlockId == blockId }
        // Unknown counts as off: a bracket the terminal ignores would let each line run.
        val bracketed = block?.mode2004 == true && screen?.snapshot?.value?.mode2004 != false

        typeStroke(KeyStroke.Raw(LiveTyping.encodePaste(text, bracketed)), blockId)
    }

    /** The keyboard forgot its typed text: what it sends next starts from an empty line. */
    fun onTypedTextForgotten(blockId: String) {
        if (blockId == _uiState.value.selectedBlockId) {
            typingGate.reset()
        }
    }

    private fun isLiveTyping(blockId: String): Boolean {
        val state = _uiState.value

        return state.terminalDirectTyping &&
            state.detailTab == DetailTab.TERMINAL &&
            state.selectedBlockId == blockId
    }

    /** Queues one stroke on the ordered live-typing stream, spending any one-shot modifier. */
    private fun typeStroke(stroke: KeyStroke, blockId: String) {
        _uiState.update {
            it.copy(ctrlHold = it.ctrlHold.afterKey(), altHold = it.altHold.afterKey())
        }

        val data =
            when (stroke) {
                is KeyStroke.Named -> stroke.key.vtSequence
                is KeyStroke.Raw -> stroke.data
            }

        // Null while a failure waits for the keyboard to forget: these bytes assumed old text.
        val stamp = typingGate.admit() ?: return

        terminalInputQueue.trySend(TerminalInput(blockId, data, stamp))
    }

    private suspend fun deliverTerminalInput(input: TerminalInput) {
        if (!typingGate.isCurrent(input.stamp)) {
            return
        }

        val pieces = LiveTyping.splitForRawInput(input.data)

        for ((index, piece) in pieces.withIndex()) {
            val sent = transport.sendRawTerminalInput(input.blockId, piece)

            if (sent.isFailure) {
                // Best effort: whatever failed the piece may fail this too.
                LiveTyping.closeForCutPaste(input.data, piecesSent = index)?.let { close ->
                    transport.sendRawTerminalInput(input.blockId, close)
                }

                if (typingGate.fail()) {
                    loseTypedText("Typing did not go through: check the terminal line")
                }

                return
            }
        }

        typingGate.noteSent()
    }

    /** Bytes may be missing from the terminal's line: the keyboard forgets, and the user hears. */
    private fun loseTypedText(notice: String) {
        val blockId = _uiState.value.selectedBlockId ?: return
        val now = SystemClock.elapsedRealtime()

        if (now - lastTypingNoticeMs > TYPING_NOTICE_GAP_MS) {
            lastTypingNoticeMs = now
            showToast(notice)
        }

        _liveTypingEvents.tryEmit(LiveTypingEvent(blockId))
    }

    fun setTerminalAutoFit(enabled: Boolean) {
        prefs.terminalAutoFit = enabled
        _uiState.update { it.copy(terminalAutoFit = enabled) }

        if (!enabled) {
            releaseKeyboardFit()
        }
    }

    fun setOpenOnTerminal(enabled: Boolean) {
        prefs.openOnTerminal = enabled
        _uiState.update { it.copy(openOnTerminal = enabled) }
    }

    fun setTerminalDirectTyping(enabled: Boolean) {
        prefs.terminalDirectTyping = enabled
        _uiState.update { it.copy(terminalDirectTyping = enabled) }
    }

    fun toggleTerminalKeyboardSuggestions() {
        val next = !_uiState.value.terminalKeyboardSuggestions

        prefs.terminalKeyboardSuggestions = next
        _uiState.update { it.copy(terminalKeyboardSuggestions = next) }
    }

    fun sendTerminalKey(key: NamedKey, blockIdOverride: String? = null) {
        sendStroke(KeyStroke.Named(key), blockIdOverride)
    }

    /** Sends one stroke and spends any one-shot modifier, whichever path the stroke takes. */
    private fun sendStroke(stroke: KeyStroke, blockIdOverride: String?) {
        val blockId = blockIdOverride ?: _uiState.value.selectedBlockId ?: return

        _uiState.update {
            it.copy(ctrlHold = it.ctrlHold.afterKey(), altHold = it.altHold.afterKey())
        }

        viewModelScope.launch {
            val sent =
                when (stroke) {
                    is KeyStroke.Named -> transport.sendKey(blockId, stroke.key).map {}
                    is KeyStroke.Raw -> transport.sendRawTerminalInput(blockId, stroke.data)
                }

            sent.onFailure { err -> showToast(err.message ?: "Key send failed") }
        }
    }

    // Draft persistence keyed by FULL blockId — NEVER auto-sent on reconnect!

    fun updateDraft(blockId: String, text: String) {
        writeDraft(blockId, text, clearBanner = true)
    }

    private fun writeDraft(blockId: String, text: String, clearBanner: Boolean) {
        prefs.saveDraft(blockId, text)
        _uiState.update { cur ->
            val next =
                if (text.isEmpty()) cur.draftsByBlock - blockId
                else cur.draftsByBlock + (blockId to text)
            val banner = if (clearBanner) ComposerBanner.None else cur.composerBanner
            cur.copy(draftsByBlock = next, composerBanner = banner)
        }
    }

    // Share sheet: what another app shared lands in a session's draft, never auto-sent.

    fun deliverShare(blockId: String) {
        val state = _uiState.value
        val payload = state.pendingShare ?: return
        val block = state.snapshot.blocks.firstOrNull { it.blockId == blockId } ?: return

        _uiState.update { it.copy(pendingShare = null) }

        if (payload.text.isNotEmpty()) {
            val draft = state.draftsByBlock[blockId].orEmpty()

            updateDraft(blockId, SharedPayloads.appendToDraft(draft, payload.text))
        }

        if (payload.uris.isNotEmpty()) {
            if (ComposerAttachments.canAttach(state.transportMode, state.connection, block)) {
                uploader.attach(blockId, payload.uris.map(Uri::parse), AttachmentTarget.DRAFT)
            } else {
                showToast("This session cannot take files")
            }
        }

        openBlock(blockId)
    }

    fun cancelShare() {
        _uiState.update { it.copy(pendingShare = null) }
    }

    // Composer attachments: uploaded paths land in the draft, never auto-sent.

    /** The paperclip: on the Terminal tab's typing dock the path is typed, else it is drafted. */
    fun attachFiles(blockId: String, uris: List<Uri>) {
        val target =
            if (isLiveTyping(blockId)) AttachmentTarget.TERMINAL else AttachmentTarget.DRAFT

        uploader.attach(blockId, uris, target)
    }

    fun retryAttachment(blockId: String, attachmentId: String) {
        uploader.retry(blockId, attachmentId)
    }

    fun removeAttachment(blockId: String, attachmentId: String) {
        val removed = uploader.remove(blockId, attachmentId) ?: return
        val path = removed.remotePath ?: return

        val draft = _uiState.value.draftsByBlock[blockId].orEmpty()
        val next = ComposerAttachments.removePath(draft, ComposerAttachments.draftToken(path))
        if (next != draft) {
            writeDraft(blockId, next, clearBanner = false)
        }
    }

    private fun appendUploadedPath(
        blockId: String,
        remotePath: String,
        target: AttachmentTarget,
    ): AttachmentTarget {
        val state = _uiState.value
        val draft = state.draftsByBlock[blockId].orEmpty()
        val token = ComposerAttachments.draftToken(remotePath)

        if (target == AttachmentTarget.TERMINAL && isLiveTyping(blockId)) {
            // No message box to hold the path: it is typed where the keyboard types, unsent,
            // once the keyboard has forgotten its own text.
            _liveTypingEvents.tryEmit(LiveTypingEvent(blockId, thenType = "$token "))
            return AttachmentTarget.TERMINAL
        }

        writeDraft(blockId, ComposerAttachments.appendPath(draft, token), clearBanner = false)

        // Started on the typing dock but the tab has changed since: the draft keeps it instead.
        return AttachmentTarget.DRAFT
    }

    fun sendComposerDraft(
        blockId: String,
        overrideText: String? = null,
        forceWhileTyping: Boolean = false,
        flattenNewlines: Boolean = false,
        allowUnsafeNewlines: Boolean = false,
    ) {
        val rawText = overrideText ?: _uiState.value.draftsByBlock[blockId].orEmpty()
        if (rawText.isBlank() || _uiState.value.isSending) return

        val prompt = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId }?.prompt
        val replyOption = prompt?.customReplyOption()

        if (prompt != null && replyOption != null && prompt.takesComposerReply()) {
            sendDraftAsPromptReply(prompt, replyOption, rawText)
            return
        }

        val key = UUID.randomUUID().toString()
        _uiState.update { it.copy(isSending = true, composerBanner = ComposerBanner.None) }

        viewModelScope.launch {
            val req =
                SendRequest(
                    text = rawText,
                    submit = true,
                    idempotencyKey = key,
                    forceWhileTyping = forceWhileTyping,
                    flattenNewlines = flattenNewlines,
                    allowUnsafeNewlines = allowUnsafeNewlines,
                )
            val result = transport.sendMessage(blockId, req)
            result
                .onSuccess {
                    prefs.clearDraft(blockId)
                    uploader.clearFinished(blockId)
                    _uiState.update { cur ->
                        cur.copy(
                            isSending = false,
                            draftsByBlock = cur.draftsByBlock - blockId,
                            composerBanner = ComposerBanner.None,
                        )
                    }
                }
                .onFailure { err ->
                    val api = err as? RexApiException
                    val banner =
                        when (api?.code) {
                            "input_busy" -> ComposerBanner.InputBusy(api.draftPreview, rawText)
                            "mode_2004_off" -> ComposerBanner.Mode2004Off(rawText)
                            "agent_blocked" -> ComposerBanner.AgentBlocked(api.message)
                            else ->
                                ComposerBanner.Error(
                                    code = api?.code ?: "send_failed",
                                    message =
                                        err.message ?: "Could not send message. Draft preserved.",
                                )
                        }
                    _uiState.update { it.copy(isSending = false, composerBanner = banner) }
                }
        }
    }

    /**
     * The draft answers the question on screen. A failed answer keeps the draft, like a failed send
     * does.
     */
    private fun sendDraftAsPromptReply(prompt: PromptCard, option: PromptOption, rawText: String) {
        val blockId = prompt.blockId
        _uiState.update { it.copy(isSending = true, composerBanner = ComposerBanner.None) }

        viewModelScope.launch {
            val req =
                PromptAnswerRequest(
                    promptId = prompt.promptId,
                    optionId = option.optionId,
                    fingerprint = prompt.fingerprint,
                    confirmed = true,
                    customText = rawText.trim(),
                    idempotencyKey = UUID.randomUUID().toString(),
                )

            transport
                .answerPrompt(blockId, req)
                .onSuccess {
                    prefs.clearDraft(blockId)
                    uploader.clearFinished(blockId)
                    _uiState.update { cur ->
                        cur.copy(
                            isSending = false,
                            draftsByBlock = cur.draftsByBlock - blockId,
                            composerBanner = ComposerBanner.None,
                        )
                    }
                    showToast("Reply sent")
                }
                .onFailure { err ->
                    val api = err as? RexApiException
                    val banner =
                        ComposerBanner.Error(
                            code = api?.code ?: "prompt_reply_failed",
                            message = err.message ?: "Could not send the reply. Draft preserved.",
                        )
                    _uiState.update { it.copy(isSending = false, composerBanner = banner) }
                }
        }
    }

    /** Escape on a question picker: the agent is told the question was declined. */
    fun dismissPrompt(prompt: PromptCard) {
        if (!prompt.canDismiss()) return
        sendTerminalKey(NamedKey.ESCAPE, prompt.blockId)
    }

    fun dismissComposerBanner() {
        _uiState.update { it.copy(composerBanner = ComposerBanner.None) }
    }

    // Hold-to-dictate (always inserts at caret UNSENT) & Read Last Turn Aloud.

    fun startDictation(onInsertText: (String) -> Unit) {
        if (_uiState.value.transportMode == TransportMode.DEMO) {
            _uiState.update { it.copy(isDictating = true, dictationPartial = "Listening (demo)…") }
            viewModelScope.launch {
                delay(550L)
                val sample = "Run the unit tests and report any failing assertions."
                _uiState.update { it.copy(isDictating = false, dictationPartial = "") }
                onInsertText(sample)
                showToast("Dictated text inserted unsent")
            }
            return
        }
        speech.startDictation(
            onPartial = { partial -> _uiState.update { it.copy(dictationPartial = partial) } },
            onFinalText = { finalText ->
                _uiState.update { it.copy(dictationPartial = "") }
                onInsertText(finalText)
            },
            onError = { msg ->
                _uiState.update { it.copy(dictationPartial = "") }
                showToast(msg)
            },
            onNote = ::showToast,
        )
    }

    fun stopDictation() {
        _uiState.update { it.copy(dictationPartial = "") }
        speech.stopDictation()
    }

    fun readLastTurnAloud(blockId: String) {
        if (_uiState.value.isSpeakingTts) {
            speech.stopSpeaking()
            return
        }
        val turns = _uiState.value.transcriptsByBlock[blockId].orEmpty()
        val lastAssistant = turns.lastOrNull { it.role == "assistant" }?.text
        val fallback =
            _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId }?.lastWords
        val text = lastAssistant?.takeIf { it.isNotBlank() } ?: fallback.orEmpty()
        if (text.isBlank()) {
            showToast("Nothing to read aloud yet")
        } else {
            speech.speak(text)
            showToast("Reading last turn aloud")
        }
    }

    // Fixed-height Prompt Card & Inline Prompt Bar confirmation state machine.

    fun notePromptSeen(prompt: PromptCard) {
        val nowMs = SystemClock.elapsedRealtime()
        _uiState.update { cur ->
            val next = cur.promptConfirm.noteSeen(prompt, nowMs)
            if (next === cur.promptConfirm) cur else cur.copy(promptConfirm = next)
        }
    }

    fun onPromptOptionTap(prompt: PromptCard, option: PromptOption) {
        val nowMs = SystemClock.elapsedRealtime()
        val decision = _uiState.value.promptConfirm.onOptionTapped(prompt, option, nowMs)
        when (decision) {
            PromptConfirmState.Decision.IgnoredUnarmed -> Unit
            PromptConfirmState.Decision.IgnoredBusy -> Unit
            is PromptConfirmState.Decision.ShowInlineConfirm ->
                _uiState.update { it.copy(promptConfirm = decision.next) }
            is PromptConfirmState.Decision.Submit -> {
                _uiState.update { it.copy(promptConfirm = decision.next) }
                submitPromptAnswer(prompt, decision.option, confirmed = decision.confirmed)
            }
        }
    }

    fun onPromptConfirmTap(prompt: PromptCard) {
        val nowMs = SystemClock.elapsedRealtime()
        val decision = _uiState.value.promptConfirm.onConfirmTapped(prompt, nowMs)
        if (decision is PromptConfirmState.Decision.Submit) {
            _uiState.update { it.copy(promptConfirm = decision.next) }
            submitPromptAnswer(prompt, decision.option, confirmed = true)
        }
    }

    fun onPromptCancelConfirm(prompt: PromptCard) {
        _uiState.update { it.copy(promptConfirm = it.promptConfirm.onCancelConfirm(prompt)) }
    }

    private fun submitPromptAnswer(
        prompt: PromptCard,
        option: PromptOption,
        confirmed: Boolean,
    ) {
        viewModelScope.launch {
            val req =
                PromptAnswerRequest(
                    promptId = prompt.promptId,
                    optionId = option.optionId,
                    fingerprint = prompt.fingerprint,
                    confirmed = confirmed,
                    idempotencyKey = UUID.randomUUID().toString(),
                )
            transport
                .answerPrompt(prompt.blockId, req)
                .onSuccess {
                    showToast("Sent: ${option.shortLabel}")
                }
                .onFailure { err ->
                    val api = err as? RexApiException
                    if (api?.code == "confirm_required") {
                        _uiState.update { cur ->
                            val key = cur.promptConfirm.promptKey(prompt)
                            cur.copy(
                                promptConfirm =
                                    cur.promptConfirm.copy(
                                        pendingConfirmByPrompt =
                                            cur.promptConfirm.pendingConfirmByPrompt +
                                                (key to option.optionId),
                                    ),
                            )
                        }
                    } else {
                        showToast(err.message ?: "Prompt answer failed")
                    }
                }
            _uiState.update { it.copy(promptConfirm = it.promptConfirm.onSubmitFinished(prompt)) }
        }
    }

    // Block metadata & workspace lifecycle.

    fun togglePin(blockId: String) {
        val current = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId } ?: return
        patchMeta(blockId, MetaPatchRequest(pinned = !current.pinned))
    }

    fun toggleMute(blockId: String) {
        val current = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId } ?: return
        patchMeta(blockId, MetaPatchRequest(muted = !current.muted))
    }

    fun markRead(blockId: String) {
        patchMeta(blockId, MetaPatchRequest(unread = false))
    }

    private fun patchMeta(blockId: String, patch: MetaPatchRequest) {
        viewModelScope.launch {
            transport
                .patchMeta(blockId, patch)
                .onSuccess { resp ->
                    applyLocalMeta(blockId, resp.meta)
                }
                .onFailure { err ->
                    showToast(err.message ?: "Update failed")
                }
        }
    }

    private fun applyLocalMeta(blockId: String, meta: BlockMeta) {
        // Optimistic local edit: same single-writer path, flushed immediately for snappy taps.
        rosterStore.updateMeta(null, blockId, meta)
        rosterStore.flushNow()
    }

    fun focusOnMac(blockId: String) {
        viewModelScope.launch {
            transport
                .focusMac(blockId)
                .onSuccess { showToast("Focused pane on Mac") }
                .onFailure { err -> showToast(err.message ?: "Could not focus on Mac") }
        }
    }

    fun createSession(label: String, cwd: String, preset: AgentKind, backend: String? = null) {
        _uiState.update { it.copy(showNewSessionSheet = false) }
        viewModelScope.launch {
            transport
                .createSession(label.ifBlank { null }, cwd.ifBlank { null }, preset, backend)
                .onSuccess { created ->
                    showToast("Created session")
                    if (created.blockId.isNotBlank()) openBlock(created.blockId)
                }
                .onFailure { err -> showToast(err.message ?: "Failed to create session") }
        }
    }

    fun createWindow(sessionId: String, preset: AgentKind = AgentKind.SHELL) {
        viewModelScope.launch {
            transport
                .createWindow(sessionId, preset = preset)
                .onSuccess { created ->
                    showToast("Opened new window")
                    if (created.blockId.isNotBlank()) openBlock(created.blockId)
                }
                .onFailure { err -> showToast(err.message ?: "Failed to create window") }
        }
    }

    fun splitPane(blockId: String, direction: String) {
        viewModelScope.launch {
            transport
                .splitBlock(blockId, direction)
                .onSuccess { created ->
                    showToast("Split pane $direction")
                    if (created.blockId.isNotBlank()) openBlock(created.blockId)
                }
                .onFailure { err -> showToast(err.message ?: "Split failed") }
        }
    }

    fun requestClosePane(blockId: String) {
        val block = _uiState.value.snapshot.blocks.firstOrNull { it.blockId == blockId } ?: return
        if (block.state.isActiveForCloseGuard) {
            _uiState.update { it.copy(pendingCloseBlockId = blockId) }
        } else {
            confirmClosePane(blockId, confirmed = false)
        }
    }

    fun cancelClosePane() {
        _uiState.update { it.copy(pendingCloseBlockId = null) }
    }

    fun confirmClosePane(blockId: String, confirmed: Boolean = true) {
        _uiState.update { it.copy(pendingCloseBlockId = null) }
        viewModelScope.launch {
            transport
                .closeBlock(blockId, confirmed = confirmed)
                .onSuccess { resp ->
                    if (_uiState.value.selectedBlockId == blockId) {
                        navigateBackFromDetail()
                    }
                    val suffix =
                        if (resp.emptySessionRemaining) " (empty session left open)" else ""
                    showToast("Pane closed$suffix")
                }
                .onFailure { err ->
                    val api = err as? RexApiException
                    if (api?.code == "confirm_required") {
                        _uiState.update { it.copy(pendingCloseBlockId = blockId) }
                    } else {
                        showToast(err.message ?: "Close failed")
                    }
                }
        }
    }

    // Rex Command Palette (allowlisted named verbs only).

    fun onActionQueryChange(query: String) {
        _uiState.update { it.copy(actionQuery = query) }
        viewModelScope.launch {
            transport.fetchActions(query).onSuccess { resp ->
                _uiState.update { it.copy(actions = resp.actions) }
            }
        }
    }

    fun runPaletteAction(action: RexActionItem, confirmed: Boolean = false) {
        if (action.destructive && !confirmed) {
            _uiState.update { it.copy(pendingDestructiveAction = action) }
            return
        }
        _uiState.update { it.copy(pendingDestructiveAction = null) }
        val block = _uiState.value.selectedBlock
        viewModelScope.launch {
            transport
                .performAction(
                    action = action.name,
                    sessionId = block?.sessionId,
                    windowId = block?.windowId,
                    blockId = if (action.requiresBlock) block?.blockId else null,
                    confirmed = confirmed,
                )
                .onSuccess {
                    showToast("Ran ${action.label}")
                }
                .onFailure { err ->
                    showToast(err.message ?: "Action failed")
                }
        }
    }

    fun cancelDestructiveAction() {
        _uiState.update { it.copy(pendingDestructiveAction = null) }
    }

    // Unified Global Search.

    fun openSearch() {
        _uiState.update { it.copy(showSearch = true, showSettings = false) }
    }

    fun closeSearch() {
        searchJob?.cancel()
        _uiState.update { it.copy(showSearch = false) }
    }

    fun setSearchScope(scope: SearchScope) {
        _uiState.update { it.copy(searchScope = scope) }
        onSearchQueryChange(_uiState.value.searchQuery, immediate = true)
    }

    fun onSearchQueryChange(query: String, immediate: Boolean = false) {
        _uiState.update { it.copy(searchQuery = query) }
        val trimmed = query.trim()
        if (trimmed.isEmpty()) {
            searchJob?.cancel()
            _uiState.update {
                it.copy(
                    isSearching = false,
                    rosterHits = emptyList(),
                    transcriptHits = emptyList(),
                    searchElapsedMs = 0,
                    searchCapped = false,
                )
            }
            return
        }

        // Instant fuzzy roster filter right on the local snapshot for zero-latency feel.
        val scope = _uiState.value.searchScope
        if (scope != SearchScope.TRANSCRIPTS) {
            val qLower = trimmed.lowercase()
            val instantRoster =
                _uiState.value.snapshot.blocks
                    .mapNotNull { dev.nathan.rex.transport.scoreRosterMatch(it, qLower) }
                    .sortedByDescending { it.score }
            _uiState.update { it.copy(rosterHits = instantRoster) }
        } else {
            _uiState.update { it.copy(rosterHits = emptyList()) }
        }

        searchJob?.cancel()
        searchJob = viewModelScope.launch {
            if (!immediate) delay(180L)
            _uiState.update { it.copy(isSearching = true) }
            transport
                .search(trimmed, scope = scope, limit = 60)
                .onSuccess { resp ->
                    _uiState.update {
                        it.copy(
                            isSearching = false,
                            rosterHits = resp.rosterHits,
                            transcriptHits = resp.transcriptHits,
                            searchElapsedMs = resp.elapsedMs,
                            searchCapped = resp.capped,
                        )
                    }
                }
                .onFailure {
                    _uiState.update { it.copy(isSearching = false) }
                }
        }
    }

    // Voice UI & Controls (explicit user actions only!).

    fun setVoiceSheetVisible(visible: Boolean) {
        _uiState.update { it.copy(showVoiceSheet = visible) }
    }

    fun voiceConnect() = voiceEngine.connect()

    fun voiceDisconnect() = voiceEngine.disconnect()

    fun voiceTalkHere() = voiceEngine.talkHere()

    fun voiceToggleMute() = voiceEngine.toggleMute()

    fun voiceSetPushToTalk(enabled: Boolean) {
        prefs.pushToTalkDefault = enabled
        _uiState.update { it.copy(pushToTalkDefault = enabled) }
        voiceEngine.setPushToTalk(enabled)
    }

    /** The Settings switch for prompt notifications; the service needs the permission too. */
    fun setPromptWatchEnabled(enabled: Boolean) {
        prefs.promptWatchEnabled = enabled
        _uiState.update { it.copy(promptWatchEnabled = enabled) }
        PromptWatchService.sync(getApplication())
    }

    fun setLiveChipEnabled(enabled: Boolean) {
        prefs.liveChipEnabled = enabled
        _uiState.update { it.copy(liveChipEnabled = enabled) }
        PromptWatchService.sync(getApplication())
    }

    fun voiceSetPttHeld(held: Boolean) = voiceEngine.setPttHeld(held)

    fun voiceBargeIn() = voiceEngine.bargeIn()

    fun voiceSetMode(mode: VoiceMode) {
        prefs.defaultVoiceMode = mode
        val target = _uiState.value.selectedBlock ?: _uiState.value.snapshot.blocks.firstOrNull()
        voiceEngine.setMode(mode, target?.blockId, target?.sessionId, target?.title)
    }

    fun voiceAttachBlock(block: BlockSummary, take: Boolean = false, expect: String? = null) {
        voiceEngine.attachToBlock(block.blockId, block.sessionId, block.title, take, expect)
        _uiState.update { it.copy(showVoiceSheet = true) }
    }

    fun voiceStopAgentEsc() {
        val target = _uiState.value.voice.attachedBlockId ?: _uiState.value.selectedBlockId
        voiceEngine.stopAgentEsc(target)
    }

    fun dismissVoiceWarning(code: String) = voiceEngine.dismissWarning(code)

    // Settings, Hosts & Diagnostics.

    fun openSettings(section: SettingsSection? = null) {
        _uiState.update {
            it.copy(
                showSettings = true,
                showSearch = false,
                showHostSheet = false,
                settingsSection = section,
            )
        }
    }

    fun closeSettings() {
        _uiState.update { it.copy(showSettings = false, settingsSection = null) }
    }

    fun setHostSheetVisible(visible: Boolean) {
        _uiState.update { it.copy(showHostSheet = visible) }
    }

    fun setNewSessionSheetVisible(visible: Boolean) {
        _uiState.update { it.copy(showNewSessionSheet = visible) }
    }

    fun setTheme(themeId: ThemeId, persist: Boolean = true) {
        if (persist) prefs.themeId = themeId
        _uiState.update { it.copy(themeId = themeId) }
    }

    fun saveHostUrls(bridgeUrl: String, directUrl: String, bosunUrl: String) {
        val cleanBridge = bridgeUrl.trim().trimEnd('/').ifBlank { DEFAULT_BRIDGE_TAILNET_URL }
        val cleanDirect = directUrl.trim().trimEnd('/').ifBlank { DEFAULT_DIRECT_REX_URL }
        val cleanBosun = bosunUrl.trim().trimEnd('/')
        prefs.bridgeUrl = cleanBridge
        prefs.directRexUrl = cleanDirect
        prefs.bosunDirectUrl = cleanBosun
        _uiState.update {
            it.copy(
                bridgeUrl = cleanBridge,
                directRexUrl = cleanDirect,
                bosunDirectUrl = cleanBosun,
            )
        }
        switchTransport(_uiState.value.transportMode, cleanBridge, cleanDirect, persist = true)
        showToast("Host profile updated")
    }

    fun applyEmulatorPreset() {
        saveHostUrls(
            bridgeUrl = DEFAULT_BRIDGE_EMULATOR_URL,
            directUrl = _uiState.value.directRexUrl,
            bosunUrl = _uiState.value.bosunDirectUrl,
        )
        if (_uiState.value.transportMode != TransportMode.BRIDGE) {
            switchTransport(TransportMode.BRIDGE, DEFAULT_BRIDGE_EMULATOR_URL, persist = true)
        }
    }

    fun saveBosunDeviceId(deviceId: String): Boolean {
        val trimmed = deviceId.trim()
        if (!PulseRules.isValidBosunDevice(trimmed)) {
            return false
        }
        prefs.bosunDeviceId = trimmed
        _uiState.update { it.copy(bosunDeviceId = trimmed) }
        showToast("Voice device ID set to $trimmed")
        return true
    }

    fun testConnection() {
        if (_uiState.value.isTestingHealth) return
        _uiState.update { it.copy(isTestingHealth = true, healthCheckResult = null) }
        viewModelScope.launch {
            val t0 = System.currentTimeMillis()
            val res = transport.checkHealth()
            val ms = (System.currentTimeMillis() - t0).coerceAtLeast(1L)
            val outcome =
                res.fold(
                    onSuccess = { h ->
                        HealthCheckResult(
                            ok = true,
                            summary =
                                "${h.hostName} (${h.mode}) · rev ${h.rexApiRevision} · ${ms}ms · " +
                                    "Rex ${if (h.rexConnected) "up" else "down"} · " +
                                    "Bosun ${if (h.bosunAvailable) "ready" else "off"}",
                        )
                    },
                    onFailure = { err ->
                        HealthCheckResult(ok = false, summary = err.message ?: "Unreachable")
                    },
                )
            _uiState.update { it.copy(isTestingHealth = false, healthCheckResult = outcome) }
        }
    }

    fun refreshState() {
        viewModelScope.launch {
            transport.fetchState().onSuccess { snap ->
                handleTransportEvent(TransportEvent.Snapshot(snap))
            }
        }
    }

    fun openTailscaleApp() {
        val app = getApplication<Application>()
        val launch = app.packageManager.getLaunchIntentForPackage(TAILSCALE_PACKAGE)
        val intent =
            (launch
                    ?: Intent(
                        Intent.ACTION_VIEW,
                        Uri.parse(
                            "https://play.google.com/store/apps/details?id=$TAILSCALE_PACKAGE",
                        ),
                    ))
                .apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
        runCatching { app.startActivity(intent) }
            .onFailure { showToast("Tailscale app not installed") }
    }

    fun openExternalUrl(url: String) {
        val app = getApplication<Application>()
        val intent =
            Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        runCatching { app.startActivity(intent) }.onFailure { showToast("Cannot open $url") }
    }

    fun showToast(message: String) {
        toastJob?.cancel()
        _uiState.update { it.copy(toastMessage = message) }
        toastJob = viewModelScope.launch {
            delay(2_600L)
            _uiState.update { cur ->
                if (cur.toastMessage == message) cur.copy(toastMessage = null) else cur
            }
        }
    }

    override fun onCleared() {
        detachActiveBlockStreams()
        transportJobs.forEach { it.cancel() }
        transport.stop()
        voiceJob?.cancel()
        voiceEngine.release()
        speech.release()
        super.onCleared()
    }
}
