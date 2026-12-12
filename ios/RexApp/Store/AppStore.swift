import Foundation
import Observation
import SwiftUI
import UIKit
import os

enum BackendFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case rex
    case herdr

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .rex: "Rex"
        case .herdr: "Herdr"
        }
    }

    func matches(_ block: BlockSummary) -> Bool {
        switch self {
        case .all: true
        case .rex: !block.isHerdr
        case .herdr: block.isHerdr
        }
    }

    func matches(_ session: SessionGroup, blocks: [BlockSummary]) -> Bool {
        switch self {
        case .all:
            return true
        case .rex:
            return session.backend != nil
                ? !session.isHerdr : !session.sessionId.hasPrefix("herdr-space:")
        case .herdr:
            if session.backend != nil {
                return session.isHerdr
            }
            if session.sessionId.hasPrefix("herdr-space:") {
                return true
            }
            let paneIds = Set(session.windows.flatMap { $0.panes.map(\.blockId) })
            return blocks.contains { paneIds.contains($0.blockId) && $0.isHerdr }
        }
    }
}

/// Coalesces binary VT payloads and serializes terminal control frames directly into one
/// `TerminalBuffer` without routing PTY output through `@Observable` `AppStore` state.
private final class DirectTerminalStreamRelay: @unchecked Sendable {
    private enum Op {
        case ready(
            cols: Int,
            rows: Int,
            mode2004: Bool,
            altScreen: Bool,
            owner: String?,
            reset: Bool
        )
        case meta(cols: Int?, rows: Int?, mode2004: Bool?, altScreen: Bool?, owner: String?)
        case bytes(Data)
    }

    private struct State {
        var ops: [Op] = []
        var scheduled = false
        var cancelled = false
    }

    let streamId: UInt8
    let blockId: String
    private let buffer: TerminalBuffer
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(streamId: UInt8, blockId: String, buffer: TerminalBuffer) {
        self.streamId = streamId
        self.blockId = blockId
        self.buffer = buffer
    }

    func enqueueBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        enqueue(.bytes(data))
    }

    func enqueueReady(
        cols: Int,
        rows: Int,
        mode2004: Bool,
        altScreen: Bool,
        owner: String?,
        reset: Bool
    ) {
        enqueue(
            .ready(
                cols: cols,
                rows: rows,
                mode2004: mode2004,
                altScreen: altScreen,
                owner: owner,
                reset: reset
            )
        )
    }

    func enqueueMeta(
        cols: Int?,
        rows: Int?,
        mode2004: Bool?,
        altScreen: Bool?,
        owner: String?
    ) {
        enqueue(
            .meta(cols: cols, rows: rows, mode2004: mode2004, altScreen: altScreen, owner: owner)
        )
    }

    func cancel() {
        state.withLock { s in
            s.cancelled = true
            s.ops.removeAll(keepingCapacity: false)
        }
    }

    private func enqueue(_ op: Op) {
        let shouldSchedule: Bool = state.withLock { s in
            guard !s.cancelled else { return false }
            if case .bytes(let incoming) = op, case .bytes(var existing) = s.ops.last {
                existing.append(incoming)
                s.ops[s.ops.count - 1] = .bytes(existing)
            } else {
                if case .ready(_, _, _, _, _, let reset) = op, reset {
                    s.ops.removeAll(keepingCapacity: true)
                }
                s.ops.append(op)
            }
            guard !s.scheduled else { return false }
            s.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            self?.drainOnMain()
        }
    }

    private func drainOnMain() {
        let drained: [Op] = state.withLock { s in
            s.scheduled = false
            guard !s.cancelled else {
                s.ops.removeAll(keepingCapacity: false)
                return []
            }
            let copy = s.ops
            s.ops.removeAll(keepingCapacity: true)
            return copy
        }
        guard !drained.isEmpty else { return }
        MainActor.assumeIsolated {
            for op in drained {
                switch op {
                case .ready(let cols, let rows, let mode2004, let altScreen, let owner, let reset):
                    if reset {
                        buffer.resetForSnapshot(
                            cols: cols,
                            rows: rows,
                            mode2004: mode2004,
                            altScreen: altScreen,
                            ownerClientId: owner
                        )
                    } else {
                        buffer.updateMeta(
                            cols: cols,
                            rows: rows,
                            mode2004: mode2004,
                            altScreen: altScreen,
                            ownerClientId: owner
                        )
                    }
                case .meta(let cols, let rows, let mode2004, let altScreen, let owner):
                    buffer.updateMeta(
                        cols: cols,
                        rows: rows,
                        mode2004: mode2004,
                        altScreen: altScreen,
                        ownerClientId: owner
                    )
                case .bytes(let data):
                    buffer.appendVT(data)
                }
            }
        }
    }
}

struct ComposerBanner: Equatable, Identifiable, Sendable {
    let id = UUID()
    let code: String
    let message: String
    let draftPreview: String?
    let pendingText: String
    let retryable: Bool
}

@Observable
@MainActor
final class AppStore {
    // MARK: - Persistent Preferences

    var themeID: RexThemeID {
        didSet {
            UserDefaults.standard.set(themeID.rawValue, forKey: Keys.themeID)
        }
    }

    var theme: RexTheme { RexTheme.resolve(themeID) }

    var transportMode: TransportMode {
        didSet {
            UserDefaults.standard.set(transportMode.rawValue, forKey: Keys.transportMode)
        }
    }

    var bridgeURL: String {
        didSet {
            UserDefaults.standard.set(bridgeURL, forKey: Keys.bridgeURL)
        }
    }

    var directRexURL: String {
        didSet {
            UserDefaults.standard.set(directRexURL, forKey: Keys.directRexURL)
        }
    }

    var collapsedSections: Set<PulseSectionKind> {
        didSet {
            let raw = collapsedSections.map(\.rawValue)
            UserDefaults.standard.set(raw, forKey: Keys.collapsedSections)
        }
    }

    // MARK: - Navigation & Modal State

    var homeMode: HomeViewMode = .pulse
    var selectedBlockID: String?
    var compactPath: [String] = []
    var activeTab: DetailTab = .stream
    var hasExplicitTabSelection = false

    var showSearchSheet = false
    var showVoiceSheet = false
    /// Height of the visible composer dock, 0 when none is on screen. The floating voice capsule
    /// rides above it, so a long draft or a row of attachment chips never ends up underneath.
    var composerDockHeight: CGFloat = 0

    /// Ctrl and Alt on the key bar; a one-shot hold is spent by the next key sent.
    var keyBarCtrl: ModifierHold = .off
    var keyBarAlt: ModifierHold = .off
    var showSettingsSheet = false
    var showHostSheet = false
    var showNewWorkspaceSheet = false
    var newWorkspaceTargetSessionID: String?
    var settingsFocusSection: SettingsSection?

    // MARK: - Filter Rail State

    var stateFilter: PulseStateFilter = .all
    var backendFilter: BackendFilter = .all
    var selectedAgents: Set<AgentKind> = []
    var selectedSessionIDs: Set<String> = []
    var spacesSessionFilter: String?

    // MARK: - Live Snapshot & Connection

    var connectionHealth: ConnectionHealth = .disconnected
    var hostInfo: HostInfo = HostInfo(
        hostId: "host:demo",
        hostName: "Mac",
        tailnetUrl: HostDefaults.tailnetBridgeURL,
        directRexUrl: HostDefaults.directRexURL,
        rexApiRevision: 37,
        rexServerVersion: "1.0.2-preview.2",
        rexConnected: true
    )
    var snapshotMode: String = "demo"
    var snapshotRevision: UInt64 = 0
    var snapshotGeneratedAt: String = RexTime.nowISO()
    var sessions: [SessionGroup] = []
    var blocks: [BlockSummary] = []
    var counts: StateCounts = .empty
    var attentionCount: Int = 0
    var lastErrorToast: String?
    var lastStatusToast: String?
    /// `GET /api/health` capabilities of the current bridge; nil until fetched.
    var bridgeCapabilities: [String]?

    // MARK: - Per-Block Caches (keyed strictly by FULL `block:<uuidv7>`!)

    var transcriptsByBlockID: [String: TranscriptResponse] = [:]
    var detailsByBlockID: [String: BlockDetailResponse] = [:]
    var diffsByBlockID: [String: DiffResponse] = [:]
    var terminalBuffers: [String: TerminalBuffer] = [:]
    var actionsCatalog: [RexActionItem] = []

    // MARK: - Composer & Drafts (NEVER auto-sent on reconnect!)

    let draftStore: DraftStore
    let attachments: ComposerAttachmentStore
    var composerBannerByBlockID: [String: ComposerBanner] = [:]
    var isSendingByBlockID: [String: Bool] = [:]
    var isAnsweringPromptByBlockID: [String: Bool] = [:]

    // MARK: - Search State

    var searchQuery: String = ""
    var searchScope: SearchScope = .all
    var searchResults: SearchResponse?
    var isSearching = false

    // MARK: - Voice (never started on launch!)

    let audioManager: AudioSessionManager
    let voice: VoiceCoordinator
    let dictation: DictationManager

    // MARK: - Internals

    private var transport: (any RexTransport)?
    private var eventTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var activeTerminalSub: (blockId: String, streamId: UInt8)?
    @ObservationIgnored private var activeTerminalRelay =
        OSAllocatedUnfairLock<DirectTerminalStreamRelay?>(initialState: nil)
    @ObservationIgnored private var upsertFlushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingBlockUpserts: [String: BlockSummary] = [:]
    @ObservationIgnored private var pendingUpsertRevision: UInt64?
    @ObservationIgnored private var pendingUpsertAttention: Int?
    @ObservationIgnored private var pendingUpsertCounts: StateCounts?
    private var activeTranscriptSubBlockID: String?
    private var nextStreamID: UInt8 = 1
    private var attentionCycleIndex = 0
    private var started = false
    private var pendingLaunchBlockID: String?
    private var pendingLaunchTab: DetailTab?
    private var isRegularLayout = false
    private var inFlightResourceLoads: Set<String> = []
    @ObservationIgnored private var capabilitiesGeneration = 0
    private var lastResourceLoadAt: [String: Date] = [:]

    private enum Keys {
        static let themeID = "dev.nathan.rex.themeID"
        static let transportMode = "dev.nathan.rex.transportMode"
        static let bridgeURL = "dev.nathan.rex.bridgeURL"
        static let directRexURL = "dev.nathan.rex.directRexURL"
        static let collapsedSections = "dev.nathan.rex.collapsedSections"
    }

    init() {
        let d = UserDefaults.standard
        self.themeID =
            d.string(forKey: Keys.themeID).flatMap(RexThemeID.init(flexible:))
            ?? .charcoal
        let savedMode =
            d.string(forKey: Keys.transportMode).flatMap(TransportMode.init(rawValue:))
            ?? .demo
        // Legacy Direct mode is disabled at runtime due to rev-37 bugs (`own_block` sends
        // `block_id` instead of `block_ids`, claiming every block in the session, and flavor check
        // drops terminal blocks) pending `RexWire` migration.
        self.transportMode = savedMode == .direct ? .bridge : savedMode
        self.bridgeURL = d.string(forKey: Keys.bridgeURL) ?? "http://127.0.0.1:7460"
        self.directRexURL = d.string(forKey: Keys.directRexURL) ?? HostDefaults.directRexURL
        let savedCollapsed = d.stringArray(forKey: Keys.collapsedSections) ?? []
        self.collapsedSections = Set(savedCollapsed.compactMap(PulseSectionKind.init(rawValue:)))
        let drafts = DraftStore()
        self.draftStore = drafts
        self.attachments = ComposerAttachmentStore(draftStore: drafts)
        let sharedAudio = AudioSessionManager()
        self.audioManager = sharedAudio
        self.voice = VoiceCoordinator(audioManager: sharedAudio)
        self.dictation = DictationManager(audioManager: sharedAudio)
    }

    // MARK: - Computed Properties

    var herdrConnected: Bool {
        hostInfo.herdrConnected == true
    }

    var showsBackendFilter: Bool {
        herdrConnected || blocks.contains(where: \.isHerdr)
    }

    var showsSourceBadges: Bool {
        herdrConnected || blocks.contains(where: \.isHerdr)
    }

    var filteredSessions: [SessionGroup] {
        guard backendFilter != .all else { return sessions }
        return sessions.filter { backendFilter.matches($0, blocks: blocks) }
    }

    var hasActiveFilters: Bool {
        stateFilter != .all || backendFilter != .all || !selectedAgents.isEmpty
            || !selectedSessionIDs.isEmpty
    }

    var filteredBlocks: [BlockSummary] {
        let base =
            backendFilter == .all ? blocks : blocks.filter { backendFilter.matches($0) }
        return PulseSorting.filterBlocks(
            base,
            stateFilter: stateFilter,
            selectedAgents: selectedAgents,
            selectedSessionIDs: selectedSessionIDs
        )
    }

    var pulseSections: [PulseSectionGroup] {
        PulseSorting.groupIntoSections(filteredBlocks)
    }

    var selectedBlock: BlockSummary? {
        guard let id = selectedBlockID else { return nil }
        return blocks.first(where: { $0.blockId == id })
    }

    var currentDisplayBlock: BlockSummary? {
        if !isRegularLayout, let top = compactPath.last {
            return blocks.first(where: { $0.blockId == top })
        }
        return selectedBlock
    }

    var timestampReferenceDate: Date {
        if transportMode == .demo, let gen = RexTime.parseISO(snapshotGeneratedAt) {
            return gen
        }
        return Date()
    }

    var isShowingDetailInCompact: Bool {
        !compactPath.isEmpty
    }

    var supportsTranscriptAndGit: Bool {
        transportMode != .direct
    }

    func canAttachFiles(to block: BlockSummary) -> Bool {
        BlockFileUploadPolicy.isAttachAvailable(
            mode: transportMode,
            capabilities: bridgeCapabilities,
            block: block
        )
    }

    func updateLayoutSizeClass(_ regular: Bool) {
        let changed = isRegularLayout != regular
        isRegularLayout = regular
        if changed && regular && selectedBlockID == nil, let first = blocks.first {
            openBlock(first.blockId, tab: nil, pushCompact: false)
        }
    }

    // MARK: - Boot & Transport Switching

    func startIfNeeded(launchConfig: LaunchConfig = .parse()) {
        guard !started else { return }
        started = true
        AttachmentStaging.purgeAll()

        applyLaunchOverrides(launchConfig)

        Task { @MainActor [weak self] in
            guard let self else { return }
            if launchConfig.demoFlag, let customBridge = launchConfig.bridgeURL {
                let reachable = await Self.quickProbeBridge(customBridge)
                if reachable {
                    self.bridgeURL = customBridge
                    await self.switchTransport(to: .bridge)
                } else {
                    await self.switchTransport(to: .demo)
                }
            } else if launchConfig.demoFlag {
                await self.switchTransport(to: .demo)
            } else if let customBridge = launchConfig.bridgeURL {
                self.bridgeURL = customBridge
                await self.switchTransport(to: .bridge)
            } else {
                await self.switchTransport(to: self.transportMode)
            }
        }
    }

    private func applyLaunchOverrides(_ config: LaunchConfig) {
        if let theme = config.theme {
            themeID = theme
        }
        if let filter = config.filter {
            stateFilter = filter
        }
        if !config.agents.isEmpty {
            selectedAgents = config.agents
        }
        if let sid = config.sessionId, !sid.isEmpty {
            selectedSessionIDs = [sid]
            spacesSessionFilter = sid
        }
        if let q = config.query {
            searchQuery = q
        }

        switch config.route {
        case "spaces":
            homeMode = .spaces
        case "pulse":
            homeMode = .pulse
        case "session":
            pendingLaunchBlockID = config.blockId
            pendingLaunchTab = config.tab
        case "search":
            showSearchSheet = true
        case "voice":
            // Voice deep link / launch arg opens UI ONLY — NEVER auto-claims mic!
            showVoiceSheet = true
        case "settings":
            showSettingsSheet = true
        default:
            if let bid = config.blockId {
                pendingLaunchBlockID = bid
                pendingLaunchTab = config.tab
            }
        }

        if let voiceOpen = config.voiceSheetOpen {
            showVoiceSheet = voiceOpen
        }
    }

    func switchTransport(to requestedMode: TransportMode) async {
        // Safety guard: legacy `DirectRexTransport` is unreachable at runtime because of rev-37
        // protocol bugs (`block_id` vs `block_ids` claims every block in the session and risks
        // mass PTY resize; wrong flavor check drops every block). Pending `RexWire` migration.
        let mode: TransportMode
        if requestedMode == .direct {
            showError("Direct Rex mode is disabled pending RexWire migration; using Bridge.")
            mode = .bridge
        } else {
            mode = requestedMode
        }

        eventTask?.cancel()
        eventTask = nil
        discardPendingBlockUpserts()
        if let old = transport {
            await old.setTerminalControlHandler(nil)
            if let sub = activeTerminalSub {
                clearActiveTerminalRelay()
                await old.unregisterBinaryStreamHandler(for: sub.streamId)
                await old.unsubscribeTerminal(blockId: sub.blockId, streamId: sub.streamId)
            }
            if let tSub = activeTranscriptSubBlockID {
                await old.unsubscribeTranscript(blockId: tSub)
            }
            await old.disconnect()
        }
        clearActiveTerminalRelay()
        activeTerminalSub = nil
        activeTranscriptSubBlockID = nil

        transportMode = mode
        voice.configure(mode: mode, bridgeURL: bridgeURL)

        let platformTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        let created: any RexTransport =
            switch mode {
            case .bridge, .direct:
                // `.direct` is guarded above and never instantiated at runtime (pending `RexWire`).
                BridgeTransport(baseURLString: bridgeURL, platformTag: platformTag)
            case .demo:
                DemoOfflineTransport()
            }
        inFlightResourceLoads.removeAll()
        lastResourceLoadAt.removeAll()
        transport = created
        bridgeCapabilities = nil
        capabilitiesGeneration += 1
        attachments.connectionChanged(uploadHandler: Self.makeUploadHandler(created))

        let relayLock = activeTerminalRelay
        await created.setTerminalControlHandler { [weak self] event in
            switch event {
            case .terminalReady(
                let blockId,
                let streamId,
                let cols,
                let rows,
                let mode2004,
                let altScreen,
                let owner,
                let reset,
                _,
                _
            ):
                let relay = relayLock.withLock { $0 }
                if let relay, relay.streamId == streamId, relay.blockId == blockId {
                    relay.enqueueReady(
                        cols: cols,
                        rows: rows,
                        mode2004: mode2004,
                        altScreen: altScreen,
                        owner: owner,
                        reset: reset
                    )
                }
            case .terminalMeta(
                let blockId,
                let streamId,
                let cols,
                let rows,
                let mode2004,
                let altScreen,
                let owner,
                _
            ):
                let relay = relayLock.withLock { $0 }
                if let relay, relay.streamId == streamId, relay.blockId == blockId {
                    relay.enqueueMeta(
                        cols: cols,
                        rows: rows,
                        mode2004: mode2004,
                        altScreen: altScreen,
                        owner: owner
                    )
                }
            case .terminalError(_, _, let msg):
                Task { @MainActor [weak self] in
                    self?.showError(msg)
                }
            case .terminalClosed:
                break
            default:
                break
            }
        }

        eventTask = Task { @MainActor [weak self] in
            for await event in created.events {
                guard let self, !Task.isCancelled else { return }
                self.handleTransportEvent(event)
            }
        }

        await created.connect()
        await refreshBridgeCapabilities()

        if mode != .demo {
            if let snap = try? await created.fetchState() {
                applySnapshot(snap)
            }
        }
        if let actions = try? await created.fetchActions(query: "") {
            actionsCatalog = actions.actions
        }
        if showSearchSheet && !searchQuery.isEmpty {
            await performSearchNow()
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        if phase == .active {
            // Invariant #10: NEVER auto-claim `bosun.active` on foreground!
            voice.refreshRouteOnForeground()
            Task { @MainActor [weak self] in
                await self?.transport?.handleForegroundWake()
            }
        }
    }

    func refreshState() async {
        guard let transport else { return }
        do {
            let snap = try await transport.fetchState()
            applySnapshot(snap)
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Deep Links (`rexapp://`)

    func handleDeepLink(_ url: URL) {
        guard let action = DeepLinkRouter.parse(url) else {
            return
        }
        switch action {
        case .pulse(let filter, let agents, let sessionId):
            dismissAllSheets()
            homeMode = .pulse
            compactPath.removeAll()
            if let filter { stateFilter = filter }
            selectedAgents = agents
            selectedSessionIDs = sessionId.map { [$0] } ?? []

        case .spaces(let sessionId):
            dismissAllSheets()
            homeMode = .spaces
            compactPath.removeAll()
            spacesSessionFilter = sessionId

        case .session(let blockId, let tab):
            dismissAllSheets()
            if blocks.contains(where: { $0.blockId == blockId }) {
                openBlock(blockId, tab: tab, pushCompact: true)
            } else {
                pendingLaunchBlockID = blockId
                pendingLaunchTab = tab
            }

        case .search(let query, let scope):
            dismissAllSheets()
            searchQuery = query
            searchScope = scope
            showSearchSheet = true
            Task { @MainActor [weak self] in
                await self?.performSearchNow()
            }

        case .voice(let mode, let blockId):
            // Opens Voice Sheet UI ONLY — never calls talkHere() or claims `bosun.active`!
            dismissAllSheets()
            if let mode {
                voice.placeState.mode = mode
            }
            if let blockId {
                voice.placeState.attachedBlockId = blockId
            }
            showVoiceSheet = true

        case .settings(let section):
            dismissAllSheets()
            settingsFocusSection = section
            showSettingsSheet = true

        case .theme(let id, let next):
            themeID = id
            if let next, !next.isEmpty, let nextURL = URL(string: "rexapp://\(next)") {
                handleDeepLink(nextURL)
            }

        case .demo(let bridge):
            dismissAllSheets()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let bridge, !bridge.isEmpty, await Self.quickProbeBridge(bridge) {
                    self.bridgeURL = bridge
                    await self.switchTransport(to: .bridge)
                } else {
                    await self.switchTransport(to: .demo)
                }
            }
        }
    }

    private func dismissAllSheets() {
        showSearchSheet = false
        showVoiceSheet = false
        showSettingsSheet = false
        showHostSheet = false
        showNewWorkspaceSheet = false
    }

    // MARK: - Transport Events

    private func handleTransportEvent(_ event: RexTransportEvent) {
        switch event {
        case .connectionChanged(let health):
            let wasConnected = Self.isConnected(connectionHealth)
            connectionHealth = health
            // A reconnect may land on a restarted bridge with different capabilities.
            if !wasConnected && Self.isConnected(health) {
                Task { @MainActor [weak self] in
                    await self?.refreshBridgeCapabilities()
                }
            }

        case .snapshot(let snap):
            discardPendingBlockUpserts()
            applySnapshot(snap)

        case .blockUpsert(let rev, let block, let attn, let nextCounts):
            enqueueBlockUpsert(revision: rev, block: block, attention: attn, counts: nextCounts)

        case .blockRemoved(let rev, let blockId, _, _, let attn, let nextCounts):
            flushPendingBlockUpserts()
            snapshotRevision = rev
            blocks.removeAll { $0.blockId == blockId }
            compactPath.removeAll { $0 == blockId }
            if selectedBlockID == blockId {
                selectedBlockID = isRegularLayout ? blocks.first?.blockId : nil
            }
            attentionCount = attn
            counts = nextCounts

        case .sessionsChanged(let rev, let nextSessions):
            snapshotRevision = rev
            sessions = nextSessions

        case .metaUpdated(let rev, let blockId, let meta):
            flushPendingBlockUpserts()
            snapshotRevision = rev
            if let idx = blocks.firstIndex(where: { $0.blockId == blockId }) {
                blocks[idx].meta = meta
                blocks = PulseSorting.sortBlocks(blocks)
                counts = PulseSorting.computeCounts(for: blocks)
                attentionCount = PulseSorting.computeAttentionCount(for: blocks)
            }

        case .terminalReady(
            let blockId, _, let cols, let rows, let mode2004, let altScreen, let owner, let reset,
            _,
            _
        ):
            let buf = terminalBuffer(for: blockId)
            if reset {
                buf.resetForSnapshot(
                    cols: cols,
                    rows: rows,
                    mode2004: mode2004,
                    altScreen: altScreen,
                    ownerClientId: owner
                )
            } else {
                buf.updateMeta(
                    cols: cols,
                    rows: rows,
                    mode2004: mode2004,
                    altScreen: altScreen,
                    ownerClientId: owner
                )
            }

        case .terminalData(let blockId, _, let payload):
            terminalBuffer(for: blockId).appendVT(payload)

        case .terminalMeta(
            let blockId, _, let cols, let rows, let mode2004, let altScreen, let owner, _
        ):
            terminalBuffer(for: blockId).updateMeta(
                cols: cols,
                rows: rows,
                mode2004: mode2004,
                altScreen: altScreen,
                ownerClientId: owner
            )

        case .terminalClosed, .focusChanged:
            break

        case .terminalError(_, _, let msg):
            showError(msg)

        case .transcriptAppend(let blockId, let newTurns):
            var current =
                transcriptsByBlockID[blockId]
                ?? TranscriptResponse(
                    ok: true,
                    blockId: blockId,
                    source: "live",
                    profilePath: nil,
                    sessionFile: nil,
                    hasMore: false,
                    nextCursor: nil,
                    totalTurns: 0,
                    turns: []
                )
            for turn in newTurns where !current.turns.contains(where: { $0.turnId == turn.turnId })
            {
                current.turns.append(turn)
            }
            transcriptsByBlockID[blockId] = current

        case .transcriptUpdate(let blockId, let updatedTurn):
            if var current = transcriptsByBlockID[blockId] {
                if let idx = current.turns.firstIndex(where: { $0.turnId == updatedTurn.turnId }) {
                    current.turns[idx] = updatedTurn
                } else {
                    current.turns.append(updatedTurn)
                }
                transcriptsByBlockID[blockId] = current
            }

        case .voicePlace(let vPlace):
            voice.applyPlaceUpdate(vPlace)

        case .voiceCaption(let segment):
            voice.appendCaption(segment)

        case .voiceWarning(let warning):
            voice.appendWarning(warning)

        case .protocolError(_, let message):
            showError(message)
        }
    }

    private func enqueueBlockUpsert(
        revision: UInt64,
        block: BlockSummary,
        attention: Int,
        counts nextCounts: StateCounts
    ) {
        let current =
            pendingBlockUpserts[block.blockId]
            ?? blocks.first(where: { $0.blockId == block.blockId })
        if current == block,
            (pendingUpsertAttention ?? attentionCount) == attention,
            (pendingUpsertCounts ?? counts) == nextCounts
        {
            return
        }
        pendingBlockUpserts[block.blockId] = block
        pendingUpsertRevision = revision
        pendingUpsertAttention = attention
        pendingUpsertCounts = nextCounts

        guard upsertFlushTask == nil else { return }
        upsertFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingBlockUpserts()
        }
    }

    private func flushPendingBlockUpserts() {
        upsertFlushTask?.cancel()
        upsertFlushTask = nil
        guard !pendingBlockUpserts.isEmpty else { return }
        let batch = pendingBlockUpserts
        pendingBlockUpserts.removeAll(keepingCapacity: true)
        let rev = pendingUpsertRevision
        let attn = pendingUpsertAttention
        let nextCounts = pendingUpsertCounts
        pendingUpsertRevision = nil
        pendingUpsertAttention = nil
        pendingUpsertCounts = nil

        if let rev {
            snapshotRevision = rev
        }
        var updated = blocks
        var changed = false
        for (blockId, block) in batch {
            if let idx = updated.firstIndex(where: { $0.blockId == blockId }) {
                if updated[idx] != block {
                    updated[idx] = block
                    changed = true
                }
            } else {
                updated.append(block)
                changed = true
            }
        }
        if changed {
            blocks = PulseSorting.sortBlocks(updated)
        }
        if let attn, attentionCount != attn {
            attentionCount = attn
        }
        if let nextCounts, counts != nextCounts {
            counts = nextCounts
        }
    }

    private func discardPendingBlockUpserts() {
        upsertFlushTask?.cancel()
        upsertFlushTask = nil
        pendingBlockUpserts.removeAll(keepingCapacity: true)
        pendingUpsertRevision = nil
        pendingUpsertAttention = nil
        pendingUpsertCounts = nil
    }

    private func clearActiveTerminalRelay() {
        let previous = activeTerminalRelay.withLock { current -> DirectTerminalStreamRelay? in
            let old = current
            current = nil
            return old
        }
        previous?.cancel()
    }

    private func applySnapshot(_ snap: StateSnapshot) {
        snapshotMode = snap.mode
        snapshotRevision = snap.revision
        snapshotGeneratedAt = snap.generatedAt
        hostInfo = snap.host
        sessions = snap.sessions
        blocks = PulseSorting.sortBlocks(snap.blocks)
        counts = PulseSorting.computeCounts(for: blocks)
        attentionCount = PulseSorting.computeAttentionCount(for: blocks)

        // Sync voice place only if we didn't activate a local demo call.
        if !(transportMode == .demo && voice.isConnected) {
            voice.applyPlaceUpdate(snap.voice)
        }

        if let pendingID = pendingLaunchBlockID {
            let tab = pendingLaunchTab
            pendingLaunchBlockID = nil
            pendingLaunchTab = nil
            if blocks.contains(where: { $0.blockId == pendingID }) {
                openBlock(pendingID, tab: tab, pushCompact: true)
            }
        } else if isRegularLayout && selectedBlockID == nil, let first = blocks.first {
            openBlock(first.blockId, tab: nil, pushCompact: false)
        }
    }

    // MARK: - Block Selection & Subscriptions

    func openBlock(_ blockId: String, tab: DetailTab? = nil, pushCompact: Bool = true) {
        guard let block = blocks.first(where: { $0.blockId == blockId }) else {
            return
        }
        selectedBlockID = blockId
        if let tab {
            activeTab = (tab == .stream && !supportsTranscriptAndGit) ? .terminal : tab
            hasExplicitTabSelection = true
        } else {
            activeTab = (block.hasTranscript && supportsTranscriptAndGit) ? .stream : .terminal
            hasExplicitTabSelection = false
        }
        if pushCompact && !isRegularLayout {
            if compactPath.last != blockId {
                compactPath = [blockId]
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadBlockResources(blockId: blockId)
            await self.syncSubscriptionsForActiveBlock()
            if block.unread {
                await self.setBlockMeta(blockId: blockId, unread: false)
            }
        }
    }

    func selectTab(_ tab: DetailTab) {
        activeTab = tab
        hasExplicitTabSelection = true
        Task { @MainActor [weak self] in
            await self?.syncSubscriptionsForActiveBlock()
            if let bid = self?.currentDisplayBlock?.blockId {
                await self?.loadBlockResources(blockId: bid)
            }
        }
    }

    func jumpToNextAttention() {
        let targets = PulseSorting.attentionTargets(in: blocks)
        guard !targets.isEmpty else {
            showToast("All clear — no panes waiting")
            return
        }
        if let currentID = currentDisplayBlock?.blockId,
            let currentIdx = targets.firstIndex(where: { $0.blockId == currentID })
        {
            attentionCycleIndex = (currentIdx + 1) % targets.count
        } else {
            attentionCycleIndex = attentionCycleIndex % targets.count
        }
        let target = targets[attentionCycleIndex]
        attentionCycleIndex = (attentionCycleIndex + 1) % targets.count
        openBlock(target.blockId, tab: nil, pushCompact: true)
    }

    func terminalBuffer(for blockId: String) -> TerminalBuffer {
        if let existing = terminalBuffers[blockId] {
            return existing
        }
        let buf = TerminalBuffer(blockId: blockId)
        terminalBuffers[blockId] = buf
        return buf
    }

    func loadBlockResources(blockId: String, force: Bool = false) async {
        guard let transport else { return }
        if !force {
            if inFlightResourceLoads.contains(blockId) {
                return
            }
            if let last = lastResourceLoadAt[blockId],
                Date().timeIntervalSince(last) < 0.75
            {
                return
            }
        }
        inFlightResourceLoads.insert(blockId)
        defer {
            inFlightResourceLoads.remove(blockId)
            lastResourceLoadAt[blockId] = Date()
        }

        async let detailTask = try? transport.fetchBlockDetail(blockId: blockId)
        async let transcriptTask = try? transport.fetchTranscript(blockId: blockId, limit: 60)
        async let diffTask = try? transport.fetchDiff(blockId: blockId)
        async let screenTask = try? transport.fetchScreen(
            blockId: blockId, lines: 2000, unwrap: true)

        if let detail = await detailTask {
            detailsByBlockID[blockId] = detail
        }
        if let tr = await transcriptTask {
            transcriptsByBlockID[blockId] = tr
        }
        if let diff = await diffTask {
            diffsByBlockID[blockId] = diff
        }
        if let screen = await screenTask {
            let buf = terminalBuffer(for: blockId)
            if buf.lines.isEmpty {
                buf.replaceWithScreen(screen)
            }
        }
    }

    func syncSubscriptionsForActiveBlock() async {
        guard let transport else { return }
        let blockId = currentDisplayBlock?.blockId

        if let active = activeTerminalSub, active.blockId != blockId {
            clearActiveTerminalRelay()
            await transport.unregisterBinaryStreamHandler(for: active.streamId)
            await transport.unsubscribeTerminal(blockId: active.blockId, streamId: active.streamId)
            terminalBuffer(for: active.blockId).setFitMode(false)
            activeTerminalSub = nil
        }

        if let prevTr = activeTranscriptSubBlockID, prevTr != blockId {
            await transport.unsubscribeTranscript(blockId: prevTr)
            activeTranscriptSubBlockID = nil
        }

        guard let blockId else { return }

        if activeTab == .terminal, activeTerminalSub == nil {
            let sid = nextStreamID
            nextStreamID = nextStreamID == 254 ? 1 : nextStreamID + 1
            activeTerminalSub = (blockId, sid)
            let buffer = terminalBuffer(for: blockId)
            let relay = DirectTerminalStreamRelay(streamId: sid, blockId: blockId, buffer: buffer)
            let previous = activeTerminalRelay.withLock { current -> DirectTerminalStreamRelay? in
                let old = current
                current = relay
                return old
            }
            previous?.cancel()
            await transport.registerBinaryStreamHandler(
                { payload in
                    relay.enqueueBytes(payload)
                },
                for: sid
            )
            // Always subscribe in Watch/Observe mode by default (never calls own_block).
            await transport.subscribeTerminal(
                blockId: blockId,
                streamId: sid,
                fitMode: false,
                cols: nil,
                rows: nil,
                history: 200
            )
        } else if activeTab == .stream, activeTranscriptSubBlockID != blockId {
            activeTranscriptSubBlockID = blockId
            await transport.subscribeTranscript(blockId: blockId)
        }
    }

    // MARK: - Filters & Sections

    func toggleAgentFilter(_ agent: AgentKind) {
        if selectedAgents.contains(agent) {
            selectedAgents.remove(agent)
        } else {
            selectedAgents.insert(agent)
        }
    }

    func toggleSessionFilter(_ sessionId: String) {
        if selectedSessionIDs.contains(sessionId) {
            selectedSessionIDs.remove(sessionId)
        } else {
            selectedSessionIDs.insert(sessionId)
        }
    }

    func clearFilters() {
        stateFilter = .all
        backendFilter = .all
        selectedAgents.removeAll()
        selectedSessionIDs.removeAll()
    }

    func toggleSection(_ kind: PulseSectionKind) {
        if collapsedSections.contains(kind) {
            collapsedSections.remove(kind)
        } else {
            collapsedSections.insert(kind)
        }
    }

    // MARK: - Block Actions & Guarded Input

    func setBlockMeta(
        blockId: String,
        pinned: Bool? = nil,
        muted: Bool? = nil,
        unread: Bool? = nil
    ) async {
        guard let transport else { return }
        do {
            _ = try await transport.updateBlockMeta(
                blockId: blockId,
                pinned: pinned,
                muted: muted,
                unread: unread
            )
        } catch {
            showError(error.localizedDescription)
        }
    }

    func sendMessage(
        blockId: String,
        text: String,
        forceWhileTyping: Bool = false,
        allowUnsafeNewlines: Bool = false,
        flattenNewlines: Bool = false
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let transport else {
            return false
        }
        isSendingByBlockID[blockId] = true
        defer { isSendingByBlockID[blockId] = false }

        // A blocked pane refuses a plain message. While its prompt takes free text, the draft is
        // the answer.
        if let prompt = blocks.first(where: { $0.blockId == blockId })?.prompt,
            prompt.takesComposerReply,
            let option = prompt.customReplyOption
        {
            return await replyToPrompt(prompt, option: option, text: trimmed, pendingText: text)
        }

        // Local unique idempotency UUID per send attempt.
        let req = SendRequest(
            text: text,
            submit: true,
            idempotencyKey: UUID().uuidString.lowercased(),
            forceWhileTyping: forceWhileTyping,
            allowUnsafeNewlines: allowUnsafeNewlines,
            flattenNewlines: flattenNewlines
        )

        do {
            _ = try await transport.sendMessage(blockId: blockId, request: req)
            draftStore.clearDraft(for: blockId)
            composerBannerByBlockID.removeValue(forKey: blockId)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return true
        } catch let apiErr as RexAPIError {
            composerBannerByBlockID[blockId] = ComposerBanner(
                code: apiErr.code,
                message: apiErr.message,
                draftPreview: apiErr.draftPreview,
                pendingText: text,
                retryable: apiErr.retryable
            )
            return false
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    /// Sends the draft as the prompt's typed reply. A failed answer keeps the draft, like a failed
    /// send does.
    private func replyToPrompt(
        _ prompt: PromptCard,
        option: PromptOption,
        text: String,
        pendingText: String
    ) async -> Bool {
        guard let transport else { return false }
        let blockId = prompt.blockId

        let req = PromptAnswerRequest(
            promptId: prompt.promptId,
            optionId: option.optionId,
            fingerprint: prompt.fingerprint,
            confirmed: true,
            customText: text,
            idempotencyKey: UUID().uuidString.lowercased()
        )

        do {
            _ = try await transport.answerPrompt(blockId: blockId, request: req)
            draftStore.clearDraft(for: blockId)
            composerBannerByBlockID.removeValue(forKey: blockId)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("Reply sent")
            return true
        } catch let apiErr as RexAPIError {
            composerBannerByBlockID[blockId] = ComposerBanner(
                code: apiErr.code,
                message: apiErr.message,
                draftPreview: apiErr.draftPreview,
                pendingText: pendingText,
                retryable: apiErr.retryable
            )
            return false
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    /// Escape on a question picker: the agent is told the question was declined.
    func dismissPrompt(_ prompt: PromptCard) async {
        guard prompt.canDismiss else { return }
        await sendNamedKey(blockId: prompt.blockId, key: .escape)
    }

    func dismissComposerBanner(for blockId: String) {
        composerBannerByBlockID.removeValue(forKey: blockId)
    }

    func sendNamedKey(blockId: String, key: NamedKey) async {
        guard let transport else { return }
        do {
            _ = try await transport.sendKey(
                blockId: blockId,
                key: key,
                idempotencyKey: UUID().uuidString.lowercased()
            )
        } catch {
            showError(error.localizedDescription)
        }
    }

    func sendRawTerminalData(blockId: String, data: String) async {
        await transport?.sendTerminalRawInput(blockId: blockId, data: data)
    }

    // MARK: - Key bar

    /// A tap on the key bar: Ctrl and Alt arm or release, every other key is sent.
    func pressBarKey(_ key: BarKey, blockId: String) {
        switch key {
        case .ctrl:
            keyBarCtrl = keyBarCtrl.afterTap

        case .alt:
            keyBarAlt = keyBarAlt.afterTap

        default:
            let stroke = KeyBarModel.encode(
                key,
                ctrl: keyBarCtrl.isActive,
                alt: keyBarAlt.isActive
            )

            if let stroke {
                sendStroke(stroke, blockId: blockId)
            }
        }
    }

    /// A long press on Ctrl or Alt locks it until it is tapped again.
    func lockBarModifier(_ key: BarKey) {
        switch key {
        case .ctrl: keyBarCtrl = keyBarCtrl.afterLongPress
        case .alt: keyBarAlt = keyBarAlt.afterLongPress
        default: break
        }
    }

    /// A character typed while Ctrl or Alt is held goes to the terminal as a chord. Returns
    /// false when no modifier applies, and the character belongs in the draft.
    func typeWithModifiers(_ ch: Character, blockId: String) -> Bool {
        let stroke = KeyBarModel.encodeTyped(
            ch,
            ctrl: keyBarCtrl.isActive,
            alt: keyBarAlt.isActive
        )

        guard let stroke else { return false }

        sendStroke(stroke, blockId: blockId)

        return true
    }

    /// Sends one stroke and spends any one-shot modifier, whichever path the stroke takes.
    private func sendStroke(_ stroke: KeyStroke, blockId: String) {
        keyBarCtrl = keyBarCtrl.afterKey
        keyBarAlt = keyBarAlt.afterKey

        Task {
            switch stroke {
            case .named(let key): await sendNamedKey(blockId: blockId, key: key)
            case .raw(let data): await sendRawTerminalData(blockId: blockId, data: data)
            }
        }
    }

    func answerPrompt(
        blockId: String,
        prompt: PromptCard,
        option: PromptOption,
        confirmed: Bool,
        customText: String? = nil
    ) async {
        guard let transport else { return }
        isAnsweringPromptByBlockID[blockId] = true
        defer { isAnsweringPromptByBlockID[blockId] = false }

        let req = PromptAnswerRequest(
            promptId: prompt.promptId,
            optionId: option.optionId,
            fingerprint: prompt.fingerprint,
            confirmed: confirmed,
            customText: customText,
            idempotencyKey: UUID().uuidString.lowercased()
        )
        do {
            _ = try await transport.answerPrompt(blockId: blockId, request: req)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("Answered: \(option.shortLabel)")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func toggleTerminalFit(blockId: String, fit: Bool, cols: Int, rows: Int) async {
        guard let transport else { return }
        let buf = terminalBuffer(for: blockId)
        do {
            let resp = try await transport.ownBlock(
                blockId: blockId,
                take: fit,
                cols: fit ? cols : nil,
                rows: fit ? rows : nil
            )
            buf.setFitMode(resp.owned)
            buf.updateMeta(
                cols: resp.cols,
                rows: resp.rows,
                mode2004: nil,
                altScreen: nil,
                ownerClientId: resp.ownerClientId
            )
        } catch {
            showError(error.localizedDescription)
        }
    }

    func focusOnMac(blockId: String) async {
        guard let transport else { return }
        do {
            _ = try await transport.focusOnMac(blockId: blockId)
            showToast("Focused pane on \(hostInfo.hostName)")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func performCommandAction(_ action: RexActionItem, block: BlockSummary?, confirmed: Bool) async
    {
        guard let transport else { return }
        do {
            _ = try await transport.performAction(
                name: action.name,
                sessionId: block?.sessionId,
                windowId: block?.windowId,
                blockId: action.requiresBlock ? block?.blockId : nil,
                confirmed: confirmed
            )
            showToast("Ran \(action.label)")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind,
        backend: String? = nil,
        machine: String? = nil
    ) async {
        guard let transport else { return }
        do {
            let resp = try await transport.createSession(
                label: label,
                cwd: cwd,
                preset: preset,
                backend: backend,
                machine: machine
            )
            if transportMode != .demo {
                await refreshState()
            }
            if !resp.blockId.isEmpty {
                openBlock(resp.blockId, tab: nil, pushCompact: true)
            }
            showToast("Created session")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func createWindow(sessionId: String, label: String?, cwd: String?, preset: AgentKind) async {
        guard let transport else { return }
        do {
            let resp = try await transport.createWindow(
                sessionId: sessionId,
                label: label,
                cwd: cwd,
                preset: preset
            )
            if transportMode != .demo {
                await refreshState()
            }
            if !resp.blockId.isEmpty {
                openBlock(resp.blockId, tab: nil, pushCompact: true)
            }
            showToast("Created window")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func splitBlock(blockId: String, direction: String, preset: AgentKind = .shell) async {
        guard let transport else { return }
        do {
            let resp = try await transport.splitBlock(
                blockId: blockId,
                direction: direction,
                cwd: nil,
                preset: preset
            )
            if transportMode != .demo {
                await refreshState()
            }
            if !resp.blockId.isEmpty {
                openBlock(resp.blockId, tab: nil, pushCompact: true)
            }
            showToast(direction == "down" ? "Split pane down" : "Split pane right")
        } catch {
            showError(error.localizedDescription)
        }
    }

    func closeBlock(blockId: String, confirmed: Bool) async {
        guard let transport else { return }
        do {
            let resp = try await transport.closeBlock(blockId: blockId, confirmed: confirmed)
            if transportMode != .demo {
                await refreshState()
            }
            if resp.emptySessionRemaining {
                showToast("Pane closed (empty session kept)")
            } else {
                showToast("Pane closed")
            }
        } catch {
            showError(error.localizedDescription)
        }
    }

    func readLastTurnAloud(for blockId: String) {
        if let turns = transcriptsByBlockID[blockId]?.turns,
            let lastAssistant = turns.last(where: { $0.role == "assistant" })
        {
            dictation.speakLastTurn(lastAssistant.text)
            showToast("Reading last turn aloud")
            return
        }
        if let block = blocks.first(where: { $0.blockId == blockId }), !block.lastWords.isEmpty {
            dictation.speakLastTurn(block.lastWords)
            showToast("Reading status aloud")
        }
    }

    // MARK: - Unified Search

    func scheduleSearch() {
        searchDebounceTask?.cancel()
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            searchResults = nil
            isSearching = false
            return
        }
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            await self?.performSearchNow()
        }
    }

    func performSearchNow() async {
        guard let transport else { return }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = nil
            return
        }
        isSearching = true
        defer { isSearching = false }
        do {
            searchResults = try await transport.search(
                query: trimmed,
                scope: searchScope,
                limit: 50
            )
        } catch {
            showError(error.localizedDescription)
        }
    }

    // MARK: - Tailscale Quick Launch & Toasts

    func openTailscaleApp() {
        guard let appURL = URL(string: "tailscale://"),
            let storeURL = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")
        else { return }
        if UIApplication.shared.canOpenURL(appURL) {
            UIApplication.shared.open(appURL)
        } else {
            UIApplication.shared.open(storeURL)
        }
    }

    func showToast(_ message: String) {
        lastErrorToast = nil
        lastStatusToast = message
        scheduleToastClear()
    }

    func showError(_ message: String) {
        lastStatusToast = nil
        lastErrorToast = message
        scheduleToastClear()
    }

    private func scheduleToastClear() {
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            self?.lastStatusToast = nil
            self?.lastErrorToast = nil
        }
    }

    // MARK: - File Attach

    private func refreshBridgeCapabilities() async {
        guard let transport else { return }
        let generation = capabilitiesGeneration

        guard let health = try? await transport.fetchHealth() else {
            return
        }
        // Drop a late answer from a transport that has since been replaced.
        guard generation == capabilitiesGeneration else {
            return
        }
        bridgeCapabilities = health.capabilities ?? []
    }

    static func makeUploadHandler(_ transport: any RexTransport) -> BlockFileUploadHandler {
        { blockId, file, progress in
            try await transport.uploadBlockFile(
                blockId: blockId,
                fileURL: file.localURL,
                fileName: file.fileName,
                contentType: file.contentType,
                progress: progress
            )
        }
    }

    private static func isConnected(_ health: ConnectionHealth) -> Bool {
        if case .connected = health {
            return true
        }
        return false
    }

    private static func quickProbeBridge(_ urlString: String) async -> Bool {
        let base = TransportURLHelper.normalizedBaseURL(urlString)
        var req = URLRequest(url: base.appendingPathComponent("api/health"))
        req.timeoutInterval = 1.2
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(code)
        } catch {
            return false
        }
    }
}
