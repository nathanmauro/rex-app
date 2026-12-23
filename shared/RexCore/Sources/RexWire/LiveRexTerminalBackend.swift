import Foundation
import RexTerminalKit
import os

/// Sendable box wrapping the opaque token returned by `ProcessInfo.processInfo.beginActivity`.
private final class AppNapActivityGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var token: (any NSObjectProtocol)?
    private let enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    deinit {
        end()
    }

    func update(activeCount: Int) {
        guard enabled else { return }
        if activeCount > 0 {
            beginIfNeeded()
        } else {
            end()
        }
    }

    private func beginIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard token == nil else { return }
        #if os(macOS)
            let options: ProcessInfo.ActivityOptions = [
                .userInitiatedAllowingIdleSystemSleep,
                .latencyCritical,
            ]
        #else
            let options: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep]
        #endif
        token = ProcessInfo.processInfo.beginActivity(
            options: options,
            reason: "Active direct Rex terminal streams (prevent App Nap backpressure stall)"
        )
    }

    func end() {
        lock.lock()
        let existing = token
        token = nil
        lock.unlock()
        if let existing {
            ProcessInfo.processInfo.endActivity(existing)
        }
    }
}

/// Live direct Unix-socket `TerminalBackend` implementing Option C's PTY plane (§1.2–§1.4, §2).
///
/// Orchestrates:
/// - `RexControlClient` (`rex.control.v1`)
/// - Per-block `RexDataStream` actors (`rex.data.terminal.v1`)
/// - `OwnershipController` (`Watch` / `Request` / `Take` with O1, O2, and P3 `take` → `request` downgrade)
/// - §1.4 fenced quiet-window splice & 40 ms quiet auto-resync
/// - `RESUME` gated on control `resumed == true` + `min(resume_ttl_ms, 55 s)`
/// - 8 MiB pending-output epoch shedding (WS `1000` + re-seed)
/// - Optional App Nap `ProcessInfo.beginActivity` guard while `activeSessionCount > 0`
public actor LiveRexTerminalBackend: TerminalBackend {
    private static let logger = Logger(
        subsystem: "dev.nathan.rex.wire", category: "LiveRexTerminalBackend")

    private struct ActiveSession {
        let blockId: String
        let sessionId: String
        let sessionToken: UUID
        let stream: RexDataStream
        let channel: TerminalEventChannel
    }

    public let unixPath: String
    public let control: RexControlClient
    public let ownership: OwnershipController

    private let maxPendingOutputBytes: Int
    private let appNapGuard: AppNapActivityGuard

    private var sessions: [String: ActiveSession] = [:]
    private var controlEventTask: Task<Void, Never>?
    private var knownControlClientId: String?
    private var clientNames: [String: String] = [:]
    private var lastClientListAt: ContinuousClock.Instant?

    public var activeSessionCount: Int {
        sessions.count
    }

    public init(
        unixPath: String,
        helloConfig: RexHelloConfig = RexHelloConfig(),
        autoReconnect: Bool = true,
        maxPendingOutputBytes: Int = RexWireModule.defaultMaxPendingOutputBytes,
        enableAppNapGuard: Bool = true
    ) {
        self.unixPath = unixPath
        let controlClient = RexControlClient(
            unixPath: unixPath,
            helloConfig: helloConfig,
            autoReconnect: autoReconnect
        )
        self.control = controlClient
        self.ownership = OwnershipController(transport: controlClient)
        self.maxPendingOutputBytes = maxPendingOutputBytes
        self.appNapGuard = AppNapActivityGuard(enabled: enableAppNapGuard)
    }

    /// Cleanly shuts down all active block streams (WS `1000`), disowns claims,
    /// closes the control socket (`1000`), and releases the App Nap activity guard.
    public func shutdown() async {
        let activeIds = Array(sessions.keys)
        for blockId in activeIds {
            await closeSession(blockId: blockId)
        }
        controlEventTask?.cancel()
        controlEventTask = nil
        await control.close(code: 1000, reason: "backend_shutdown")
        appNapGuard.end()
    }

    // MARK: - TerminalBackend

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
        if sessions[blockId] != nil {
            await closeSession(blockId: blockId)
        }

        ensureControlEventPump()

        let channel = TerminalEventChannel()
        let outputStream = channel.makeStream()
        let dataStream = RexDataStream(
            blockId: blockId,
            sessionId: sessionId,
            unixPath: unixPath,
            control: control,
            capabilities: capabilities,
            dataRefId: RexWireModule.defaultDataRefId,
            maxPendingOutputBytes: maxPendingOutputBytes,
            pendingOutputBudget: channel.budget,
            onShedEpoch: {
                channel.dropPendingEpochData()
            },
            emit: { [weak self] event in
                channel.yield(event)
                if case .closed = event {
                    Task {
                        await self?.forgetClosedBlock(blockId: blockId, sessionToken: sessionToken)
                    }
                }
            }
        )

        sessions[blockId] = ActiveSession(
            blockId: blockId,
            sessionId: sessionId,
            sessionToken: sessionToken,
            stream: dataStream,
            channel: channel
        )
        appNapGuard.update(activeCount: sessions.count)

        if intent == .watch {
            channel.yield(.role(.watching))
        }

        Task { [weak self] in
            await self?.bootstrapBlockSession(
                blockId: blockId,
                sessionId: sessionId,
                intent: intent,
                initialCapacity: initialCapacity,
                expectedStream: dataStream,
                sessionToken: sessionToken
            )
        }

        return outputStream
    }

    public func closeSession(blockId: String) async {
        guard let session = sessions.removeValue(forKey: blockId) else { return }
        appNapGuard.update(activeCount: sessions.count)

        await ownership.close(blockId: blockId, sessionToken: session.sessionToken)
        await session.stream.close(reason: "unsubscribe")
        session.channel.finish()
    }

    /// Closes only the session opened with `sessionToken`; a late close from a previous
    /// `stop()` leaves a newer session for the same block untouched.
    public func closeSession(blockId: String, sessionToken: UUID) async {
        guard sessions[blockId]?.sessionToken == sessionToken else { return }
        await closeSession(blockId: blockId)
    }

    public func clientDisplayName(for clientId: String) async -> String? {
        if let cached = clientNames[clientId] {
            return cached
        }
        // A miss refreshes `client.list` at most every 5 s so a guest chip never spams RPCs.
        let now = ContinuousClock.now
        if let last = lastClientListAt, last.duration(to: now) < .seconds(5) {
            return nil
        }
        lastClientListAt = now
        guard let clients = try? await control.clientList() else { return nil }
        for client in clients {
            if let name = client.displayName {
                clientNames[client.clientId] = name
            }
        }
        return clientNames[clientId]
    }

    public func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        guard let session = sessions[blockId] else { return }
        do {
            let role = try await ownership.setIntent(intent, for: blockId)
            session.channel.yield(.role(role))
        } catch {
            Self.logger.warning(
                "setIntent(\(intent.rawValue, privacy: .public)) failed for \(blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        guard sessions[blockId] != nil else { return }
        do {
            try await ownership.updateSettledCapacity(grid, for: blockId)
        } catch {
            Self.logger.warning(
                "updateCapacity failed for \(blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public func sendInput(_ data: Data, to blockId: String) async {
        guard let session = sessions[blockId], !data.isEmpty else { return }
        do {
            _ = try await control.terminalWrite(
                sessionId: session.sessionId,
                blockId: blockId,
                data: data
            )
        } catch {
            Self.logger.warning(
                "terminal.write failed for \(blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    public func requestResync(for blockId: String) async {
        guard let session = sessions[blockId] else { return }
        await session.stream.requestResync()
    }

    public func noteUserEngagement(for blockId: String) async {
        guard let session = sessions[blockId] else { return }
        do {
            let reclaimed = try await ownership.noteUserEngagement(for: blockId)
            if reclaimed, let role = await ownership.role(for: blockId) {
                session.channel.yield(.role(role))
            }
        } catch {
            Self.logger.debug(
                "noteUserEngagement failed for \(blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Diagnostics & Resume Testing Hooks

    /// Returns diagnostic counters for an active block data stream, if open.
    public func streamStats(for blockId: String) async -> RexDataStreamStats? {
        guard let session = sessions[blockId] else { return nil }
        return await session.stream.stats()
    }

    /// Triggers a transient data-socket drop using WS `1001` (or abrupt cancel) to exercise `RESUME`.
    public func dropDataStreamForResume(blockId: String, sendGoingAway1001: Bool = true) async {
        guard let session = sessions[blockId] else { return }
        await session.stream.dropForResume(sendGoingAway1001: sendGoingAway1001)
    }

    // MARK: - Internal Coordination

    private func bootstrapBlockSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        expectedStream: RexDataStream,
        sessionToken: UUID
    ) async {
        guard isActiveSession(blockId: blockId, stream: expectedStream, token: sessionToken) else {
            return
        }

        do {
            _ = try await control.ensureConnected()
            try await control.ensureSessionAttached(sessionId)

            guard isActiveSession(blockId: blockId, stream: expectedStream, token: sessionToken)
            else {
                return
            }

            let role = try await ownership.open(
                blockId: blockId,
                sessionId: sessionId,
                intent: intent,
                initialCapacity: initialCapacity,
                sessionToken: sessionToken
            )

            guard let current = sessions[blockId],
                current.stream === expectedStream,
                current.sessionToken == sessionToken
            else {
                await ownership.close(blockId: blockId, sessionToken: sessionToken)
                return
            }

            current.channel.yield(.role(role))
            let cid = await control.currentClientId
            await expectedStream.start(controlClientId: cid)
        } catch {
            guard let current = sessions[blockId],
                current.stream === expectedStream,
                current.sessionToken == sessionToken
            else {
                return
            }
            if error.isRexNotFound {
                // The block or session is gone; retrying would 404 on every reconnect.
                current.channel.yield(.closed(reason: "not_found"))
                await ownership.forget(blockId: blockId)
                return
            }
            Self.logger.warning(
                "Failed to bootstrap block \(blockId, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            current.channel.yield(.fidelity(.approximate(.disconnected)))
            // Register ownership intent so control reconnect replays it once the server recovers.
            _ = try? await ownership.open(
                blockId: blockId,
                sessionId: sessionId,
                intent: intent,
                initialCapacity: initialCapacity,
                sessionToken: sessionToken
            )
            guard isActiveSession(blockId: blockId, stream: expectedStream, token: sessionToken)
            else {
                await ownership.close(blockId: blockId, sessionToken: sessionToken)
                return
            }
            await expectedStream.notifyControlDisconnected()
            await expectedStream.start(controlClientId: await control.currentClientId)
        }
    }

    private func isActiveSession(
        blockId: String,
        stream: RexDataStream,
        token: UUID
    ) -> Bool {
        guard let active = sessions[blockId] else { return false }
        return active.stream === stream && active.sessionToken == token
    }

    private func forgetClosedBlock(blockId: String, sessionToken: UUID) async {
        guard sessions[blockId]?.sessionToken == sessionToken else { return }
        await ownership.forget(blockId: blockId)
    }

    private func ensureControlEventPump() {
        guard controlEventTask == nil else { return }
        controlEventTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.control.subscribeEvents()
            for await event in stream {
                if Task.isCancelled { return }
                await self.handleControlEvent(event)
            }
        }
    }

    private func handleControlEvent(_ event: RexControlEvent) async {
        switch event {
        case .disconnected:
            await ownership.handleControlDisconnected()
            for session in sessions.values {
                await session.stream.notifyControlDisconnected()
            }

        case .resumed(let clientId, _):
            knownControlClientId = clientId
            let roles = await ownership.handleControlReconnected(resumed: true, clientId: clientId)
            for (blockId, role) in roles {
                sessions[blockId]?.channel.yield(.role(role))
            }
            for session in sessions.values {
                await session.stream.notifyControlConnected(clientId: clientId, resumed: true)
            }

        case .restarted(let clientId, _):
            knownControlClientId = clientId
            // Idempotent replay: also recovers initial cold-start opens when server was down.
            let sessionIds = Set(sessions.values.map(\.sessionId))
            for sid in sessionIds {
                try? await control.ensureSessionAttached(sid)
            }
            let roles = await ownership.handleControlReconnected(resumed: false, clientId: clientId)
            for (blockId, role) in roles {
                sessions[blockId]?.channel.yield(.role(role))
            }
            for session in sessions.values {
                await session.stream.notifyControlConnected(clientId: clientId, resumed: false)
            }

        case .blockOwnerChanged(_, let blockId, let owner, _, _):
            if let role = await ownership.handleOwnerChanged(blockId: blockId, owner: owner) {
                sessions[blockId]?.channel.yield(.role(role))
                // Reclaim/flush runs off the event pump so later events are not held up by RPCs.
                let ownership = self.ownership
                Task { [weak self] in
                    guard let role = await ownership.reconcileAfterOwnerChange(blockId: blockId)
                    else {
                        return
                    }
                    await self?.yieldRole(role, for: blockId)
                }
            }

        case .blockClosed(_, let blockId):
            if let session = sessions[blockId] {
                await ownership.forget(blockId: blockId)
                session.channel.yield(.closed(reason: "block_closed"))
            }

        case .sessionDestroyed(let sessionId):
            for session in sessions.values where session.sessionId == sessionId {
                await ownership.forget(blockId: session.blockId)
                session.channel.yield(.closed(reason: "session_destroyed"))
            }
        }
    }

    private func yieldRole(_ role: TerminalRole, for blockId: String) {
        sessions[blockId]?.channel.yield(.role(role))
    }
}
