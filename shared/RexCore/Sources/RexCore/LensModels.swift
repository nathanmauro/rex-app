import Foundation

// Additive `rex-bridge.v1` Lens contract models matching Mythos §5.1–§5.7.
// All new status-like fields are open `String` values to avoid breaking closed scalar enums.

// MARK: - §5.1 Lineage

public struct LineageHost: Codable, Equatable, Hashable, Sendable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

public struct LineageRoot: Codable, Equatable, Hashable, Sendable {
    public let source: String
    public let sessionId: String
    public let title: String?
    public let cwd: String?
    public let model: String?
    public let startedAt: String?
    public let profile: String?

    public init(
        source: String,
        sessionId: String,
        title: String? = nil,
        cwd: String? = nil,
        model: String? = nil,
        startedAt: String? = nil,
        profile: String? = nil
    ) {
        self.source = source
        self.sessionId = sessionId
        self.title = title
        self.cwd = cwd
        self.model = model
        self.startedAt = startedAt
        self.profile = profile
    }
}

public struct LineageResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let protocolVersion: String
    public let blockId: String
    public let etag: String
    public let generatedAt: String
    public let host: LineageHost
    public let root: LineageRoot?
    public let runs: [LineageRun]
    public let agents: [LineageAgent]
    public let previousAgents: [LineageEpoch]
    public let truncated: Bool

    public init(
        ok: Bool = true,
        protocolVersion: String = "rex-bridge.v1",
        blockId: String,
        etag: String,
        generatedAt: String,
        host: LineageHost,
        root: LineageRoot? = nil,
        runs: [LineageRun] = [],
        agents: [LineageAgent] = [],
        previousAgents: [LineageEpoch] = [],
        truncated: Bool = false
    ) {
        self.ok = ok
        self.protocolVersion = protocolVersion
        self.blockId = blockId
        self.etag = etag
        self.generatedAt = generatedAt
        self.host = host
        self.root = root
        self.runs = runs
        self.agents = agents
        self.previousAgents = previousAgents
        self.truncated = truncated
    }
}

public struct LineageRun: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let runId: String
    /// Open string (e.g. `"claude-workflow"`, `"agy-swarm"`).
    public let kind: String
    public let name: String
    public let summary: String?
    /// Open string (e.g. `"running"`, `"completed"`, `"killed"`, `"failed"`, `"stale"`).
    public let status: String
    public let startedAt: String?
    public let durationMs: Int?
    public let agentCount: Int
    public let totalTokens: Int?
    public let totalToolCalls: Int?
    public let phases: [LineagePhase]

    public var id: String { runId }

    public init(
        runId: String,
        kind: String,
        name: String,
        summary: String? = nil,
        status: String,
        startedAt: String? = nil,
        durationMs: Int? = nil,
        agentCount: Int,
        totalTokens: Int? = nil,
        totalToolCalls: Int? = nil,
        phases: [LineagePhase] = []
    ) {
        self.runId = runId
        self.kind = kind
        self.name = name
        self.summary = summary
        self.status = status
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.agentCount = agentCount
        self.totalTokens = totalTokens
        self.totalToolCalls = totalToolCalls
        self.phases = phases
    }
}

public struct LineagePhase: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let index: Int
    public let title: String
    public let detail: String?
    public let done: Int
    public let total: Int
    public let status: String
    public let stages: [LineageStage]

    public var id: Int { index }

    public init(
        index: Int,
        title: String,
        detail: String? = nil,
        done: Int,
        total: Int,
        status: String,
        stages: [LineageStage] = []
    ) {
        self.index = index
        self.title = title
        self.detail = detail
        self.done = done
        self.total = total
        self.status = status
        self.stages = stages
    }
}

public struct LineageStage: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let agentId: String
    public let label: String
    /// Open string (e.g. `"queued"`, `"running"`, `"done"`, `"failed"`, `"killed"`, `"cached"`).
    public let status: String
    public let verdict: String?
    public let summary: String?
    public let model: String?
    public let startedAt: String?
    public let durationMs: Int?
    public let toolCalls: Int?
    public let tokens: Int?
    public let hasTranscript: Bool

    public var id: String { agentId }

    public init(
        agentId: String,
        label: String,
        status: String,
        verdict: String? = nil,
        summary: String? = nil,
        model: String? = nil,
        startedAt: String? = nil,
        durationMs: Int? = nil,
        toolCalls: Int? = nil,
        tokens: Int? = nil,
        hasTranscript: Bool
    ) {
        self.agentId = agentId
        self.label = label
        self.status = status
        self.verdict = verdict
        self.summary = summary
        self.model = model
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.toolCalls = toolCalls
        self.tokens = tokens
        self.hasTranscript = hasTranscript
    }
}

public struct LineageAgent: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let agentId: String
    public let parentAgentId: String?
    public let depth: Int
    public let source: String
    /// Open string (e.g. `"claude-agent"`, `"codex-thread"`, `"agy-subagent"`).
    public let kind: String
    public let label: String
    public let agentType: String?
    public let status: String
    public let summary: String?
    public let model: String?
    public let startedAt: String?
    public let durationMs: Int?
    public let toolCalls: Int?
    public let tokens: Int?
    public let turnId: String?
    public let hasTranscript: Bool

    public var id: String { agentId }

    public init(
        agentId: String,
        parentAgentId: String? = nil,
        depth: Int,
        source: String,
        kind: String,
        label: String,
        agentType: String? = nil,
        status: String,
        summary: String? = nil,
        model: String? = nil,
        startedAt: String? = nil,
        durationMs: Int? = nil,
        toolCalls: Int? = nil,
        tokens: Int? = nil,
        turnId: String? = nil,
        hasTranscript: Bool
    ) {
        self.agentId = agentId
        self.parentAgentId = parentAgentId
        self.depth = depth
        self.source = source
        self.kind = kind
        self.label = label
        self.agentType = agentType
        self.status = status
        self.summary = summary
        self.model = model
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.toolCalls = toolCalls
        self.tokens = tokens
        self.turnId = turnId
        self.hasTranscript = hasTranscript
    }
}

public struct LineageEpoch: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let epochId: String
    public let source: String
    public let sessionId: String
    public let title: String?
    public let startedAt: String?
    public let endedAt: String?
    public let current: Bool

    public var id: String { epochId }

    public init(
        epochId: String,
        source: String,
        sessionId: String,
        title: String? = nil,
        startedAt: String? = nil,
        endedAt: String? = nil,
        current: Bool
    ) {
        self.epochId = epochId
        self.source = source
        self.sessionId = sessionId
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.current = current
    }
}

// MARK: - §5.3 Media

public struct ImageAttachment: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let mediaId: String
    public let url: String
    public let mimeType: String
    public let byteSize: Int?
    public let width: Int?
    public let height: Int?
    public let label: String?
    /// Open string (e.g. `"user"`, `"tool"`, `"system"`).
    public let origin: String
    public let toolCallId: String?

    public var id: String { mediaId }

    public init(
        mediaId: String,
        url: String,
        mimeType: String,
        byteSize: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        label: String? = nil,
        origin: String,
        toolCallId: String? = nil
    ) {
        self.mediaId = mediaId
        self.url = url
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.width = width
        self.height = height
        self.label = label
        self.origin = origin
        self.toolCallId = toolCallId
    }
}

// MARK: - §5.4 Commands

public struct CommandRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let turnId: String
    public let agentId: String?
    public let tool: String
    public let command: String
    public let description: String?
    public let cwd: String?
    public let startedAt: String?
    public let durationMs: Int?
    public let exitCode: Int?
    /// Open string (e.g. `"running"`, `"ok"`, `"error"`, `"interrupted"`, `"unknown"`).
    public let status: String
    public let background: Bool
    public let outputPreview: String?
    public let outputMediaId: String?
    public let truncated: Bool

    public init(
        id: String,
        turnId: String,
        agentId: String? = nil,
        tool: String,
        command: String,
        description: String? = nil,
        cwd: String? = nil,
        startedAt: String? = nil,
        durationMs: Int? = nil,
        exitCode: Int? = nil,
        status: String,
        background: Bool = false,
        outputPreview: String? = nil,
        outputMediaId: String? = nil,
        truncated: Bool = false
    ) {
        self.id = id
        self.turnId = turnId
        self.agentId = agentId
        self.tool = tool
        self.command = command
        self.description = description
        self.cwd = cwd
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.exitCode = exitCode
        self.status = status
        self.background = background
        self.outputPreview = outputPreview
        self.outputMediaId = outputMediaId
        self.truncated = truncated
    }
}

public struct CommandsResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let protocolVersion: String
    public let blockId: String
    public let source: String
    public let commands: [CommandRecord]
    public let hasMore: Bool
    public let nextBefore: String?

    public init(
        ok: Bool? = true,
        protocolVersion: String = "rex-bridge.v1",
        blockId: String,
        source: String,
        commands: [CommandRecord],
        hasMore: Bool,
        nextBefore: String? = nil
    ) {
        self.ok = ok
        self.protocolVersion = protocolVersion
        self.blockId = blockId
        self.source = source
        self.commands = commands
        self.hasMore = hasMore
        self.nextBefore = nextBefore
    }
}

// MARK: - §5.5 Extended Diff

public struct DiffBranchBase: Codable, Equatable, Hashable, Sendable {
    public let ref: String
    public let sha: String
    public let mergeBaseSha: String?

    public init(ref: String, sha: String, mergeBaseSha: String? = nil) {
        self.ref = ref
        self.sha = sha
        self.mergeBaseSha = mergeBaseSha
    }
}

public struct DiffBranchHead: Codable, Equatable, Hashable, Sendable {
    public let branch: String?
    public let sha: String

    public init(branch: String? = nil, sha: String) {
        self.branch = branch
        self.sha = sha
    }
}

public struct DiffStats: Codable, Equatable, Hashable, Sendable {
    public let filesChanged: Int?
    public let additions: Int
    public let deletions: Int

    public init(filesChanged: Int? = nil, additions: Int, deletions: Int) {
        self.filesChanged = filesChanged
        self.additions = additions
        self.deletions = deletions
    }
}

public struct DiffBranchMeta: Codable, Equatable, Hashable, Sendable {
    /// Open string (e.g. `"working"`, `"branch"`).
    public let mode: String?
    public let base: DiffBranchBase?
    public let head: DiffBranchHead?
    public let bases: [String]?
    public let stats: DiffStats?

    public init(
        mode: String? = nil,
        base: DiffBranchBase? = nil,
        head: DiffBranchHead? = nil,
        bases: [String]? = nil,
        stats: DiffStats? = nil
    ) {
        self.mode = mode
        self.base = base
        self.head = head
        self.bases = bases
        self.stats = stats
    }
}

public struct ExtendedDiffFile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let fileId: String?
    public let patchHash: String?
    public let path: String
    public let oldPath: String?
    public let status: String
    public let binary: Bool
    public let added: Int
    public let removed: Int
    public let additions: Int?
    public let deletions: Int?
    public let patch: String

    public var id: String { fileId ?? path }

    public var effectiveAdditions: Int { additions ?? added }
    public var effectiveDeletions: Int { deletions ?? removed }

    public init(
        fileId: String? = nil,
        patchHash: String? = nil,
        path: String,
        oldPath: String? = nil,
        status: String,
        binary: Bool,
        added: Int,
        removed: Int,
        additions: Int? = nil,
        deletions: Int? = nil,
        patch: String
    ) {
        self.fileId = fileId
        self.patchHash = patchHash
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.binary = binary
        self.added = added
        self.removed = removed
        self.additions = additions
        self.deletions = deletions
        self.patch = patch
    }

    public init(file: DiffFile) {
        self.fileId = file.fileId
        self.patchHash = file.patchHash
        self.path = file.path
        self.oldPath = file.oldPath
        self.status = file.status
        self.binary = file.binary
        self.added = file.added
        self.removed = file.removed
        self.additions = file.additions
        self.deletions = file.deletions
        self.patch = file.patch
    }
}

// MARK: - §5.7 Transcript Cursor

public struct TranscriptCursor: Codable, Equatable, Hashable, Sendable {
    public let oldest: String?
    public let newest: String?
    public let fileSize: Int64
    public let generation: String

    public init(
        oldest: String? = nil,
        newest: String? = nil,
        fileSize: Int64,
        generation: String
    ) {
        self.oldest = oldest
        self.newest = newest
        self.fileSize = fileSize
        self.generation = generation
    }
}
