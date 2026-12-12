import CoreGraphics
import Foundation
import Observation

/// Bridges `TerminalBackend` and `TerminalSurfaceHosting` on the main actor (§1.2).
///
/// Key guarantees:
/// - **Chunked feeding:** feeds at most **64 KiB** (`feedChunkSize = 65_536`) per main-actor turn,
///   yielding between turns so burst output never wedges the UI.
/// - **S1 (server-authoritative grid):** `setGrid` is invoked ONLY from backend `.grid` events
///   (in-band `resize` APCs). Layout changes read `surface.capacity(for:)` purely and debounce
///   for 120 ms (skipped entirely while `isLiveResizing == true`).
/// - **S2 (reply suppression defense-in-depth):** drops any synchronous `userInput` callback
///   emitted while the controller is executing `load(_:)` or `feed(_:)`.
/// - **Deferred resync while scrolled back:** holds resync requests while `surface.isUserScrolledBack`
///   is `true`, executing once the user returns to the bottom.
@MainActor
@Observable
public final class TerminalPaneController: TerminalSurfaceDelegate {
    public static let defaultFeedChunkSize = 65_536
    public static let defaultMaxPendingActionBytes = 512 * 1_024
    public static let defaultCapacityDebounce: Duration = .milliseconds(120)

    private enum PendingAction {
        case reset(TerminalGrid)
        case seed(TerminalSeed)
        case output(Data)
        case grid(TerminalGrid)
        case theme(TerminalTheme)
        case role(TerminalRole)
        case fidelity(TerminalFidelity)
        case ended(Int?)
    }

    public private(set) var blockId: String?
    public private(set) var sessionId: String?
    public private(set) var grid: TerminalGrid?
    public private(set) var role: TerminalRole = .watching
    public private(set) var fidelity: TerminalFidelity = .exact
    public private(set) var endedExitCode: Int?
    public private(set) var hasEnded: Bool = false
    public private(set) var intent: TerminalOwnershipIntent = .request
    public private(set) var isResyncDeferred: Bool = false
    public private(set) var isLiveResizing: Bool = false

    @ObservationIgnored
    public var onOpenLink: ((URL) -> Void)?

    @ObservationIgnored
    private let backend: any TerminalBackend
    @ObservationIgnored
    private weak var surface: (any TerminalSurfaceHosting)?
    @ObservationIgnored
    private let feedChunkSize: Int
    @ObservationIgnored
    private let capacityDebounce: Duration

    @ObservationIgnored
    private var consumerTask: Task<Void, Never>?
    @ObservationIgnored
    private var drainTask: Task<Void, Never>?
    @ObservationIgnored
    private var debounceTask: Task<Void, Never>?
    @ObservationIgnored
    private var inputTail: Task<Void, Never>?

    @ObservationIgnored
    private var pendingActions: [PendingAction] = []
    @ObservationIgnored
    private var pendingActionBytes: Int = 0
    @ObservationIgnored
    private var consumerBackpressureWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored
    private var pendingCapacity: TerminalGrid?
    @ObservationIgnored
    private var lastReportedCapacity: TerminalGrid?
    @ObservationIgnored
    private var hasActiveEpoch = false
    @ObservationIgnored
    private var isControllerFeeding = false
    @ObservationIgnored
    private var sessionGeneration: UInt64 = 0

    public init(
        backend: any TerminalBackend,
        surface: (any TerminalSurfaceHosting)? = nil,
        feedChunkSize: Int = defaultFeedChunkSize,
        capacityDebounce: Duration = defaultCapacityDebounce
    ) {
        self.backend = backend
        self.feedChunkSize = max(1, feedChunkSize)
        self.capacityDebounce = capacityDebounce
        if let surface {
            attach(surface: surface)
        }
    }

    /// Attaches a renderer surface and installs this controller as its delegate.
    public func attach(surface: any TerminalSurfaceHosting) {
        self.surface = surface
        surface.delegate = self
        if !pendingActions.isEmpty {
            ensureDrainLoop()
        }
    }

    /// Detaches the current surface without closing the backend session.
    public func detachSurface() {
        if let surface, surface.delegate === self {
            surface.delegate = nil
        }
        surface = nil
    }

    /// Opens a block session on the backend and begins streaming events into the surface.
    public func open(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent = .request,
        initialCapacity: TerminalGrid? = nil
    ) async {
        if self.blockId != nil {
            await close()
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration

        self.blockId = blockId
        self.sessionId = sessionId
        self.intent = intent
        self.grid = nil
        self.role = intent == .watch ? .watching : .guest(ownerClientId: nil)
        self.fidelity = .exact
        self.endedExitCode = nil
        self.hasEnded = false
        self.isResyncDeferred = false
        self.hasActiveEpoch = false
        self.pendingActions.removeAll(keepingCapacity: false)
        self.pendingActionBytes = 0
        self.resumeConsumerIfWaiting()
        self.lastReportedCapacity = initialCapacity

        let capabilities = surface?.capabilities ?? []
        let stream = await backend.openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities
        )

        guard generation == sessionGeneration else {
            await backend.closeSession(blockId: blockId)
            return
        }

        consumerTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.sessionGeneration == generation, !Task.isCancelled else {
                    return
                }
                self.enqueueEvent(event)
                await self.waitForDrainHeadroomIfNeeded(expectedGeneration: generation)
            }
        }
    }

    /// Closes the current backend session and cancels all pending feed/debounce tasks.
    public func close() async {
        sessionGeneration &+= 1
        consumerTask?.cancel()
        consumerTask = nil
        drainTask?.cancel()
        drainTask = nil
        debounceTask?.cancel()
        debounceTask = nil
        pendingActions.removeAll(keepingCapacity: false)
        pendingActionBytes = 0
        resumeConsumerIfWaiting()
        pendingCapacity = nil
        lastReportedCapacity = nil
        hasActiveEpoch = false
        isResyncDeferred = false

        if let activeBlockId = blockId {
            blockId = nil
            sessionId = nil
            await backend.closeSession(blockId: activeBlockId)
        }
    }

    /// Updates the user's ownership intent (`watch` / `request` / `take`).
    public func setIntent(_ newIntent: TerminalOwnershipIntent) async {
        self.intent = newIntent
        guard let blockId else { return }
        await backend.setIntent(newIntent, for: blockId)
    }

    /// Requests a fenced VT resync, deferring automatically while `surface.isUserScrolledBack`.
    public func requestResync() {
        guard let blockId else { return }
        if surface?.isUserScrolledBack == true {
            isResyncDeferred = true
            return
        }
        isResyncDeferred = false
        let backend = self.backend
        Task {
            await backend.requestResync(for: blockId)
        }
    }

    /// Call when the surface scroll offset changes so a deferred resync fires once at bottom.
    public func notifyScrollPositionChanged() {
        guard isResyncDeferred, surface?.isUserScrolledBack == false else { return }
        requestResync()
    }

    /// Marks the start of a live window/split resize (suppresses all capacity RPCs until `endLiveResize`).
    public func beginLiveResize() {
        isLiveResizing = true
        debounceTask?.cancel()
        debounceTask = nil
    }

    /// Marks the end of a live window/split resize and flushes settled capacity after debounce.
    public func endLiveResize(finalSize: CGSize? = nil) {
        isLiveResizing = false
        if let finalSize, let surface {
            pendingCapacity = surface.capacity(for: finalSize)
        }
        if let pendingCapacity {
            scheduleCapacityUpdate(pendingCapacity)
        }
    }

    /// Computes pure surface cell capacity for a container size (invariant S1: never mutates grid)
    /// and schedules a debounced `updateCapacity` call.
    public func layoutSizeDidChange(_ size: CGSize) {
        guard let surface else { return }
        let cap = surface.capacity(for: size)
        scheduleCapacityUpdate(cap)
    }

    /// Schedules a 120 ms debounced capacity update, skipping while `isLiveResizing == true`.
    public func scheduleCapacityUpdate(_ capacity: TerminalGrid) {
        guard capacity.cols > 0, capacity.rows > 0 else { return }
        pendingCapacity = capacity

        if isLiveResizing {
            debounceTask?.cancel()
            debounceTask = nil
            return
        }

        guard capacity != lastReportedCapacity else { return }

        debounceTask?.cancel()
        let debounce = capacityDebounce
        let generation = sessionGeneration

        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            guard let self, self.sessionGeneration == generation, !self.isLiveResizing else {
                return
            }
            guard let blockId = self.blockId, let target = self.pendingCapacity else { return }
            guard target != self.lastReportedCapacity else { return }
            self.lastReportedCapacity = target
            await self.backend.updateCapacity(target, for: blockId)
        }
    }

    /// Awaits completion of any queued chunked feeds (helpful for deterministic verification).
    public func flushPendingFeeds() async {
        while let task = drainTask {
            await task.value
        }
    }

    // MARK: - TerminalSurfaceDelegate

    public func surface(_ s: any TerminalSurfaceHosting, userInput: Data) {
        // Invariant S2 defense-in-depth: drop any emulator reply emitted during `load` or `feed`.
        guard !isControllerFeeding, !userInput.isEmpty, let blockId else { return }

        let backend = self.backend
        let previous = inputTail
        inputTail = Task {
            await previous?.value
            await backend.sendInput(userInput, to: blockId)
            await backend.noteUserEngagement(for: blockId)
        }
    }

    public func surfaceDidLeaveAlternateScreen(_ s: any TerminalSurfaceHosting) {
        requestResync()
    }

    public func surface(_ s: any TerminalSurfaceHosting, openLink: URL) {
        guard let scheme = s_validatedScheme(openLink) else { return }
        _ = scheme
        onOpenLink?(openLink)
    }

    private func s_validatedScheme(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return scheme
    }

    // MARK: - Ordered Main-Actor Action Queue & 64 KiB Chunking

    private func enqueueEvent(_ event: TerminalSessionEvent) {
        switch event {
        case .epochBegan(let newGrid):
            // Defer unsolicited live resync resets while the user is scrolled back.
            if hasActiveEpoch && surface?.isUserScrolledBack == true {
                isResyncDeferred = true
                return
            }
            // Supersede any un-fed output/seed/grid actions belonging to the replaced epoch.
            pendingActions.removeAll { action in
                switch action {
                case .reset, .seed, .output, .grid:
                    return true
                case .theme, .role, .fidelity, .ended:
                    return false
                }
            }
            recomputePendingActionBytes()
            resumeConsumerIfWaiting()
            pendingActions.append(.reset(newGrid))

        case .seed(let seed):
            if hasActiveEpoch && isResyncDeferred && surface?.isUserScrolledBack == true {
                return
            }
            pendingActions.append(.seed(seed))
            if case .vt(let data) = seed {
                pendingActionBytes += data.count
            }

        case .output(let data):
            guard !data.isEmpty else { return }
            pendingActions.append(.output(data))
            pendingActionBytes += data.count

        case .grid(let updatedGrid):
            pendingActions.append(.grid(updatedGrid))

        case .theme(let theme):
            pendingActions.append(.theme(theme))

        case .role(let updatedRole):
            pendingActions.append(.role(updatedRole))

        case .fidelity(let updatedFidelity):
            pendingActions.append(.fidelity(updatedFidelity))

        case .ended(let exitCode):
            pendingActions.append(.ended(exitCode))

        case .closed:
            pendingActions.append(.ended(nil))
        }

        ensureDrainLoop()
    }

    private func ensureDrainLoop() {
        guard drainTask == nil else { return }
        let generation = sessionGeneration

        drainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionGeneration == generation {
                    self.drainTask = nil
                }
            }

            while !self.pendingActions.isEmpty,
                self.sessionGeneration == generation,
                !Task.isCancelled
            {
                let next = self.pendingActions.removeFirst()

                switch next {
                case .reset(let resetGrid):
                    self.grid = resetGrid
                    self.hasActiveEpoch = true
                    self.performGuardedFeed { surface in
                        surface.reset(to: resetGrid)
                        // Apply an immediately following seed in the SAME main-actor turn (no flash).
                        if case .seed(let seed) = self.pendingActions.first {
                            self.pendingActions.removeFirst()
                            if case .vt(let data) = seed {
                                self.releasePendingActionBytes(data.count)
                            }
                            surface.load(seed)
                        }
                    }

                case .seed(let seed):
                    if case .vt(let data) = seed {
                        self.releasePendingActionBytes(data.count)
                    }
                    self.hasActiveEpoch = true
                    self.performGuardedFeed { surface in
                        surface.load(seed)
                    }

                case .output(let data):
                    let chunk: Data
                    if data.count > self.feedChunkSize {
                        let start = data.startIndex
                        let split = start + self.feedChunkSize
                        chunk = Data(data[start..<split])
                        let remainder = Data(data[split..<data.endIndex])
                        self.pendingActions.insert(.output(remainder), at: 0)
                    } else {
                        chunk = data
                    }
                    self.releasePendingActionBytes(chunk.count)
                    self.performGuardedFeed { surface in
                        surface.feed(chunk)
                    }
                    // Yield after feeding a chunk so animations, typing, and input stay responsive.
                    if !self.pendingActions.isEmpty {
                        await Task.yield()
                    }

                case .grid(let newGrid):
                    self.grid = newGrid
                    self.surface?.setGrid(newGrid)

                case .theme(let theme):
                    self.surface?.apply(theme: theme)

                case .role(let newRole):
                    self.role = newRole

                case .fidelity(let newFidelity):
                    self.fidelity = newFidelity

                case .ended(let code):
                    self.hasEnded = true
                    self.endedExitCode = code
                }
            }
        }
    }

    private func performGuardedFeed(_ body: (any TerminalSurfaceHosting) -> Void) {
        guard let surface else { return }
        isControllerFeeding = true
        defer { isControllerFeeding = false }
        body(surface)
    }

    /// Pauses stream pulling when `pendingActions` exceeds `defaultMaxPendingActionBytes` so
    /// unconsumed bytes remain in the backend's bounded channel and trigger epoch shedding.
    private func waitForDrainHeadroomIfNeeded(expectedGeneration: UInt64) async {
        while pendingActionBytes >= Self.defaultMaxPendingActionBytes,
            sessionGeneration == expectedGeneration,
            !Task.isCancelled
        {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if pendingActionBytes < Self.defaultMaxPendingActionBytes
                        || sessionGeneration != expectedGeneration
                        || Task.isCancelled
                    {
                        continuation.resume()
                        return
                    }
                    consumerBackpressureWaiter = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeConsumerIfWaiting()
                }
            }
        }
    }

    private func releasePendingActionBytes(_ count: Int) {
        guard count > 0 else { return }
        pendingActionBytes = max(0, pendingActionBytes - count)
        if pendingActionBytes < Self.defaultMaxPendingActionBytes {
            resumeConsumerIfWaiting()
        }
    }

    private func recomputePendingActionBytes() {
        var total = 0
        for action in pendingActions {
            switch action {
            case .output(let data):
                total += data.count
            case .seed(.vt(let data)):
                total += data.count
            case .seed(.ghosttySnapshot), .reset, .grid, .theme, .role, .fidelity, .ended:
                break
            }
        }
        pendingActionBytes = total
    }

    private func resumeConsumerIfWaiting() {
        guard let waiter = consumerBackpressureWaiter else { return }
        consumerBackpressureWaiter = nil
        waiter.resume()
    }
}
