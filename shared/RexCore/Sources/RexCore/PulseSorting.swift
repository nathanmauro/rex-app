import Foundation

public enum PulseSectionKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case pinned
    case blocked
    case error
    case working
    case done
    case idle

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pinned: "Pinned"
        case .blocked: "Needs you"
        case .error: "Error"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        }
    }

    public var stateForColor: BlockState? {
        switch self {
        case .pinned: nil
        case .blocked: .blocked
        case .error: .error
        case .working: .working
        case .done: .done
        case .idle: .idle
        }
    }
}

public struct PulseSectionGroup: Identifiable, Equatable, Sendable {
    public let kind: PulseSectionKind
    public let blocks: [BlockSummary]

    public var id: PulseSectionKind { kind }

    public init(kind: PulseSectionKind, blocks: [BlockSummary]) {
        self.kind = kind
        self.blocks = blocks
    }
}

public enum PulseSorting {
    /// Canonical Pulse order per `docs/protocol.md`:
    /// 1. `pinned == true` first, ordered by state urgency -> `updatedAt` desc -> full `blockId` asc.
    /// 2. Unpinned ordered by state urgency -> `updatedAt` desc -> full `blockId` asc.
    public static func sortBlocks(_ blocks: [BlockSummary]) -> [BlockSummary] {
        blocks.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned {
                return lhs.pinned && !rhs.pinned
            }
            if lhs.state.urgencyRank != rhs.state.urgencyRank {
                return lhs.state.urgencyRank < rhs.state.urgencyRank
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.blockId < rhs.blockId
        }
    }

    public static func computeCounts(for blocks: [BlockSummary]) -> StateCounts {
        var pinned = 0
        var blocked = 0
        var error = 0
        var working = 0
        var done = 0
        var idle = 0
        var unread = 0

        for block in blocks {
            if block.pinned {
                pinned += 1
            }
            if block.unread {
                unread += 1
            }
            switch block.state {
            case .blocked: blocked += 1
            case .error: error += 1
            case .working: working += 1
            case .done: done += 1
            case .idle: idle += 1
            }
        }

        return StateCounts(
            all: blocks.count,
            pinned: pinned,
            needsYou: blocked + error,
            blocked: blocked,
            error: error,
            working: working,
            done: done,
            idle: idle,
            unread: unread
        )
    }

    /// Counts all non-muted blocks with `state == .blocked` (including pinned ones).
    public static func computeAttentionCount(for blocks: [BlockSummary]) -> Int {
        blocks.reduce(into: 0) { count, block in
            if !block.muted && block.state == .blocked {
                count += 1
            }
        }
    }

    /// Ordered cycle targets for the `? N` Attention Jump chip.
    /// Cycles through non-muted `blocked` blocks, falling back to `error` blocks when zero blocked.
    public static func attentionTargets(in blocks: [BlockSummary]) -> [BlockSummary] {
        let sorted = sortBlocks(blocks)
        let blocked = sorted.filter { !$0.muted && $0.state == .blocked }
        if !blocked.isEmpty {
            return blocked
        }
        return sorted.filter { !$0.muted && $0.state == .error }
    }

    public static func filterBlocks(
        _ blocks: [BlockSummary],
        stateFilter: PulseStateFilter,
        selectedAgents: Set<AgentKind>,
        selectedSessionIDs: Set<String>
    ) -> [BlockSummary] {
        let sorted = sortBlocks(blocks)
        return sorted.filter { block in
            let matchesState: Bool =
                switch stateFilter {
                case .all: true
                case .needsYou: block.state == .blocked || block.state == .error
                case .working: block.state == .working
                case .done: block.state == .done
                case .idle: block.state == .idle
                case .pinned: block.pinned
                }
            if !matchesState {
                return false
            }
            if !selectedAgents.isEmpty && !selectedAgents.contains(block.agent) {
                return false
            }
            if !selectedSessionIDs.isEmpty && !selectedSessionIDs.contains(block.sessionId) {
                return false
            }
            return true
        }
    }

    public static func groupIntoSections(_ sortedBlocks: [BlockSummary]) -> [PulseSectionGroup] {
        var buckets: [PulseSectionKind: [BlockSummary]] = [:]
        for block in sortedBlocks {
            let kind: PulseSectionKind
            if block.pinned {
                kind = .pinned
            } else {
                switch block.state {
                case .blocked: kind = .blocked
                case .error: kind = .error
                case .working: kind = .working
                case .done: kind = .done
                case .idle: kind = .idle
                }
            }
            buckets[kind, default: []].append(block)
        }

        return PulseSectionKind.allCases.compactMap { kind in
            guard let items = buckets[kind], !items.isEmpty else {
                return nil
            }
            return PulseSectionGroup(kind: kind, blocks: items)
        }
    }
}
