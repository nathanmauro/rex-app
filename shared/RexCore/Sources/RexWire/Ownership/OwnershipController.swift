import Foundation
import RexTerminalKit

/// Server-side ownership claim rank for `session.own_block`.
public enum RexClaimMode: String, Codable, Equatable, Hashable, Sendable {
    case request
    case take
}

/// Non-empty list of non-empty Rex block IDs enforcing invariant **O1** at init/compile time.
///
/// Rex Server interprets omitted or empty `block_ids` on `session.own_block` / `session.disown_block`
/// as targeting EVERY block in the session. Accepting only `NonEmptyBlockIDs` eliminates mass-resize bugs.
public struct NonEmptyBlockIDs: Equatable, Hashable, Sendable {
    public let first: String
    public let rest: [String]

    public var array: [String] {
        [first] + rest
    }

    public var count: Int {
        1 + rest.count
    }

    public init?(_ blockIds: [String]) {
        guard !blockIds.isEmpty else { return nil }
        for id in blockIds where id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        self.first = blockIds[0]
        self.rest = Array(blockIds.dropFirst())
    }

    public init(validating blockIds: [String]) throws {
        guard let validated = NonEmptyBlockIDs(blockIds) else {
            throw RexWireError.emptyBlockIDs
        }
        self = validated
    }

    public static func single(_ blockId: String) throws -> NonEmptyBlockIDs {
        try NonEmptyBlockIDs(validating: [blockId])
    }
}

/// Narrow transport abstraction used by `OwnershipController` for testability and strict RPC scoping.
public protocol OwnershipTransport: Sendable {
    var currentClientId: String? { get async }
    func terminalResize(sessionId: String, blockId: String, grid: TerminalGrid) async throws
    @discardableResult
    func ownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs,
        mode: RexClaimMode
    ) async throws -> [String: String?]
    @discardableResult
    func disownBlock(
        sessionId: String,
        blockIds: NonEmptyBlockIDs
    ) async throws -> [String: String?]
}

/// Per-block Watch / Request / Take ownership state machine (§2.2 + P3 fallback).
///
/// Key invariants:
/// - **O1:** Every `own_block` and `disown_block` passes `NonEmptyBlockIDs`.
/// - **O2:** `terminal.resize` is always sent and awaited BEFORE `own_block`.
/// - **P3 empirical fix:** On rev 37, `own_block(mode: "request")` never preempts AND never
///   downgrades a client's ratcheted `take` claim. Downgrading `take` → `request` always executes
///   `session.disown_block([id])` followed by `session.own_block([id], mode: "request")`.
/// - **Rate limit:** User-engagement re-claims while guest run at most once per 2 seconds.
/// - **Per-block serialization:** Mutations for a block run strictly in FIFO order across `await`s.
public actor OwnershipController {
    private struct BlockRecord {
        let sessionId: String
        let blockId: String
        let sessionToken: UUID
        var intent: TerminalOwnershipIntent
        var heldClaim: RexClaimMode?
        var claimClientId: String?
        var desiredCapacity: TerminalGrid?
        var lastSentCapacity: TerminalGrid?
        var ownerClientId: String?
        var lastEngagementReclaimAt: ContinuousClock.Instant?
    }

    private let transport: any OwnershipTransport
    private let engagementCooldown: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    private var records: [String: BlockRecord] = [:]
    private var pendingDisowns: [String: String] = [:]
    private var isControlConnected = true
    private var disconnectedBeforeReconnect = false
    private var cachedClientId: String?
    private var lockedBlocks: Set<String> = []
    private var blockWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init(
        transport: any OwnershipTransport,
        engagementCooldown: Duration = .seconds(2),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.transport = transport
        self.engagementCooldown = engagementCooldown
        self.now = now
    }

    /// Registers a block and applies its initial ownership intent (resize BEFORE own).
    @discardableResult
    public func open(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent = .request,
        initialCapacity: TerminalGrid? = nil,
        sessionToken: UUID = UUID()
    ) async throws -> TerminalRole {
        try await withBlockLock(blockId) {
            let validInitial = initialCapacity.flatMap(Self.validGrid)
            records[blockId] = BlockRecord(
                sessionId: sessionId,
                blockId: blockId,
                sessionToken: sessionToken,
                intent: intent,
                heldClaim: nil,
                claimClientId: nil,
                desiredCapacity: validInitial,
                lastSentCapacity: nil,
                ownerClientId: nil,
                lastEngagementReclaimAt: nil
            )

            guard isControlConnected else {
                return await derivedRole(for: blockId)
            }

            if let staleSessionId = pendingDisowns[blockId] {
                try await flushPendingDisown(blockId: blockId, sessionId: staleSessionId)
            }

            if let claimMode = Self.claimMode(for: intent) {
                if let cap = validInitial {
                    try await transport.terminalResize(
                        sessionId: sessionId,
                        blockId: blockId,
                        grid: cap
                    )
                    records[blockId]?.lastSentCapacity = cap
                }

                let ids = try NonEmptyBlockIDs.single(blockId)
                let owners = try await transport.ownBlock(
                    sessionId: sessionId,
                    blockIds: ids,
                    mode: claimMode
                )
                let activeClientId = await resolveClientId()
                records[blockId]?.heldClaim = claimMode
                records[blockId]?.claimClientId = activeClientId
                if let owner = owners[blockId] {
                    records[blockId]?.ownerClientId = owner
                }
            }

            return await derivedRole(for: blockId)
        }
    }

    /// Transitions ownership intent for a tracked block, applying the P3 `take` → `request` downgrade.
    @discardableResult
    public func setIntent(
        _ newIntent: TerminalOwnershipIntent,
        for blockId: String
    ) async throws -> TerminalRole {
        try await withBlockLock(blockId) {
            guard var record = records[blockId] else {
                return newIntent == .watch ? .watching : .guest(ownerClientId: nil)
            }

            record.intent = newIntent
            records[blockId] = record

            guard isControlConnected else {
                return await derivedRole(for: blockId)
            }

            try await reconcileBlockLocked(blockId, allowExplicitRetake: newIntent == .take)
            return await derivedRole(for: blockId)
        }
    }

    /// Updates settled layout capacity. Stores capacity unconditionally, but sends `terminal.resize`
    /// only while this client is the driver. A guest's window drags never reach the server; the
    /// stored capacity is flushed when ownership arrives (`reconcileAfterOwnerChange`) and before
    /// any claim (O2).
    public func updateSettledCapacity(_ grid: TerminalGrid, for blockId: String) async throws {
        guard let valid = Self.validGrid(grid) else { return }

        try await withBlockLock(blockId) {
            guard var record = records[blockId] else { return }
            record.desiredCapacity = valid
            records[blockId] = record

            guard isControlConnected, record.intent != .watch else { return }
            guard case .driver = await derivedRole(for: blockId) else { return }
            guard record.lastSentCapacity != valid else { return }

            try await transport.terminalResize(
                sessionId: record.sessionId,
                blockId: blockId,
                grid: valid
            )
            records[blockId]?.lastSentCapacity = valid
        }
    }

    /// Refreshes the ownership claim sequence when the user engages a guest pane,
    /// rate-limited to at most once per 2 seconds (`engagementCooldown`).
    @discardableResult
    public func noteUserEngagement(for blockId: String) async throws -> Bool {
        try await withBlockLock(blockId) {
            guard isControlConnected, let record = records[blockId] else {
                return false
            }
            guard let claimMode = Self.claimMode(for: record.intent) else {
                return false
            }

            // `request` never preempts, so re-claiming a pane another client owns is a wasted RPC.
            guard record.ownerClientId == nil else {
                return false
            }

            // Avoid 2 s take/take ping-pong after being preempted while already holding `.take`;
            // explicit `setIntent(.take)` remains available to re-preempt deliberately.
            if claimMode == .take, record.heldClaim == .take {
                return false
            }

            let role = await derivedRole(for: blockId)
            guard case .guest = role else {
                return false
            }

            let timestamp = now()
            if let previous = record.lastEngagementReclaimAt,
                previous.duration(to: timestamp) < engagementCooldown
            {
                return false
            }

            records[blockId]?.lastEngagementReclaimAt = timestamp

            if let cap = record.desiredCapacity, cap != record.lastSentCapacity {
                try await transport.terminalResize(
                    sessionId: record.sessionId,
                    blockId: blockId,
                    grid: cap
                )
                records[blockId]?.lastSentCapacity = cap
            }

            let ids = try NonEmptyBlockIDs.single(blockId)
            let owners = try await transport.ownBlock(
                sessionId: record.sessionId,
                blockIds: ids,
                mode: claimMode
            )
            let activeClientId = await resolveClientId()
            records[blockId]?.heldClaim = claimMode
            records[blockId]?.claimClientId = activeClientId
            if let owner = owners[blockId] {
                records[blockId]?.ownerClientId = owner
            }
            return true
        }
    }

    /// Disowns and stops tracking a block. When `sessionToken` is provided, closes only if the
    /// current record matches that token so stale bootstrap cleanups cannot delete a newer session.
    public func close(blockId: String, sessionToken: UUID? = nil) async {
        _ = try? await withBlockLock(blockId) {
            guard let existing = records[blockId] else { return }
            if let sessionToken, existing.sessionToken != sessionToken {
                return
            }
            records.removeValue(forKey: blockId)
            guard existing.heldClaim != nil else { return }

            guard isControlConnected else {
                pendingDisowns[blockId] = existing.sessionId
                return
            }

            do {
                try await flushPendingDisown(blockId: blockId, sessionId: existing.sessionId)
            } catch {
                pendingDisowns[blockId] = existing.sessionId
            }
        }
    }

    /// Drops a block whose server-side block is gone (`block_closed`, `session_destroyed`,
    /// `data.connect` 404) with no RPC: there is no claim left to release.
    public func forget(blockId: String) {
        records.removeValue(forKey: blockId)
        pendingDisowns.removeValue(forKey: blockId)
    }

    /// Applies an authoritative `block_owner_changed` event and returns the derived role if tracked.
    /// Callers follow up with `reconcileAfterOwnerChange(blockId:)` off the event pump.
    public func handleOwnerChanged(blockId: String, owner: String?) async -> TerminalRole? {
        guard var record = records[blockId] else { return nil }
        record.ownerClientId = owner
        let myId = await resolveClientId()
        if owner == nil || owner != myId {
            // Another client (or nobody) now decides the PTY size, so whatever we last sent is no
            // longer what the server holds. Forget it so the next flush resends.
            record.lastSentCapacity = nil
        }
        records[blockId] = record
        return await derivedRole(for: blockId)
    }

    /// Serialized follow-up to `block_owner_changed`:
    /// - Owner became this client: flush a capacity that changed while we were a guest.
    /// - Owner became `nil` while this pane still wants it (selected and visible, so its intent
    ///   is not `.watch`): resize, then claim. A preempted pane (owner is someone else) does
    ///   nothing, so there is no take/take ping-pong.
    @discardableResult
    public func reconcileAfterOwnerChange(blockId: String) async -> TerminalRole? {
        let role: TerminalRole?? = try? await withBlockLock(blockId) {
            guard isControlConnected, let record = records[blockId] else { return nil }
            guard record.intent != .watch else { return nil }

            let myId = await resolveClientId()
            if let owner = record.ownerClientId {
                guard owner == myId else { return nil }
                try await sendResizeIfDirty(blockId: blockId)
                return await derivedRole(for: blockId)
            }

            records[blockId]?.heldClaim = nil
            records[blockId]?.claimClientId = nil
            try await sendResizeIfDirty(blockId: blockId)
            try await claim(blockId: blockId, mode: .request)
            return await derivedRole(for: blockId)
        }
        return role ?? nil
    }

    /// Freezes ownership mutations while the control socket is disconnected.
    public func handleControlDisconnected() {
        isControlConnected = false
        disconnectedBeforeReconnect = true
    }

    /// Handles control reconnect. When `resumed == true`, flushes pending disowns queued during
    /// disconnect and reconciles any dirty `intent` or `desiredCapacity`. When `resumed == false`,
    /// idempotently replays `resize` then `own_block` for every claiming block whose claim is absent
    /// or bound to a prior client session.
    public func handleControlReconnected(
        resumed: Bool,
        clientId: String?
    ) async -> [String: TerminalRole] {
        let hadDisconnect = disconnectedBeforeReconnect
        isControlConnected = true
        disconnectedBeforeReconnect = false
        cachedClientId = clientId

        var updatedRoles: [String: TerminalRole] = [:]

        if resumed {
            let queuedDisowns = pendingDisowns.sorted { $0.key < $1.key }
            for (blockId, sessionId) in queuedDisowns {
                _ = try? await withBlockLock(blockId) {
                    guard isControlConnected, pendingDisowns[blockId] == sessionId else { return }
                    try await flushPendingDisown(blockId: blockId, sessionId: sessionId)
                }
            }

            let trackedIds = Array(records.keys).sorted()
            for blockId in trackedIds {
                let role = try? await withBlockLock(blockId) {
                    guard isControlConnected else {
                        return await derivedRole(for: blockId)
                    }
                    try await reconcileBlockLocked(blockId, allowExplicitRetake: false)
                    return await derivedRole(for: blockId)
                }
                if let role {
                    updatedRoles[blockId] = role
                } else if records[blockId] != nil {
                    updatedRoles[blockId] = await derivedRole(for: blockId)
                }
            }
            return updatedRoles
        }

        // New control session drops all server-side claims from the previous client_id.
        pendingDisowns.removeAll()

        let trackedIds = Array(records.keys).sorted()
        for blockId in trackedIds {
            if let role = try? await replayIntent(
                for: blockId,
                targetClientId: clientId,
                hadDisconnect: hadDisconnect
            ) {
                updatedRoles[blockId] = role
            }
        }
        return updatedRoles
    }

    /// Returns the current tracked intent for a block, if open.
    public func intent(for blockId: String) -> TerminalOwnershipIntent? {
        records[blockId]?.intent
    }

    /// Returns the currently tracked session token for a block, if open.
    public func sessionToken(for blockId: String) -> UUID? {
        records[blockId]?.sessionToken
    }

    /// Returns the currently derived role for a tracked block.
    public func role(for blockId: String) async -> TerminalRole? {
        guard records[blockId] != nil else { return nil }
        return await derivedRole(for: blockId)
    }

    private func reconcileBlockLocked(
        _ blockId: String,
        allowExplicitRetake: Bool
    ) async throws {
        guard let record = records[blockId] else { return }
        let previousClaim = record.heldClaim
        let ids = try NonEmptyBlockIDs.single(blockId)

        switch record.intent {
        case .watch:
            if previousClaim != nil {
                do {
                    let owners = try await transport.disownBlock(
                        sessionId: record.sessionId,
                        blockIds: ids
                    )
                    if let owner = owners[blockId] {
                        records[blockId]?.ownerClientId = owner
                    }
                } catch  where error.isRexClaimAlreadyGone {
                    // Block already closed server-side; drop the local claim.
                }
                records[blockId]?.heldClaim = nil
                records[blockId]?.claimClientId = nil
                records[blockId]?.lastSentCapacity = nil
            }

        case .take:
            let currentRole = await derivedRole(for: blockId)
            let isDriver: Bool
            if case .driver = currentRole {
                isDriver = true
            } else {
                isDriver = false
            }

            let needsRetake = previousClaim != .take || (allowExplicitRetake && !isDriver)

            if needsRetake || isDriver {
                try await sendResizeIfDirty(blockId: blockId)
            }

            if needsRetake {
                try await claim(blockId: blockId, mode: .take)
            }

        case .request:
            if previousClaim == .take {
                // P3 empirical fix: rev 37 `own_block(request)` never downgrades `take`.
                // Always disown first, then re-issue `own_block(request)`.
                _ = try await transport.disownBlock(
                    sessionId: record.sessionId,
                    blockIds: ids
                )
                records[blockId]?.heldClaim = nil
                records[blockId]?.claimClientId = nil

                if let cap = records[blockId]?.desiredCapacity,
                    cap != records[blockId]?.lastSentCapacity
                {
                    try await transport.terminalResize(
                        sessionId: record.sessionId,
                        blockId: blockId,
                        grid: cap
                    )
                    records[blockId]?.lastSentCapacity = cap
                }

                let owners = try await transport.ownBlock(
                    sessionId: record.sessionId,
                    blockIds: ids,
                    mode: .request
                )
                let activeClientId = await resolveClientId()
                records[blockId]?.heldClaim = .request
                records[blockId]?.claimClientId = activeClientId
                if let owner = owners[blockId] {
                    records[blockId]?.ownerClientId = owner
                }
            } else if previousClaim == nil {
                if let cap = records[blockId]?.desiredCapacity,
                    cap != records[blockId]?.lastSentCapacity
                {
                    try await transport.terminalResize(
                        sessionId: record.sessionId,
                        blockId: blockId,
                        grid: cap
                    )
                    records[blockId]?.lastSentCapacity = cap
                }

                let owners = try await transport.ownBlock(
                    sessionId: record.sessionId,
                    blockIds: ids,
                    mode: .request
                )
                let activeClientId = await resolveClientId()
                records[blockId]?.heldClaim = .request
                records[blockId]?.claimClientId = activeClientId
                if let owner = owners[blockId] {
                    records[blockId]?.ownerClientId = owner
                }
            } else if case .driver = await derivedRole(for: blockId) {
                try await sendResizeIfDirty(blockId: blockId)
            }
        }
    }

    private func replayIntent(
        for blockId: String,
        targetClientId: String?,
        hadDisconnect: Bool
    ) async throws -> TerminalRole {
        try await withBlockLock(blockId) {
            guard var record = records[blockId] else {
                return .watching
            }

            let desiredClaim = Self.claimMode(for: record.intent)
            // Idempotency guard for cold-start `.restarted` racing with `bootstrapBlockSession`.
            if !hadDisconnect,
                let targetClientId,
                record.claimClientId == targetClientId,
                record.heldClaim == desiredClaim,
                record.desiredCapacity == record.lastSentCapacity
            {
                return await derivedRole(for: blockId)
            }

            // A reconnect must never preempt without a user action: replay `.take` as `.request`.
            // The intent is downgraded too, so later reconciles don't re-take behind our back.
            if record.intent == .take {
                record.intent = .request
            }
            record.heldClaim = nil
            record.claimClientId = nil
            record.lastSentCapacity = nil
            records[blockId] = record

            guard isControlConnected, let claimMode = Self.claimMode(for: record.intent) else {
                return await derivedRole(for: blockId)
            }

            if let cap = record.desiredCapacity {
                try await transport.terminalResize(
                    sessionId: record.sessionId,
                    blockId: blockId,
                    grid: cap
                )
                records[blockId]?.lastSentCapacity = cap
            }

            let ids = try NonEmptyBlockIDs.single(blockId)
            let owners = try await transport.ownBlock(
                sessionId: record.sessionId,
                blockIds: ids,
                mode: claimMode
            )
            let activeClientId = await resolveClientId()
            records[blockId]?.heldClaim = claimMode
            records[blockId]?.claimClientId = activeClientId
            if let owner = owners[blockId] {
                records[blockId]?.ownerClientId = owner
            }
            return await derivedRole(for: blockId)
        }
    }

    /// Disowns a claim left behind by a closed session. A block that is already gone answers
    /// 400/404; that means there is nothing to release, so it counts as success.
    private func flushPendingDisown(blockId: String, sessionId: String) async throws {
        let ids = try NonEmptyBlockIDs.single(blockId)
        do {
            _ = try await transport.disownBlock(sessionId: sessionId, blockIds: ids)
        } catch  where error.isRexClaimAlreadyGone {
            // Already released server-side.
        }
        pendingDisowns.removeValue(forKey: blockId)
    }

    private func sendResizeIfDirty(blockId: String) async throws {
        guard let record = records[blockId],
            let cap = record.desiredCapacity,
            cap != record.lastSentCapacity
        else {
            return
        }
        try await transport.terminalResize(
            sessionId: record.sessionId,
            blockId: blockId,
            grid: cap
        )
        records[blockId]?.lastSentCapacity = cap
    }

    private func claim(blockId: String, mode: RexClaimMode) async throws {
        guard let record = records[blockId] else { return }
        let ids = try NonEmptyBlockIDs.single(blockId)
        let owners = try await transport.ownBlock(
            sessionId: record.sessionId,
            blockIds: ids,
            mode: mode
        )
        let activeClientId = await resolveClientId()
        records[blockId]?.heldClaim = mode
        records[blockId]?.claimClientId = activeClientId
        if let owner = owners[blockId] {
            records[blockId]?.ownerClientId = owner
        }
    }

    private func resolveClientId() async -> String? {
        if let cachedClientId {
            return cachedClientId
        }
        return await transport.currentClientId
    }

    private func derivedRole(for blockId: String) async -> TerminalRole {
        guard let record = records[blockId] else { return .watching }
        if record.intent == .watch {
            return .watching
        }
        let myId: String?
        if let cachedClientId {
            myId = cachedClientId
        } else {
            myId = await transport.currentClientId
        }
        if let myId, record.ownerClientId == myId {
            return .driver
        }
        return .guest(ownerClientId: record.ownerClientId)
    }

    private func withBlockLock<T>(
        _ blockId: String,
        _ body: () async throws -> T
    ) async throws -> T {
        if lockedBlocks.contains(blockId) {
            await withCheckedContinuation { continuation in
                blockWaiters[blockId, default: []].append(continuation)
            }
        } else {
            lockedBlocks.insert(blockId)
        }

        defer {
            if var queue = blockWaiters[blockId], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    blockWaiters.removeValue(forKey: blockId)
                } else {
                    blockWaiters[blockId] = queue
                }
                next.resume()
            } else {
                lockedBlocks.remove(blockId)
            }
        }

        return try await body()
    }

    private static func claimMode(for intent: TerminalOwnershipIntent) -> RexClaimMode? {
        switch intent {
        case .watch: return nil
        case .request: return .request
        case .take: return .take
        }
    }

    private static func validGrid(_ grid: TerminalGrid) -> TerminalGrid? {
        guard grid.cols >= 1, grid.cols <= 65_535, grid.rows >= 1, grid.rows <= 65_535 else {
            return nil
        }
        return grid
    }
}
