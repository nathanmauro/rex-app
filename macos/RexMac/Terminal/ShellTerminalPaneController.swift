import Foundation
import Observation
import RexCore
import RexCoreUI
import RexFixtures
import RexTerminalKit

// MARK: - Integration swap note
// `ShellTerminalPaneController` and `ShellDemoTerminalBackend` live in `mac-shell` with
// disjoint names so `mac-wire`'s `TerminalPaneController`, `DemoTerminalBackend`, and
// `LiveRexTerminalBackend` merge with zero conflicts. After merging `mac-wire`, swap:
//   1. `ShellDemoTerminalBackend` -> `DemoTerminalBackend`
//   2. `ShellBridgeFallbackTerminalBackend` -> `LiveRexTerminalBackend`
//   3. Optionally replace `ShellTerminalPaneController` with `RexTerminalKit.TerminalPaneController`

/// Bridges a single `TerminalBackend` block stream to one `SwiftTermSurface` with:
/// - 64 KiB output feed chunking per main-actor turn (prevents UI wedges)
/// - 120 ms debounced settled capacity updates, paused during live resize (O2)
/// - Resync deferral while scrolled back (§1.4)
/// - One serial RPC lane, so a `stop()`'s close always lands before the next `start()`'s open
///   and intent/capacity RPCs keep their order (Mythos §5 #8)
@Observable
@MainActor
public final class ShellTerminalPaneController: TerminalSurfaceDelegate {
    public static let maxChunkBytes = 65_536
    public static let capacityDebounceMs = 120
    public static let fallbackOwnerName = "another client"

    public let blockId: String
    public let sessionId: String
    public let surface: SwiftTermSurface

    public var grid: TerminalGrid
    public var role: TerminalRole = .watching
    public var fidelity: TerminalFidelity = .exact
    public var intent: TerminalOwnershipIntent
    public var endedExitCode: Int?
    public var isUserScrolledBack = false
    public var isAlternateScreenActive = false
    public var isLiveResizing = false
    /// Display name of the client sizing the PTY while this pane is a guest (e.g. `Rex.app`).
    public private(set) var ownerDisplayName: String?
    /// Set when the server reports the block gone; the controller stops and never retries.
    public private(set) var closedReason: String?
    /// Effective terminal background (`serverTheme ?? localTheme`) for the pane chrome.
    public private(set) var terminalBackground: RexRGB

    /// Token of the open session; `nil` while stopped.
    @ObservationIgnored public private(set) var sessionToken: UUID?

    @ObservationIgnored private let backend: any TerminalBackend
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var rpcLane: Task<Void, Never>?
    @ObservationIgnored private var capacityDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCapacity: TerminalGrid?
    @ObservationIgnored private var lastSentCapacity: TerminalGrid?
    @ObservationIgnored private var pendingResyncAfterScroll = false
    @ObservationIgnored private var lastEngagementAt: Date?
    @ObservationIgnored private var onOpenURL: ((URL) -> Void)?
    @ObservationIgnored public var shouldReportCapacity: (() -> Bool)?

    public init(
        blockId: String,
        sessionId: String,
        initialGrid: TerminalGrid,
        intent: TerminalOwnershipIntent,
        theme: TerminalTheme,
        fontSize: CGFloat,
        fontFamily: String = SwiftTermSurface.defaultFontFamily,
        backend: any TerminalBackend,
        onOpenURL: ((URL) -> Void)? = nil
    ) {
        self.blockId = blockId
        self.sessionId = sessionId
        self.grid = initialGrid
        self.intent = intent
        self.backend = backend
        self.onOpenURL = onOpenURL
        self.terminalBackground = theme.background
        self.surface = SwiftTermSurface(
            initialGrid: initialGrid,
            theme: theme,
            fontSize: fontSize,
            fontFamily: fontFamily
        )

        self.surface.delegate = self
        self.surface.onScrollStateChanged = { [weak self] scrolledBack in
            self?.handleScrollStateChanged(scrolledBack)
        }
        self.surface.onUserEngage = { [weak self] in
            self?.handleUserEngagement()
        }
    }

    /// Opens a fresh session (new `sessionToken`). No-op while running or after `.closed`.
    public func start(initialCapacity: TerminalGrid? = nil) {
        guard sessionToken == nil, closedReason == nil else {
            return
        }
        let token = UUID()
        sessionToken = token

        if let initialCapacity {
            lastSentCapacity = initialCapacity
        }

        let targetBlockId = blockId
        let targetSessionId = sessionId
        let targetIntent = intent
        let capabilities = surface.capabilities
        let backend = self.backend

        enqueueRPC { [weak self] in
            let stream = await backend.openSession(
                blockId: targetBlockId,
                sessionId: targetSessionId,
                intent: targetIntent,
                initialCapacity: initialCapacity,
                capabilities: capabilities,
                sessionToken: token
            )
            // A `stop()` issued while opening queued its close behind us; that close finishes
            // this stream, so there is nothing to consume.
            guard let self, self.sessionToken == token else {
                return
            }
            self.consume(stream, token: token)
        }
    }

    public func stop() {
        streamTask?.cancel()
        streamTask = nil
        capacityDebounceTask?.cancel()
        capacityDebounceTask = nil
        pendingCapacity = nil
        closeCurrentSession()
    }

    public func stopAndDrain() async {
        stop()
        await drainPendingRPCs()
    }

    public func setIntent(_ newIntent: TerminalOwnershipIntent) {
        guard intent != newIntent else {
            return
        }
        applyIntent(newIntent)
    }

    /// Explicit "Fit here": always re-sends `.take`, even when `intent` is already `.take`
    /// (a preempted take must be re-assertable; `setIntent` would swallow it).
    public func fitHere() {
        applyIntent(.take)
    }

    public func noteContainerCapacity(_ capacity: TerminalGrid) {
        guard shouldReportCapacity?() ?? true else {
            return
        }
        pendingCapacity = capacity
        guard !isLiveResizing else {
            return
        }
        scheduleCapacityFlush(capacity)
    }

    public func setLiveResizing(_ active: Bool) {
        isLiveResizing = active
        if active {
            capacityDebounceTask?.cancel()
            capacityDebounceTask = nil
        } else if let pending = pendingCapacity {
            scheduleCapacityFlush(pending)
        }
    }

    public func applyTheme(_ theme: TerminalTheme) {
        surface.apply(theme: theme)
        terminalBackground = surface.appliedTheme.background
    }

    /// Changes the logical font. The surface reports new metrics to its container, which
    /// re-reports capacity at once so `Cmd+`/`Cmd-` refits immediately (§5 #9).
    public func setFontSize(_ size: CGFloat) {
        surface.updateFontSize(size)
    }

    public func setFontFamily(_ family: String) {
        surface.updateFontFamily(family)
    }

    public func setFont(family: String, size: CGFloat) {
        surface.setFont(family: family, size: size)
    }

    public func scrollToBottom() {
        surface.scrollToBottom()
        isUserScrolledBack = surface.isUserScrolledBack
    }

    public func requestResync() {
        guard closedReason == nil else {
            return
        }
        if surface.isUserScrolledBack {
            pendingResyncAfterScroll = true
            return
        }
        let targetBlockId = blockId
        let backend = self.backend
        Task {
            await backend.requestResync(for: targetBlockId)
        }
    }

    public func sendRawInput(_ data: Data) {
        guard !data.isEmpty, closedReason == nil else {
            return
        }
        handleUserEngagement()
        let targetBlockId = blockId
        let backend = self.backend
        Task {
            await backend.sendInput(data, to: targetBlockId)
        }
    }

    /// Waits until every queued lifecycle/intent/capacity RPC has been handed to the backend.
    func drainPendingRPCs() async {
        while let lane = rpcLane {
            await lane.value
            if rpcLane == lane {
                return
            }
        }
    }

    // MARK: - TerminalSurfaceDelegate

    public func surface(_ s: any TerminalSurfaceHosting, userInput: Data) {
        sendRawInput(userInput)
    }

    /// Fired only for live output leaving the alternate screen (never for seeds or resets).
    public func surfaceDidLeaveAlternateScreen(_ s: any TerminalSurfaceHosting) {
        isAlternateScreenActive = false
        requestResync()
    }

    public func surface(_ s: any TerminalSurfaceHosting, openLink: URL) {
        onOpenURL?(openLink)
    }

    // MARK: - Internal Event Handling

    private func consume(_ stream: AsyncStream<TerminalSessionEvent>, token: UUID) {
        streamTask?.cancel()
        streamTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled, self.sessionToken == token else {
                    break
                }
                await self.apply(event)
            }
        }
    }

    private func apply(_ event: TerminalSessionEvent) async {
        switch event {
        case .epochBegan(let newGrid):
            endedExitCode = nil
            grid = newGrid
            surface.reset(to: newGrid)
            syncSurfaceState()

        case .seed(let seed):
            surface.load(seed)
            syncSurfaceState()

        case .output(let data):
            await feedChunked(data)
            syncSurfaceState()

        case .grid(let newGrid):
            grid = newGrid
            surface.setGrid(newGrid)

        case .theme(let theme):
            surface.applyServerTheme(theme)
            terminalBackground = surface.appliedTheme.background

        case .role(let nextRole):
            applyRole(nextRole)

        case .fidelity(let nextFidelity):
            fidelity = nextFidelity

        case .ended(let exitCode):
            endedExitCode = exitCode

        case .closed(let reason):
            handleClosed(reason: reason)
        }
    }

    private func syncSurfaceState() {
        let nextAlt = surface.isAlternateScreenActive
        if isAlternateScreenActive != nextAlt {
            isAlternateScreenActive = nextAlt
        }
        let nextScrolled = surface.isUserScrolledBack
        if isUserScrolledBack != nextScrolled {
            isUserScrolledBack = nextScrolled
        }
    }

    private func applyRole(_ nextRole: TerminalRole) {
        guard nextRole != role else {
            return
        }
        let previousOwner = Self.ownerClientId(of: role)
        role = nextRole

        guard let ownerClientId = Self.ownerClientId(of: nextRole) else {
            ownerDisplayName = nil
            return
        }
        if ownerClientId != previousOwner {
            ownerDisplayName = nil
        }

        let backend = self.backend
        Task { @MainActor [weak self] in
            let rawName = await backend.clientDisplayName(for: ownerClientId)
            let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = (trimmed?.isEmpty == false) ? trimmed : nil
            guard let self, Self.ownerClientId(of: self.role) == ownerClientId else {
                return
            }
            self.ownerDisplayName = resolved
        }
    }

    private static func ownerClientId(of role: TerminalRole) -> String? {
        guard case .guest(let ownerClientId) = role,
            let ownerClientId,
            !ownerClientId.isEmpty
        else {
            return nil
        }
        return ownerClientId
    }

    /// §A9: the block is gone server-side. Stop streaming, keep the last screen, never retry.
    private func handleClosed(reason: String) {
        closedReason = reason
        streamTask?.cancel()
        streamTask = nil
        capacityDebounceTask?.cancel()
        capacityDebounceTask = nil
        pendingCapacity = nil
        pendingResyncAfterScroll = false
        closeCurrentSession()
    }

    private func closeCurrentSession() {
        guard let token = sessionToken else {
            return
        }
        sessionToken = nil
        let targetBlockId = blockId
        let backend = self.backend
        enqueueRPC {
            await backend.closeSession(blockId: targetBlockId, sessionToken: token)
        }
    }

    private func applyIntent(_ newIntent: TerminalOwnershipIntent) {
        intent = newIntent
        guard closedReason == nil else {
            return
        }
        let targetBlockId = blockId
        let backend = self.backend
        let settled = pendingCapacity ?? lastSentCapacity
        if newIntent != .watch, let settled {
            lastSentCapacity = settled
        }
        enqueueRPC {
            if newIntent != .watch, let settled {
                await backend.updateCapacity(settled, for: targetBlockId)
            }
            await backend.setIntent(newIntent, for: targetBlockId)
        }
    }

    private func enqueueRPC(_ operation: @escaping @MainActor @Sendable () async -> Void) {
        let previous = rpcLane
        rpcLane = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private func handleScrollStateChanged(_ scrolledBack: Bool) {
        isUserScrolledBack = scrolledBack
        if !scrolledBack, pendingResyncAfterScroll {
            pendingResyncAfterScroll = false
            requestResync()
        }
    }

    private func feedChunked(_ data: Data) async {
        guard data.count > Self.maxChunkBytes else {
            surface.feed(data)
            return
        }
        var offset = data.startIndex
        while offset < data.endIndex, !Task.isCancelled {
            let end =
                data.index(offset, offsetBy: Self.maxChunkBytes, limitedBy: data.endIndex)
                ?? data.endIndex
            surface.feed(data[offset..<end])
            offset = end
            if offset < data.endIndex {
                await Task.yield()
            }
        }
    }

    private func scheduleCapacityFlush(_ capacity: TerminalGrid) {
        guard intent != .watch, closedReason == nil else {
            return
        }
        guard capacity != lastSentCapacity else {
            return
        }
        capacityDebounceTask?.cancel()
        capacityDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.capacityDebounceMs))
            guard let self, !Task.isCancelled, !self.isLiveResizing else {
                return
            }
            self.flushCapacity(fallback: capacity)
        }
    }

    private func flushCapacity(fallback: TerminalGrid) {
        guard intent != .watch, shouldReportCapacity?() ?? true else {
            return
        }
        let latest = pendingCapacity ?? fallback
        guard latest != lastSentCapacity else {
            return
        }
        lastSentCapacity = latest
        let targetBlockId = blockId
        let backend = self.backend
        enqueueRPC {
            await backend.updateCapacity(latest, for: targetBlockId)
        }
    }

    private func handleUserEngagement() {
        guard case .guest = role, intent != .watch else {
            return
        }
        let now = Date()
        if let last = lastEngagementAt, now.timeIntervalSince(last) < 2.0 {
            return
        }
        lastEngagementAt = now
        let targetBlockId = blockId
        let backend = self.backend
        Task {
            await backend.noteUserEngagement(for: targetBlockId)
        }
    }
}

/// Offline `TerminalBackend` reading `demo-screens.json` from `RexFixturesBundle`.
/// Never opens a socket or hits `server.sock` / `:7460`.
/// Replace with `RexTerminalKit.DemoTerminalBackend` once `mac-wire` merges.
public actor ShellDemoTerminalBackend: TerminalBackend {
    private let screens: [String: ScreenResponse]
    private var continuations: [String: AsyncStream<TerminalSessionEvent>.Continuation] = [:]
    private var sessionTokens: [String: UUID] = [:]
    private var intents: [String: TerminalOwnershipIntent] = [:]
    private var grids: [String: TerminalGrid] = [:]
    private var capacityUpdateCount = 0

    public init(bundle: Bundle = RexFixturesBundle.bundle) {
        let url =
            bundle.url(
                forResource: "demo-screens", withExtension: "json", subdirectory: "Fixtures")
            ?? RexFixturesBundle.url(forFixture: "demo-screens")
        if let url,
            let data = try? Data(contentsOf: url),
            let fixture = try? JSONDecoder().decode(DemoScreensFixture.self, from: data)
        {
            self.screens = fixture.byBlockId
        } else {
            self.screens = [:]
        }
    }

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent> {
        await openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities,
            sessionToken: UUID()
        )
    }

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        continuations[blockId]?.finish()
        intents[blockId] = intent
        sessionTokens[blockId] = sessionToken

        var captured: AsyncStream<TerminalSessionEvent>.Continuation!
        let stream = AsyncStream<TerminalSessionEvent> { continuation in
            captured = continuation
        }
        continuations[blockId] = captured

        let screen = screens[blockId]
        let defaultGrid = TerminalGrid(
            cols: screen?.cols ?? 120,
            rows: screen?.rows ?? 36,
            cellWidthPx: 8,
            cellHeightPx: 16
        )
        let activeGrid = (intent == .watch) ? defaultGrid : (initialCapacity ?? defaultGrid)
        grids[blockId] = activeGrid

        captured.yield(.epochBegan(activeGrid))

        let rawContent = screen?.content ?? Self.fallbackBanner(blockId: blockId)
        let normalized = Self.normalizeDemoLineEndings(rawContent)
        if let seedBytes = normalized.data(using: .utf8) {
            captured.yield(.seed(.vt(seedBytes)))
        }

        let role: TerminalRole =
            switch intent {
            case .watch: .watching
            case .request, .take: .driver
            }
        captured.yield(.role(role))
        captured.yield(.fidelity(.exact))

        return stream
    }

    public func closeSession(blockId: String) async {
        continuations.removeValue(forKey: blockId)?.finish()
        sessionTokens.removeValue(forKey: blockId)
        intents.removeValue(forKey: blockId)
        grids.removeValue(forKey: blockId)
    }

    /// Closes only the session opened with `sessionToken`; a late close from an earlier
    /// `stop()` leaves a newer stream for the same block running.
    public func closeSession(blockId: String, sessionToken: UUID) async {
        guard sessionTokens[blockId] == sessionToken else {
            return
        }
        await closeSession(blockId: blockId)
    }

    /// Server-side close of a block (tests and demo teardown): emits `.closed` and finishes.
    public func simulateBlockClosed(blockId: String, reason: String) {
        continuations[blockId]?.yield(.closed(reason: reason))
    }

    public func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        intents[blockId] = intent
        guard let continuation = continuations[blockId] else {
            return
        }
        switch intent {
        case .watch:
            if let screen = screens[blockId] {
                let remoteGrid = TerminalGrid(cols: screen.cols, rows: screen.rows)
                grids[blockId] = remoteGrid
                continuation.yield(.grid(remoteGrid))
            }
            continuation.yield(.role(.watching))
        case .request, .take:
            continuation.yield(.role(.driver))
        }
    }

    public func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        capacityUpdateCount += 1
        guard intents[blockId] != .watch else {
            return
        }
        grids[blockId] = grid
        continuations[blockId]?.yield(.grid(grid))
    }

    public func sendInput(_ data: Data, to blockId: String) async {
        guard let continuation = continuations[blockId] else {
            return
        }
        var echo = Data()
        for byte in data {
            switch byte {
            case 0x0D:
                echo.append(contentsOf: "\r\n\u{1B}[36mdemo\u{1B}[0m % ".utf8)
            case 0x7F, 0x08:
                echo.append(contentsOf: [0x08, 0x20, 0x08])
            case 0x03:
                echo.append(contentsOf: "^C\r\n\u{1B}[36mdemo\u{1B}[0m % ".utf8)
            case 0x0C:
                echo.append(contentsOf: "\u{1B}[2J\u{1B}[H\u{1B}[36mdemo\u{1B}[0m % ".utf8)
            default:
                echo.append(byte)
            }
        }
        if !echo.isEmpty {
            continuation.yield(.output(echo))
        }
    }

    public func requestResync(for blockId: String) async {
        guard let continuation = continuations[blockId] else {
            return
        }
        let grid = grids[blockId] ?? TerminalGrid(cols: 120, rows: 36)
        continuation.yield(.epochBegan(grid))
        let rawContent = screens[blockId]?.content ?? Self.fallbackBanner(blockId: blockId)
        if let seedBytes = Self.normalizeDemoLineEndings(rawContent).data(using: .utf8) {
            continuation.yield(.seed(.vt(seedBytes)))
        }
        continuation.yield(.fidelity(.exact))
    }

    public func recordedCapacityUpdates() -> Int {
        capacityUpdateCount
    }

    private static func normalizeDemoLineEndings(_ text: String) -> String {
        var result = String()
        result.reserveCapacity(text.count + 64)
        var previous: Character?
        for ch in text {
            if ch == "\n", previous != "\r" {
                result.append("\r\n")
            } else {
                result.append(ch)
            }
            previous = ch
        }
        return result
    }

    private static func fallbackBanner(blockId: String) -> String {
        "\u{1B}[1;36mrex-cockpit\u{1B}[0m \u{1B}[2m(demo offline terminal · \(blockId))\u{1B}[0m\r\n\r\n\u{1B}[32m✓\u{1B}[0m Session ready. Type to verify local echo.\r\n\u{1B}[36mdemo\u{1B}[0m % "
    }
}
