import Foundation

public struct NormalizedOscResult: Equatable, Sendable {
    public let effectiveState: BlockState
    public let blockedKind: PromptKind?
    public let effectiveApp: String
    public let progress: Int?
    public let message: String?
    public let elevatedChildStatus: Bool
    public let annotatedRecords: [OscStatusRecord]

    public init(
        effectiveState: BlockState,
        blockedKind: PromptKind?,
        effectiveApp: String,
        progress: Int?,
        message: String?,
        elevatedChildStatus: Bool,
        annotatedRecords: [OscStatusRecord]
    ) {
        self.effectiveState = effectiveState
        self.blockedKind = blockedKind
        self.effectiveApp = effectiveApp
        self.progress = progress
        self.message = message
        self.elevatedChildStatus = elevatedChildStatus
        self.annotatedRecords = annotatedRecords
    }
}

/// Normalizes Rex OSC 7501 `terminal.program_status` records using invariant #5:
/// - Drop stale child records whose `ownerPid` / `ownerName` no longer match the live process tree.
/// - Elevate any active `blocked` (or more urgent) child over an `idle` root record.
public enum OscNormalizer {
    public static func liveProcessPairs(from process: ProcessInfoModel?) -> Set<String> {
        guard let process else {
            return []
        }
        var pairs = Set<String>()
        if let child = process.child {
            pairs.insert("\(child.pid):\(child.name)")
        }
        if let fg = process.foreground {
            pairs.insert("\(fg.pid):\(fg.name)")
        }
        for node in process.ancestors {
            pairs.insert("\(node.pid):\(node.name)")
        }
        return pairs
    }

    public static func liveProcessPIDs(from process: ProcessInfoModel?) -> Set<Int> {
        guard let process else {
            return []
        }
        var pids = Set<Int>()
        if let child = process.child {
            pids.insert(child.pid)
        }
        if let fg = process.foreground {
            pids.insert(fg.pid)
        }
        for node in process.ancestors {
            pids.insert(node.pid)
        }
        return pids
    }

    public static func normalize(
        records: [OscStatusRecord],
        process: ProcessInfoModel?,
        fallbackApp: String = "zsh"
    ) -> NormalizedOscResult {
        let livePairs = liveProcessPairs(from: process)
        let livePIDs = liveProcessPIDs(from: process)
        let hasLiveTree = !livePIDs.isEmpty

        var annotated: [OscStatusRecord] = records.map { record in
            var copy = record
            copy.elevated = false
            if record.id != nil && hasLiveTree {
                let pairMatches = livePairs.contains("\(record.ownerPid):\(record.ownerName)")
                copy.stale = !pairMatches
            } else {
                copy.stale = record.stale
            }
            return copy
        }

        let liveRecords = annotated.filter { !$0.stale }
        let latestRoot =
            liveRecords
            .filter { $0.id == nil }
            .max { $0.updatedAt < $1.updatedAt }
        let liveChildren = liveRecords.filter { $0.id != nil }

        let activeBlockedChild =
            liveChildren
            .filter { $0.state == .blocked }
            .max { $0.updatedAt < $1.updatedAt }

        if let child = activeBlockedChild,
            latestRoot == nil || latestRoot?.state == .idle || latestRoot?.state == .done
                || latestRoot?.state == .working
        {
            for idx in annotated.indices
            where annotated[idx].uniqueKey == child.uniqueKey {
                annotated[idx].elevated = true
            }
            return NormalizedOscResult(
                effectiveState: .blocked,
                blockedKind: child.kind,
                effectiveApp: child.effectiveApp.isEmpty ? fallbackApp : child.effectiveApp,
                progress: child.progress,
                message: child.message,
                elevatedChildStatus: true,
                annotatedRecords: annotated
            )
        }

        if let root = latestRoot {
            // Also elevate an error child over an idle root.
            if root.state == .idle,
                let errChild =
                    liveChildren
                    .filter({ $0.state == .error })
                    .max(by: { $0.updatedAt < $1.updatedAt })
            {
                for idx in annotated.indices
                where annotated[idx].uniqueKey == errChild.uniqueKey {
                    annotated[idx].elevated = true
                }
                return NormalizedOscResult(
                    effectiveState: .error,
                    blockedKind: nil,
                    effectiveApp: errChild.effectiveApp.isEmpty
                        ? fallbackApp : errChild.effectiveApp,
                    progress: errChild.progress,
                    message: errChild.message,
                    elevatedChildStatus: true,
                    annotatedRecords: annotated
                )
            }

            return NormalizedOscResult(
                effectiveState: root.state,
                blockedKind: root.kind,
                effectiveApp: root.effectiveApp.isEmpty ? fallbackApp : root.effectiveApp,
                progress: root.progress,
                message: root.message,
                elevatedChildStatus: false,
                annotatedRecords: annotated
            )
        }

        if let freshestChild = liveChildren.max(by: { $0.updatedAt < $1.updatedAt }) {
            return NormalizedOscResult(
                effectiveState: freshestChild.state,
                blockedKind: freshestChild.kind,
                effectiveApp: freshestChild.effectiveApp.isEmpty
                    ? fallbackApp : freshestChild.effectiveApp,
                progress: freshestChild.progress,
                message: freshestChild.message,
                elevatedChildStatus: freshestChild.state == .blocked,
                annotatedRecords: annotated
            )
        }

        return NormalizedOscResult(
            effectiveState: .idle,
            blockedKind: nil,
            effectiveApp: fallbackApp,
            progress: nil,
            message: nil,
            elevatedChildStatus: false,
            annotatedRecords: annotated
        )
    }
}
