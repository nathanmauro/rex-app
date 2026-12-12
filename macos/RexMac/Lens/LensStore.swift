import AppKit
import Foundation
import Observation
import RexCore

/// Single page stored inside `LensStore`'s 12-page LRU transcript cache (§3.2).
public struct TranscriptCachePage: Equatable, Sendable {
    public let pageId: String
    public var turns: [TranscriptTurn]
    public let oldestCursor: String?
    public let newestCursor: String?
    public let generation: String?

    public init(
        pageId: String,
        turns: [TranscriptTurn],
        oldestCursor: String?,
        newestCursor: String?,
        generation: String?
    ) {
        self.pageId = pageId
        self.turns = turns
        self.oldestCursor = oldestCursor
        self.newestCursor = newestCursor
        self.generation = generation
    }
}

/// Key identifying either a block's root transcript (`agentId == nil`) or a pinned stage transcript.
public struct TranscriptStreamKey: Hashable, Sendable {
    public let blockId: String
    public let agentId: String?

    public init(blockId: String, agentId: String? = nil) {
        self.blockId = blockId
        self.agentId = agentId
    }
}

/// Ordered stream state kept natively so `WKWebView` stays a stateless renderer (§3.1).
public struct TranscriptStreamState: Equatable, Sendable {
    public var source: String
    public var totalTurns: Int
    public var hasMore: Bool
    public var nextCursor: String?
    public var generation: String?
    /// Oldest page first, newest page last.
    public var pageOrder: [String]
    public var isLoading: Bool
    public var isLoadingOlder: Bool
    public var errorMessage: String?

    public static let empty = TranscriptStreamState(
        source: "none",
        totalTurns: 0,
        hasMore: false,
        nextCursor: nil,
        generation: nil,
        pageOrder: [],
        isLoading: false,
        isLoadingOlder: false,
        errorMessage: nil
    )
}

/// Native source of truth for per-block lens tabs, diff state, viewed file hashes, lineage,
/// commands, and 12-page LRU transcript caching.
@MainActor
@Observable
public final class LensStore {
    public static let maxCachedTranscriptPages = 12
    public static let defaultPageSize = 60
    /// Pinned stage tabs kept per block; the least recently used inactive one is dropped beyond it.
    public static let maxPinnedStageTabs = 8

    private static let tabsStorageKey = "dev.nathan.rex.mac.lensTabs.v1"
    private static let viewedStorageKey = "dev.nathan.rex.mac.diffViewed.v1"

    public private(set) var provider: any LensDataProviding
    public let mediaCache: MediaCache

    // Per-block tab state
    private var tabsByBlock: [String: [LensTab]] = [:]
    private var activeTabByBlock: [String: LensTab] = [:]
    /// Stage tab agent IDs per block, least recently used first.
    private var stageTabUseOrder: [String: [String]] = [:]

    // Per-block diff controls + persisted viewed checkboxes (`"\(fileId):\(patchHash)"`)
    private var diffStateByBlock: [String: LensDiffState] = [:]
    public private(set) var viewedKeys: Set<String> = []

    // Native caches
    public private(set) var lineageByBlock: [String: LineageResponse] = [:]
    public private(set) var lineageLoading: Set<String> = []
    public private(set) var lineageErrors: [String: String] = [:]
    public private(set) var selectedRunByBlock: [String: String] = [:]

    public private(set) var commandsByBlock: [String: CommandsResponse] = [:]
    public private(set) var commandsLoading: Set<String> = []
    public private(set) var commandsErrors: [String: String] = [:]

    public private(set) var diffByBlock: [String: DiffResponse] = [:]
    public private(set) var diffLoading: Set<String> = []
    public private(set) var diffErrors: [String: String] = [:]

    // 12-page LRU transcript cache
    private var transcriptStreams: [TranscriptStreamKey: TranscriptStreamState] = [:]
    private var pageStorage: [String: TranscriptCachePage] = [:]
    private var pageLRU: [String] = []

    // Kind-4 overflow text cache (keyed by `"\(blockId)|\(mediaId)"`)
    public private(set) var overflowTextCache: [String: String] = [:]

    // Bumped whenever WebView-visible state mutates so `LensWebView` pushes fresh JSON.
    public private(set) var webRenderRevision: UInt64 = 0

    // Toast feedback for user actions (copy, Quick Look error, etc.)
    public var statusBanner: String?

    private let defaults: UserDefaults
    private var activeBlockSubscriptions: Set<String> = []
    private var stagePageCounter = 0

    public init(
        provider: any LensDataProviding = DemoLensDataProvider(),
        defaults: UserDefaults = .standard
    ) {
        self.provider = provider
        self.defaults = defaults
        self.mediaCache = MediaCache(provider: provider)
        loadPersistedTabs()
        loadPersistedViewed()
    }

    public func setProvider(_ next: any LensDataProviding) {
        provider = next
        lineageByBlock.removeAll()
        lineageErrors.removeAll()
        commandsByBlock.removeAll()
        commandsErrors.removeAll()
        diffByBlock.removeAll()
        diffErrors.removeAll()
        transcriptStreams.removeAll()
        pageStorage.removeAll()
        pageLRU.removeAll()
        overflowTextCache.removeAll()
        bumpWebRevision()

        Task {
            await mediaCache.updateProvider(next)
        }
    }

    // MARK: - Tab Management

    public func tabs(for blockId: String) -> [LensTab] {
        tabsByBlock[blockId] ?? LensTab.defaultTabs
    }

    public func activeTab(for blockId: String) -> LensTab {
        if let active = activeTabByBlock[blockId], tabs(for: blockId).contains(active) {
            return active
        }
        return tabs(for: blockId).first ?? .builtin(.lineage)
    }

    public func selectTab(_ tab: LensTab, for blockId: String) {
        var current = tabs(for: blockId)
        let isNew = !current.contains(tab)
        if isNew {
            current.append(tab)
        }
        activeTabByBlock[blockId] = tab
        if let agentId = tab.stageAgentId {
            touchStageTab(agentId, for: blockId)
        }
        if isNew {
            tabsByBlock[blockId] = cappedStageTabs(current, for: blockId)
        }
        persistTabs()
        bumpWebRevision()
        ensureLoaded(tab: tab, for: blockId)
    }

    public func openBuiltin(_ kind: BuiltinLensKind, for blockId: String) {
        selectTab(.builtin(kind), for: blockId)
    }

    public func openStage(
        agentId: String,
        label: String,
        verdict: String? = nil,
        phaseTitle: String? = nil,
        for blockId: String
    ) {
        var current = tabs(for: blockId)
        let tab = LensTab.stage(
            agentId: agentId,
            label: label,
            verdict: verdict,
            phaseTitle: phaseTitle
        )
        if let existingIndex = current.firstIndex(where: { $0.stageAgentId == agentId }) {
            current[existingIndex] = tab
        } else {
            current.append(tab)
        }
        activeTabByBlock[blockId] = tab
        touchStageTab(agentId, for: blockId)
        tabsByBlock[blockId] = cappedStageTabs(current, for: blockId)
        persistTabs()
        bumpWebRevision()

        Task {
            await provider.subscribeStageTranscript(blockId: blockId, agentId: agentId)
            await loadTranscript(blockId: blockId, agentId: agentId, force: false)
        }
    }

    public func closeTab(_ tab: LensTab, for blockId: String) {
        var current = tabs(for: blockId)
        guard let index = current.firstIndex(of: tab) else {
            return
        }
        guard current.count > 1 else {
            return
        }
        current.remove(at: index)
        tabsByBlock[blockId] = current
        if let agentId = tab.stageAgentId {
            stageTabUseOrder[blockId]?.removeAll { $0 == agentId }
        }

        if activeTabByBlock[blockId] == tab {
            let nextIndex = min(index, current.count - 1)
            let nextTab = current[nextIndex]
            activeTabByBlock[blockId] = nextTab
            ensureLoaded(tab: nextTab, for: blockId)
        }
        persistTabs()
        bumpWebRevision()
    }

    private func touchStageTab(_ agentId: String, for blockId: String) {
        var order = stageTabUseOrder[blockId] ?? []
        order.removeAll { $0 == agentId }
        order.append(agentId)
        stageTabUseOrder[blockId] = order
    }

    /// Drops least recently used stage tabs beyond `maxPinnedStageTabs`, never the active tab.
    private func cappedStageTabs(_ tabs: [LensTab], for blockId: String) -> [LensTab] {
        let stageIds = tabs.compactMap(\.stageAgentId)
        guard stageIds.count > Self.maxPinnedStageTabs else {
            return tabs
        }

        // Stage tabs without a recorded use count as oldest, in tab order.
        let recorded = (stageTabUseOrder[blockId] ?? []).filter(stageIds.contains)
        let unrecorded = stageIds.filter { !recorded.contains($0) }
        var order = unrecorded + recorded
        let activeId = activeTabByBlock[blockId]?.stageAgentId

        var kept = tabs
        var overflow = stageIds.count - Self.maxPinnedStageTabs
        while overflow > 0, let victim = order.first(where: { $0 != activeId }) {
            order.removeAll { $0 == victim }
            kept.removeAll { $0.stageAgentId == victim }
            overflow -= 1
        }
        stageTabUseOrder[blockId] = order
        return kept
    }

    public func closeActiveTab(for blockId: String) {
        closeTab(activeTab(for: blockId), for: blockId)
    }

    public func selectTab(at index: Int, for blockId: String) {
        let current = tabs(for: blockId)
        guard index >= 0, index < current.count else {
            return
        }
        selectTab(current[index], for: blockId)
    }

    public func refreshActive(for blockId: String) {
        let tab = activeTab(for: blockId)
        switch tab {
        case .builtin(.lineage):
            Task { await loadLineage(blockId: blockId, force: true) }
        case .builtin(.changes):
            Task { await loadDiff(blockId: blockId, force: true) }
        case .builtin(.transcript):
            Task { await loadTranscript(blockId: blockId, agentId: nil, force: true) }
        case .builtin(.commands):
            Task { await loadCommands(blockId: blockId, force: true) }
        case .builtin(.bosun):
            break
        case .stage(let agentId, _, _, _):
            Task { await loadTranscript(blockId: blockId, agentId: agentId, force: true) }
        }
    }

    public func activateBlock(_ blockId: String) {
        if !activeBlockSubscriptions.contains(blockId) {
            activeBlockSubscriptions.insert(blockId)
            Task { await provider.subscribeLineage(blockId: blockId) }
        }
        ensureLoaded(tab: activeTab(for: blockId), for: blockId)
        bumpWebRevision()
    }

    public func deactivateBlock(_ blockId: String) {
        if activeBlockSubscriptions.remove(blockId) != nil {
            Task { await provider.unsubscribeLineage(blockId: blockId) }
        }
    }

    public func ensureLoaded(tab: LensTab, for blockId: String) {
        switch tab {
        case .builtin(.lineage):
            if lineageByBlock[blockId] == nil && !lineageLoading.contains(blockId) {
                Task { await loadLineage(blockId: blockId, force: false) }
            }
        case .builtin(.changes):
            if diffByBlock[blockId] == nil && !diffLoading.contains(blockId) {
                Task { await loadDiff(blockId: blockId, force: false) }
            }
        case .builtin(.transcript):
            let key = TranscriptStreamKey(blockId: blockId, agentId: nil)
            let state = transcriptStreams[key]
            if state == nil
                || (state?.pageOrder.isEmpty == true && state?.isLoading == false
                    && state?.errorMessage == nil)
            {
                Task { await loadTranscript(blockId: blockId, agentId: nil, force: false) }
            }
        case .builtin(.commands):
            if commandsByBlock[blockId] == nil && !commandsLoading.contains(blockId) {
                Task { await loadCommands(blockId: blockId, force: false) }
            }
        case .builtin(.bosun):
            break
        case .stage(let agentId, _, _, _):
            let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
            let state = transcriptStreams[key]
            if state == nil
                || (state?.pageOrder.isEmpty == true && state?.isLoading == false
                    && state?.errorMessage == nil)
            {
                Task { await loadTranscript(blockId: blockId, agentId: agentId, force: false) }
            }
        }
    }

    // MARK: - Lineage

    public func selectedRunId(for blockId: String) -> String? {
        guard let lineage = lineageByBlock[blockId] else { return nil }
        if let saved = selectedRunByBlock[blockId],
            lineage.runs.contains(where: { $0.runId == saved })
        {
            return saved
        }
        return lineage.runs.first?.runId
    }

    public func selectRun(_ runId: String, for blockId: String) {
        selectedRunByBlock[blockId] = runId
    }

    public func handleLineageInvalidation(blockId: String, etag: String) {
        if let existing = lineageByBlock[blockId], existing.etag == etag {
            return
        }
        Task { await loadLineage(blockId: blockId, force: true) }
    }

    public func loadLineage(blockId: String, force: Bool) async {
        if !force, lineageByBlock[blockId] != nil {
            return
        }
        guard !lineageLoading.contains(blockId) else { return }
        lineageLoading.insert(blockId)
        lineageErrors.removeValue(forKey: blockId)
        defer { lineageLoading.remove(blockId) }

        do {
            let response = try await provider.fetchLineage(blockId: blockId)
            if let existing = lineageByBlock[blockId], !force, existing.etag == response.etag {
                return
            }
            lineageByBlock[blockId] = response
            if selectedRunByBlock[blockId] == nil, let first = response.runs.first {
                selectedRunByBlock[blockId] = first.runId
            }
        } catch {
            lineageErrors[blockId] = error.localizedDescription
        }
    }

    /// Resolves stage metadata for a handoff `agentId` if lineage is cached.
    public func stageMetadata(
        agentId: String,
        for blockId: String
    ) -> (label: String, verdict: String?, phaseTitle: String?, stage: LineageStage?) {
        if let lineage = lineageByBlock[blockId] {
            for run in lineage.runs {
                for phase in run.phases {
                    if let stage = phase.stages.first(where: { $0.agentId == agentId }) {
                        return (stage.label, stage.verdict, phase.title, stage)
                    }
                }
            }
            if let agent = lineage.agents.first(where: { $0.agentId == agentId }) {
                return (agent.label, agent.status, agent.agentType, nil)
            }
        }
        return (agentId, nil, nil, nil)
    }

    // MARK: - Commands

    public func loadCommands(blockId: String, agentId: String? = nil, force: Bool) async {
        if !force, commandsByBlock[blockId] != nil {
            return
        }
        guard !commandsLoading.contains(blockId) else { return }
        commandsLoading.insert(blockId)
        commandsErrors.removeValue(forKey: blockId)
        defer { commandsLoading.remove(blockId) }

        do {
            let response = try await provider.fetchCommands(
                blockId: blockId,
                agentId: agentId,
                before: nil,
                limit: 100
            )
            commandsByBlock[blockId] = response
        } catch {
            commandsErrors[blockId] = error.localizedDescription
        }
    }

    public func loadOlderCommands(blockId: String, agentId: String? = nil) async {
        guard let current = commandsByBlock[blockId],
            current.hasMore,
            let before = current.nextBefore,
            !commandsLoading.contains(blockId)
        else {
            return
        }
        commandsLoading.insert(blockId)
        defer { commandsLoading.remove(blockId) }

        do {
            let older = try await provider.fetchCommands(
                blockId: blockId,
                agentId: agentId,
                before: before,
                limit: 100
            )
            var seen = Set(older.commands.map(\.id))
            let merged = older.commands + current.commands.filter { seen.insert($0.id).inserted }
            commandsByBlock[blockId] = CommandsResponse(
                ok: true,
                protocolVersion: current.protocolVersion,
                blockId: blockId,
                source: current.source,
                commands: merged,
                hasMore: older.hasMore,
                nextBefore: older.nextBefore
            )
        } catch {
            commandsErrors[blockId] = error.localizedDescription
        }
    }

    // MARK: - Diff & Viewed Checkboxes

    public func diffState(for blockId: String) -> LensDiffState {
        diffStateByBlock[blockId] ?? LensDiffState()
    }

    public func updateDiffState(for blockId: String, _ mutate: (inout LensDiffState) -> Void) {
        var state = diffState(for: blockId)
        let prevMode = state.mode
        let prevBase = state.selectedBase
        mutate(&state)
        diffStateByBlock[blockId] = state
        bumpWebRevision()

        if state.mode != prevMode || state.selectedBase != prevBase {
            Task { await loadDiff(blockId: blockId, force: true) }
        }
    }

    public func viewedStorageKey(fileId: String, patchHash: String) -> String {
        "\(fileId):\(patchHash)"
    }

    public func isFileViewed(fileId: String, patchHash: String) -> Bool {
        viewedKeys.contains(viewedStorageKey(fileId: fileId, patchHash: patchHash))
    }

    public func setFileViewed(fileId: String, patchHash: String, viewed: Bool) {
        let key = viewedStorageKey(fileId: fileId, patchHash: patchHash)
        if viewed {
            viewedKeys.insert(key)
        } else {
            viewedKeys.remove(key)
        }
        persistViewed()
        bumpWebRevision()
    }

    public func loadDiff(blockId: String, force: Bool) async {
        if !force, diffByBlock[blockId] != nil {
            return
        }
        guard !diffLoading.contains(blockId) else { return }
        diffLoading.insert(blockId)
        diffErrors.removeValue(forKey: blockId)
        bumpWebRevision()
        defer {
            diffLoading.remove(blockId)
            bumpWebRevision()
        }

        let state = diffState(for: blockId)
        do {
            let response = try await provider.fetchExtendedDiff(
                blockId: blockId,
                mode: state.mode.rawValue,
                base: state.mode == .branch ? state.selectedBase : nil,
                path: nil
            )
            diffByBlock[blockId] = response
        } catch {
            diffErrors[blockId] = error.localizedDescription
        }
    }

    // MARK: - 12-Page LRU Transcript Cache

    public func transcriptState(blockId: String, agentId: String? = nil) -> TranscriptStreamState {
        transcriptStreams[TranscriptStreamKey(blockId: blockId, agentId: agentId)] ?? .empty
    }

    public func transcriptPages(blockId: String, agentId: String? = nil) -> [TranscriptCachePage] {
        let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
        guard let state = transcriptStreams[key] else { return [] }
        return state.pageOrder.compactMap { pageStorage[$0] }
    }

    public var cachedTranscriptPageCount: Int {
        pageStorage.count
    }

    public func loadTranscript(
        blockId: String,
        agentId: String?,
        force: Bool
    ) async {
        let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
        var state = transcriptStreams[key] ?? .empty
        if !force, !state.pageOrder.isEmpty {
            return
        }
        guard !state.isLoading else { return }

        state.isLoading = true
        state.errorMessage = nil
        transcriptStreams[key] = state
        bumpWebRevision()

        do {
            let response: TranscriptResponse
            if let agentId {
                response = try await provider.fetchStageTranscript(
                    blockId: blockId,
                    agentId: agentId,
                    before: nil,
                    limit: Self.defaultPageSize
                )
            } else {
                response = try await provider.fetchTranscriptPage(
                    blockId: blockId,
                    before: nil,
                    limit: Self.defaultPageSize
                )
            }

            // Clear old pages belonging to this stream on fresh reload.
            evictStreamPages(for: key)

            let pageId = nextPageID(for: key)
            let page = TranscriptCachePage(
                pageId: pageId,
                turns: response.turns,
                oldestCursor: response.cursor?.oldest ?? response.turns.first?.byteCursor,
                newestCursor: response.cursor?.newest ?? response.turns.last?.byteCursor,
                generation: response.cursor?.generation
            )
            insertPageIntoLRU(page)

            transcriptStreams[key] = TranscriptStreamState(
                source: response.source,
                totalTurns: response.totalTurns,
                hasMore: response.hasMore,
                nextCursor: response.nextCursor ?? response.cursor?.oldest,
                generation: response.cursor?.generation,
                pageOrder: response.turns.isEmpty ? [] : [pageId],
                isLoading: false,
                isLoadingOlder: false,
                errorMessage: nil
            )
            bumpWebRevision()
        } catch {
            var failed = transcriptStreams[key] ?? .empty
            failed.isLoading = false
            failed.errorMessage = error.localizedDescription
            transcriptStreams[key] = failed
            bumpWebRevision()
        }
    }

    public func loadOlderTranscript(
        blockId: String,
        agentId: String?,
        before explicitBefore: String? = nil
    ) async {
        let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
        guard var state = transcriptStreams[key],
            state.hasMore,
            !state.isLoadingOlder
        else {
            return
        }
        let cursor = explicitBefore ?? state.nextCursor
        guard let cursor, !cursor.isEmpty else { return }

        state.isLoadingOlder = true
        state.errorMessage = nil
        transcriptStreams[key] = state
        bumpWebRevision()

        do {
            let response: TranscriptResponse
            if let agentId {
                response = try await provider.fetchStageTranscript(
                    blockId: blockId,
                    agentId: agentId,
                    before: cursor,
                    limit: Self.defaultPageSize
                )
            } else {
                response = try await provider.fetchTranscriptPage(
                    blockId: blockId,
                    before: cursor,
                    limit: Self.defaultPageSize
                )
            }

            var updated = transcriptStreams[key] ?? .empty
            updated.isLoadingOlder = false

            // Generation changed while paging: reload from head so cursors stay consistent.
            if let prevGen = updated.generation,
                let nextGen = response.cursor?.generation,
                prevGen != nextGen
            {
                transcriptStreams[key] = updated
                await loadTranscript(blockId: blockId, agentId: agentId, force: true)
                return
            }

            if !response.turns.isEmpty {
                let pageId = nextPageID(for: key)
                let page = TranscriptCachePage(
                    pageId: pageId,
                    turns: response.turns,
                    oldestCursor: response.cursor?.oldest ?? response.turns.first?.byteCursor,
                    newestCursor: response.cursor?.newest ?? response.turns.last?.byteCursor,
                    generation: response.cursor?.generation
                )
                insertPageIntoLRU(page)
                updated.pageOrder.insert(pageId, at: 0)
            }

            updated.hasMore = response.hasMore
            updated.nextCursor = response.nextCursor ?? response.cursor?.oldest
            updated.totalTurns = max(updated.totalTurns, response.totalTurns)
            transcriptStreams[key] = updated
            bumpWebRevision()
        } catch let apiErr as RexAPIError
            where apiErr.statusCode == 409 && apiErr.code == "cursor_stale"
        {
            // §5.7: stale generation cursor -> reload latest head cleanly.
            var reset = transcriptStreams[key] ?? .empty
            reset.isLoadingOlder = false
            transcriptStreams[key] = reset
            await loadTranscript(blockId: blockId, agentId: agentId, force: true)
        } catch {
            var failed = transcriptStreams[key] ?? .empty
            failed.isLoadingOlder = false
            failed.errorMessage = error.localizedDescription
            transcriptStreams[key] = failed
            bumpWebRevision()
        }
    }

    public func appendLiveTurns(
        blockId: String,
        agentId: String? = nil,
        turns: [TranscriptTurn]
    ) {
        guard !turns.isEmpty else { return }
        let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
        var state = transcriptStreams[key] ?? .empty

        if let lastId = state.pageOrder.last, var lastPage = pageStorage[lastId] {
            var existingIDs = Set(lastPage.turns.map(\.turnId))
            let fresh = turns.filter { existingIDs.insert($0.turnId).inserted }
            guard !fresh.isEmpty else { return }

            if lastPage.turns.count + fresh.count <= Self.defaultPageSize {
                lastPage.turns.append(contentsOf: fresh)
                pageStorage[lastId] = lastPage
                touchLRU(lastId)
            } else {
                let pageId = nextPageID(for: key)
                let newPage = TranscriptCachePage(
                    pageId: pageId,
                    turns: fresh,
                    oldestCursor: fresh.first?.byteCursor,
                    newestCursor: fresh.last?.byteCursor,
                    generation: state.generation
                )
                insertPageIntoLRU(newPage)
                state.pageOrder.append(pageId)
            }
            state.totalTurns += fresh.count
        } else {
            let pageId = nextPageID(for: key)
            let newPage = TranscriptCachePage(
                pageId: pageId,
                turns: turns,
                oldestCursor: turns.first?.byteCursor,
                newestCursor: turns.last?.byteCursor,
                generation: state.generation
            )
            insertPageIntoLRU(newPage)
            state.pageOrder = [pageId]
            state.totalTurns = max(state.totalTurns, turns.count)
        }

        transcriptStreams[key] = state
        bumpWebRevision()
    }

    public func updateLiveTurn(
        blockId: String,
        agentId: String? = nil,
        turn: TranscriptTurn
    ) {
        let key = TranscriptStreamKey(blockId: blockId, agentId: agentId)
        guard let state = transcriptStreams[key] else {
            appendLiveTurns(blockId: blockId, agentId: agentId, turns: [turn])
            return
        }

        for pageId in state.pageOrder.reversed() {
            if var page = pageStorage[pageId],
                let idx = page.turns.firstIndex(where: { $0.turnId == turn.turnId })
            {
                page.turns[idx] = turn
                pageStorage[pageId] = page
                touchLRU(pageId)
                bumpWebRevision()
                return
            }
        }
        appendLiveTurns(blockId: blockId, agentId: agentId, turns: [turn])
    }

    public func loadOverflowText(blockId: String, mediaId: String) async -> String? {
        let cacheKey = "\(blockId)|\(mediaId)"
        if let hit = overflowTextCache[cacheKey] {
            return hit
        }
        do {
            let payload = try await mediaCache.inlinePayload(blockId: blockId, mediaId: mediaId)
            let text = String(decoding: payload.data, as: UTF8.self)
            overflowTextCache[cacheKey] = text
            bumpWebRevision()
            return text
        } catch {
            statusBanner = "Failed to load full output: \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: - Web Intent Dispatch

    public func handleIntent(
        _ intent: LensIntent,
        for blockId: String,
        onJumpToPTY: (String) -> Void,
        onOpenURL: (URL) -> Void
    ) {
        switch intent {
        case .ready:
            bumpWebRevision()

        case .openMedia(let mediaId, let label):
            Task {
                do {
                    let fileURL = try await mediaCache.quickLookFileURL(
                        blockId: blockId,
                        mediaId: mediaId,
                        suggestedLabel: label
                    )
                    LensQuickLookController.shared.present(url: fileURL, title: label)
                } catch {
                    statusBanner = "Quick Look failed: \(error.localizedDescription)"
                }
            }

        case .copyText(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            statusBanner = "Copied to clipboard"

        case .jumpPty(let turnId):
            onJumpToPTY(turnId)

        case .openStage(let agentId, let explicitLabel):
            let meta = stageMetadata(agentId: agentId, for: blockId)
            openStage(
                agentId: agentId,
                label: explicitLabel ?? meta.label,
                verdict: meta.verdict,
                phaseTitle: meta.phaseTitle,
                for: blockId
            )

        case .loadOlder(let before):
            let active = activeTab(for: blockId)
            Task {
                await loadOlderTranscript(
                    blockId: blockId,
                    agentId: active.stageAgentId,
                    before: before
                )
            }

        case .loadNewer:
            let active = activeTab(for: blockId)
            Task {
                await loadTranscript(
                    blockId: blockId,
                    agentId: active.stageAgentId,
                    force: true
                )
            }

        case .loadOverflowText(let mediaId, _):
            Task {
                _ = await loadOverflowText(blockId: blockId, mediaId: mediaId)
            }

        case .toggleViewed(let fileId, let patchHash, let viewed):
            setFileViewed(fileId: fileId, patchHash: patchHash, viewed: viewed)

        case .setDiffMode(let mode):
            updateDiffState(for: blockId) { $0.mode = mode }

        case .setDiffBase(let base):
            updateDiffState(for: blockId) { $0.selectedBase = base }

        case .refreshDiff:
            Task { await loadDiff(blockId: blockId, force: true) }

        case .setDiffSplit(let split):
            updateDiffState(for: blockId) { $0.splitView = split }

        case .setExpandAll(let expand):
            updateDiffState(for: blockId) { $0.expandAll = expand }

        case .setDiffFilter(let query):
            updateDiffState(for: blockId) { $0.filterQuery = query }

        case .openLink(let url):
            onOpenURL(url)
        }
    }

    // MARK: - Web Render JSON Payload Builder

    public func encodeWebPayloadJSON(for block: BlockSummary?) -> String? {
        guard let block else {
            let empty = WebPayloadEnvelope(
                view: "empty",
                blockId: "",
                title: "No pane selected",
                message: "Select a session pane from the sidebar to inspect transcripts or diffs."
            )
            return encodeJSON(empty)
        }

        let tab = activeTab(for: block.blockId)
        switch tab {
        case .builtin(.changes):
            let state = diffState(for: block.blockId)
            let diff = diffByBlock[block.blockId]
            let isLoading = diffLoading.contains(block.blockId)
            let err = diffErrors[block.blockId]

            let files: [WebDiffFile] = (diff?.files ?? []).map { file in
                let effectiveFileId = file.fileId ?? file.path
                let effectiveHash =
                    file.patchHash ?? LensFormatting.stableFallbackPatchHash(file.patch)
                return WebDiffFile(
                    fileId: effectiveFileId,
                    patchHash: effectiveHash,
                    path: file.path,
                    oldPath: file.oldPath,
                    status: file.status,
                    binary: file.binary,
                    additions: file.additions ?? file.added,
                    deletions: file.deletions ?? file.removed,
                    patch: file.patch,
                    viewed: isFileViewed(fileId: effectiveFileId, patchHash: effectiveHash)
                )
            }

            let totalAdd = diff?.stats?.additions ?? files.reduce(0) { $0 + $1.additions }
            let totalDel = diff?.stats?.deletions ?? files.reduce(0) { $0 + $1.deletions }
            let headBranch = diff?.head?.branch ?? diff?.git?.branch ?? block.branch ?? "HEAD"
            let baseRef = diff?.base?.ref ?? state.selectedBase
            var bases = diff?.bases ?? ["origin/main", "main"]
            if !bases.contains(baseRef) {
                bases.insert(baseRef, at: 0)
            }

            let payload = WebDiffPayload(
                view: "changes",
                blockId: block.blockId,
                mode: state.mode.rawValue,
                selectedBase: baseRef,
                bases: bases,
                headBranch: headBranch,
                headSha: diff?.head?.sha,
                mergeBaseSha: diff?.base?.mergeBaseSha,
                additions: totalAdd,
                deletions: totalDel,
                splitView: state.splitView,
                expandAll: state.expandAll,
                filterQuery: state.filterQuery,
                truncated: diff?.truncated ?? false,
                loading: isLoading,
                error: err,
                files: files
            )
            return encodeJSON(payload)

        case .builtin(.transcript):
            return encodeTranscriptPayload(
                block: block,
                agentId: nil,
                stageHeader: nil
            )

        case .stage(let agentId, let label, let verdict, let phaseTitle):
            let meta = stageMetadata(agentId: agentId, for: block.blockId)
            let stage = meta.stage
            let header = WebStageHeader(
                agentId: agentId,
                label: label,
                phaseTitle: phaseTitle ?? meta.phaseTitle,
                status: stage?.status ?? "done",
                verdict: verdict ?? meta.verdict,
                summary: stage?.summary,
                model: stage?.model,
                durationText: LensFormatting.duration(stage?.durationMs),
                toolCalls: stage?.toolCalls,
                tokensText: LensFormatting.tokenCount(stage?.tokens)
            )
            return encodeTranscriptPayload(
                block: block,
                agentId: agentId,
                stageHeader: header
            )

        default:
            return nil
        }
    }

    private func encodeTranscriptPayload(
        block: BlockSummary,
        agentId: String?,
        stageHeader: WebStageHeader?
    ) -> String? {
        let state = transcriptState(blockId: block.blockId, agentId: agentId)
        let pages = transcriptPages(blockId: block.blockId, agentId: agentId).map { page in
            WebTranscriptPage(pageId: page.pageId, turns: page.turns)
        }
        var overflowForBlock: [String: String] = [:]
        let prefix = "\(block.blockId)|"
        for (k, v) in overflowTextCache where k.hasPrefix(prefix) {
            let mediaId = String(k.dropFirst(prefix.count))
            overflowForBlock[mediaId] = v
        }

        // Resolve readable handoff labels from cached lineage when available.
        var handoffLabels: [String: String] = [:]
        if let lineage = lineageByBlock[block.blockId] {
            for run in lineage.runs {
                for phase in run.phases {
                    for stage in phase.stages {
                        handoffLabels[stage.agentId] = stage.label
                    }
                }
            }
            for agent in lineage.agents {
                handoffLabels[agent.agentId] = agent.label
            }
        }

        let payload = WebTranscriptPayload(
            view: stageHeader == nil ? "transcript" : "stage",
            blockId: block.blockId,
            encodedBlockId: TransportURLHelper.encodePathSegment(block.blockId),
            title: stageHeader?.label ?? block.title,
            source: state.source,
            hasTranscript: block.hasTranscript || stageHeader != nil,
            totalTurns: state.totalTurns,
            hasMore: state.hasMore,
            nextCursor: state.nextCursor,
            loading: state.isLoading,
            loadingOlder: state.isLoadingOlder,
            error: state.errorMessage,
            stage: stageHeader,
            pages: pages,
            overflowText: overflowForBlock,
            handoffLabels: handoffLabels
        )
        return encodeJSON(payload)
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Private LRU Helpers

    private func nextPageID(for key: TranscriptStreamKey) -> String {
        stagePageCounter += 1
        return "\(key.blockId)|\(key.agentId ?? "root")|\(stagePageCounter)"
    }

    private func insertPageIntoLRU(_ page: TranscriptCachePage) {
        pageStorage[page.pageId] = page
        touchLRU(page.pageId)

        while pageLRU.count > Self.maxCachedTranscriptPages {
            let victim = pageLRU.removeFirst()
            pageStorage.removeValue(forKey: victim)
            for (streamKey, var streamState) in transcriptStreams {
                if let idx = streamState.pageOrder.firstIndex(of: victim) {
                    streamState.pageOrder.remove(at: idx)
                    if idx == 0 {
                        streamState.hasMore = true
                    }
                    transcriptStreams[streamKey] = streamState
                }
            }
        }
    }

    private func touchLRU(_ pageId: String) {
        pageLRU.removeAll { $0 == pageId }
        pageLRU.append(pageId)
    }

    private func evictStreamPages(for key: TranscriptStreamKey) {
        guard let existing = transcriptStreams[key] else { return }
        for pageId in existing.pageOrder {
            pageStorage.removeValue(forKey: pageId)
            pageLRU.removeAll { $0 == pageId }
        }
    }

    private func bumpWebRevision() {
        webRenderRevision &+= 1
    }

    // MARK: - UserDefaults Persistence

    private struct PersistedBlockTabs: Codable {
        let builtins: [BuiltinLensKind]
        let activeBuiltin: BuiltinLensKind?
    }

    private func persistTabs() {
        var encoded: [String: PersistedBlockTabs] = [:]
        for (blockId, tabs) in tabsByBlock {
            let builtins = tabs.compactMap { tab -> BuiltinLensKind? in
                if case .builtin(let kind) = tab { return kind }
                return nil
            }
            let activeBuiltin: BuiltinLensKind?
            if case .builtin(let kind) = activeTabByBlock[blockId] {
                activeBuiltin = kind
            } else {
                activeBuiltin = builtins.first
            }
            if !builtins.isEmpty {
                encoded[blockId] = PersistedBlockTabs(
                    builtins: builtins,
                    activeBuiltin: activeBuiltin
                )
            }
        }
        if let data = try? JSONEncoder().encode(encoded) {
            defaults.set(data, forKey: Self.tabsStorageKey)
        }
    }

    private func loadPersistedTabs() {
        guard let data = defaults.data(forKey: Self.tabsStorageKey),
            let decoded = try? JSONDecoder().decode([String: PersistedBlockTabs].self, from: data)
        else {
            return
        }
        for (blockId, record) in decoded where !record.builtins.isEmpty {
            tabsByBlock[blockId] = record.builtins.map { .builtin($0) }
            if let active = record.activeBuiltin, record.builtins.contains(active) {
                activeTabByBlock[blockId] = .builtin(active)
            }
        }
    }

    private func persistViewed() {
        defaults.set(Array(viewedKeys).sorted(), forKey: Self.viewedStorageKey)
    }

    private func loadPersistedViewed() {
        if let saved = defaults.stringArray(forKey: Self.viewedStorageKey) {
            viewedKeys = Set(saved)
        }
    }
}

// MARK: - Encodable WebView Payloads

private struct WebPayloadEnvelope: Encodable {
    let view: String
    let blockId: String
    let title: String
    let message: String
}

private struct WebStageHeader: Encodable {
    let agentId: String
    let label: String
    let phaseTitle: String?
    let status: String
    let verdict: String?
    let summary: String?
    let model: String?
    let durationText: String?
    let toolCalls: Int?
    let tokensText: String?
}

private struct WebTranscriptPage: Encodable {
    let pageId: String
    let turns: [TranscriptTurn]
}

private struct WebTranscriptPayload: Encodable {
    let view: String
    let blockId: String
    let encodedBlockId: String
    let title: String
    let source: String
    let hasTranscript: Bool
    let totalTurns: Int
    let hasMore: Bool
    let nextCursor: String?
    let loading: Bool
    let loadingOlder: Bool
    let error: String?
    let stage: WebStageHeader?
    let pages: [WebTranscriptPage]
    let overflowText: [String: String]
    let handoffLabels: [String: String]
}

private struct WebDiffFile: Encodable {
    let fileId: String
    let patchHash: String
    let path: String
    let oldPath: String?
    let status: String
    let binary: Bool
    let additions: Int
    let deletions: Int
    let patch: String
    let viewed: Bool
}

private struct WebDiffPayload: Encodable {
    let view: String
    let blockId: String
    let mode: String
    let selectedBase: String
    let bases: [String]
    let headBranch: String
    let headSha: String?
    let mergeBaseSha: String?
    let additions: Int
    let deletions: Int
    let splitView: Bool
    let expandAll: Bool
    let filterQuery: String
    let truncated: Bool
    let loading: Bool
    let error: String?
    let files: [WebDiffFile]
}
