import Foundation

// MARK: - 64-bit Wire Integer Newtypes (§4)

/// Server-scoped monotonic revision (`UInt64`, safe past `Int32.max`).
/// Compare revisions only within a single server `instance_id`.
public struct RexRevision:
    RawRepresentable, Codable, Hashable, Comparable, Sendable,
    CustomStringConvertible, ExpressibleByIntegerLiteral
{
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(integerLiteral value: UInt64) {
        self.rawValue = value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rawValue = try container.decode(UInt64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: RexRevision, rhs: RexRevision) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { String(rawValue) }
}

/// Control-plane sequence number (`UInt64`). Resets to 0 on every socket open.
public struct ControlSeq:
    RawRepresentable, Codable, Hashable, Comparable, Sendable,
    CustomStringConvertible, ExpressibleByIntegerLiteral
{
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(integerLiteral value: UInt64) {
        self.rawValue = value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rawValue = try container.decode(UInt64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: ControlSeq, rhs: ControlSeq) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { String(rawValue) }
}

/// Data-plane cumulative byte offset (`UInt64`) for `RESUME`.
public struct StreamOffset:
    RawRepresentable, Codable, Hashable, Comparable, Sendable,
    CustomStringConvertible, ExpressibleByIntegerLiteral
{
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: UInt64) {
        self.rawValue = rawValue
    }

    public init(integerLiteral value: UInt64) {
        self.rawValue = value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.rawValue = try container.decode(UInt64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func < (lhs: StreamOffset, rhs: StreamOffset) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String { String(rawValue) }
}

// MARK: - Theme Identifier (pure Foundation, shared by routing & launch args)

public enum RexThemeID: String, CaseIterable, Codable, Sendable, Identifiable {
    case charcoal
    case oled
    case tokyoNight = "tokyo-night"
    case light

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .charcoal: "Charcoal"
        case .oled: "OLED Black"
        case .tokyoNight: "Tokyo Night"
        case .light: "Light"
        }
    }

    public var subtitle: String {
        switch self {
        case .charcoal: "Default near-neutral dark"
        case .oled: "True #000000 black surfaces"
        case .tokyoNight: "Cool twilight indigo"
        case .light: "Warm paper contrast"
        }
    }

    public init?(flexible raw: String) {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "charcoal": self = .charcoal
        case "oled", "oled-black", "black": self = .oled
        case "tokyo-night", "tokyonight", "tokyo_night": self = .tokyoNight
        case "light": self = .light
        default: return nil
        }
    }
}

// MARK: - Scalar Enums

public enum AgentKind: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case claude
    case codex
    case agy
    case shell

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "Agy"
        case .shell: "Shell"
        }
    }

    public var monogram: String {
        switch self {
        case .claude: "C"
        case .codex: "X"
        case .agy: "A"
        case .shell: ">_"
        }
    }
}

public enum BlockState: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case blocked
    case error
    case working
    case done
    case idle

    public var id: String { rawValue }

    public var urgencyRank: Int {
        switch self {
        case .blocked: 0
        case .error: 1
        case .working: 2
        case .done: 3
        case .idle: 4
        }
    }

    public var label: String {
        switch self {
        case .blocked: "Needs you"
        case .error: "Error"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        }
    }

    public var shortLabel: String {
        switch self {
        case .blocked: "Blocked"
        case .error: "Error"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        }
    }
}

public enum PromptKind: String, Codable, Hashable, Sendable {
    case permission
    case question
    case auth
}

public enum PromptOptionStyle: String, Codable, Hashable, Sendable {
    case primary
    case `default`
    case warning
    case danger
}

public enum VoiceMode: String, CaseIterable, Codable, Hashable, Sendable {
    case `operator`
    case session

    public var label: String {
        switch self {
        case .operator: "Operator"
        case .session: "Session"
        }
    }
}

public enum VoicePlace: String, Codable, Hashable, Sendable {
    case room
    case starting
    case mac
    case phone
    case other
    case off

    public var label: String {
        switch self {
        case .room: "In room"
        case .starting: "Starting"
        case .mac: "On Mac"
        case .phone: "On phone"
        case .other: "Other"
        case .off: "Off"
        }
    }
}

public enum VoiceCallState: String, Codable, Hashable, Sendable {
    case live
    case asleep
    case closing
    case closed
}

public enum VoiceAudioTarget: String, Codable, Hashable, Sendable {
    case mac
    case phone
    case none
}

public enum BosunAttachStatus: String, Codable, Hashable, Sendable {
    case started
    case alreadyRunning = "already_running"
    case moved
    case voiceFailed = "voice_failed"
    case runningElsewhere = "running_elsewhere"
    case changed
    case needsChoice = "needs_choice"
    case failed
}

public enum TransportMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case bridge
    case direct
    case demo

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bridge: "Bridge"
        case .direct: "Direct"
        case .demo: "Demo"
        }
    }
}

public enum DetailTab: String, CaseIterable, Hashable, Sendable, Identifiable {
    case stream
    case terminal
    case inspect

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .stream: "Stream"
        case .terminal: "Terminal"
        case .inspect: "Inspect"
        }
    }
}

public enum HomeViewMode: String, CaseIterable, Hashable, Sendable, Identifiable {
    case pulse
    case spaces

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .pulse: "Inbox"
        case .spaces: "Spaces"
        }
    }
}

public enum PulseStateFilter: String, CaseIterable, Hashable, Sendable, Identifiable {
    case all
    case needsYou = "needs_you"
    case working
    case done
    case idle
    case pinned

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .needsYou: "Needs you"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        case .pinned: "Pinned"
        }
    }
}

public enum SearchScope: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case all
    case roster
    case transcripts

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All"
        case .roster: "Sessions"
        case .transcripts: "Transcripts"
        }
    }
}

public enum NamedKey: String, CaseIterable, Codable, Sendable {
    case enter
    case escape
    case tab
    case shiftTab = "shift+tab"
    case backspace
    case up
    case down
    case left
    case right
    case home
    case end
    case pageup
    case pagedown
    case ctrlC = "ctrl+c"
    case ctrlD = "ctrl+d"
    case ctrlZ = "ctrl+z"
    case ctrlL = "ctrl+l"
    case ctrlA = "ctrl+a"
    case ctrlE = "ctrl+e"
    case ctrlU = "ctrl+u"
    case ctrlW = "ctrl+w"
    case ctrlR = "ctrl+r"
    case space
    case y
    case n

    public var rawEscapeSequence: String {
        switch self {
        case .enter: "\r"
        case .escape: "\u{1B}"
        case .tab: "\t"
        case .shiftTab: "\u{1B}[Z"
        case .backspace: "\u{7F}"
        case .up: "\u{1B}[A"
        case .down: "\u{1B}[B"
        case .right: "\u{1B}[C"
        case .left: "\u{1B}[D"
        case .home: "\u{1B}[H"
        case .end: "\u{1B}[F"
        case .pageup: "\u{1B}[5~"
        case .pagedown: "\u{1B}[6~"
        case .ctrlC: "\u{03}"
        case .ctrlD: "\u{04}"
        case .ctrlZ: "\u{1A}"
        case .ctrlL: "\u{0C}"
        case .ctrlA: "\u{01}"
        case .ctrlE: "\u{05}"
        case .ctrlU: "\u{15}"
        case .ctrlW: "\u{17}"
        case .ctrlR: "\u{12}"
        case .space: " "
        case .y: "y"
        case .n: "n"
        }
    }
}

// MARK: - Error Envelope

public struct BridgeErrorEnvelope: Codable, Sendable {
    public let ok: Bool
    public let error: BridgeErrorPayload

    public init(
        ok: Bool,
        error: BridgeErrorPayload
    ) {
        self.ok = ok
        self.error = error
    }
}

public struct BridgeErrorPayload: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let retryable: Bool
    public let details: BridgeErrorDetails?

    public init(
        code: String,
        message: String,
        retryable: Bool,
        details: BridgeErrorDetails?
    ) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details
    }
}

public struct BridgeErrorDetails: Codable, Equatable, Sendable {
    public let draftPreview: String?

    public init(
        draftPreview: String?
    ) {
        self.draftPreview = draftPreview
    }
}

public struct RexAPIError: Error, LocalizedError, Equatable, Sendable {
    public let statusCode: Int
    public let code: String
    public let message: String
    public let retryable: Bool
    public let draftPreview: String?

    public var errorDescription: String? { message }

    public static func network(_ message: String) -> RexAPIError {
        RexAPIError(
            statusCode: 0,
            code: "network_error",
            message: message,
            retryable: true,
            draftPreview: nil
        )
    }

    public init(
        statusCode: Int,
        code: String,
        message: String,
        retryable: Bool,
        draftPreview: String?
    ) {
        self.statusCode = statusCode
        self.code = code
        self.message = message
        self.retryable = retryable
        self.draftPreview = draftPreview
    }
}

// MARK: - Core Snapshot & Session Models

public struct ActiveFocusByBackend: Codable, Equatable, Sendable {
    public let rex: String?
    public let herdr: String?

    public init(rex: String? = nil, herdr: String? = nil) {
        self.rex = rex
        self.herdr = herdr
    }

    public subscript(backend: String) -> String? {
        switch backend {
        case "rex": rex
        case "herdr": herdr
        default: nil
        }
    }
}

public struct ActiveFocusState: Codable, Equatable, Sendable {
    public let seq: Int
    public let updatedAt: String
    public let backend: String?
    public let blockId: String?
    public let byBackend: ActiveFocusByBackend

    public init(
        seq: Int,
        updatedAt: String,
        backend: String? = nil,
        blockId: String? = nil,
        byBackend: ActiveFocusByBackend = ActiveFocusByBackend()
    ) {
        self.seq = seq
        self.updatedAt = updatedAt
        self.backend = backend
        self.blockId = blockId
        self.byBackend = byBackend
    }
}

public struct StateSnapshot: Codable, Equatable, Sendable {
    public let protocolVersion: String
    public let mode: String
    public var revision: UInt64
    public var generatedAt: String
    public var host: HostInfo
    public var attentionCount: Int
    public var counts: StateCounts
    public var sessions: [SessionGroup]
    public var blocks: [BlockSummary]
    public var voice: VoicePlaceState
    public var activeFocus: ActiveFocusState?

    public var rexRevision: RexRevision { RexRevision(revision) }

    public init(
        protocolVersion: String,
        mode: String,
        revision: UInt64,
        generatedAt: String,
        host: HostInfo,
        attentionCount: Int,
        counts: StateCounts,
        sessions: [SessionGroup],
        blocks: [BlockSummary],
        voice: VoicePlaceState,
        activeFocus: ActiveFocusState? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.mode = mode
        self.revision = revision
        self.generatedAt = generatedAt
        self.host = host
        self.attentionCount = attentionCount
        self.counts = counts
        self.sessions = sessions
        self.blocks = blocks
        self.voice = voice
        self.activeFocus = activeFocus
    }
}

public struct DemoStateFixture: Codable, Sendable {
    public let ok: Bool?
    public let protocolVersion: String
    public let mode: String
    public let revision: UInt64
    public let generatedAt: String
    public let host: HostInfo
    public let attentionCount: Int
    public let counts: StateCounts
    public let sessions: [SessionGroup]
    public let blocks: [BlockSummary]
    public let voice: VoicePlaceState
    public let voiceCaptions: [VoiceCaptionSegment]?
    public let blockDetails: [String: DemoBlockDetailBody]?
    public let activeFocus: ActiveFocusState?

    public var snapshot: StateSnapshot {
        StateSnapshot(
            protocolVersion: protocolVersion,
            mode: mode,
            revision: revision,
            generatedAt: generatedAt,
            host: host,
            attentionCount: attentionCount,
            counts: counts,
            sessions: sessions,
            blocks: blocks,
            voice: voice,
            activeFocus: activeFocus
        )
    }

    public init(
        ok: Bool?,
        protocolVersion: String,
        mode: String,
        revision: UInt64,
        generatedAt: String,
        host: HostInfo,
        attentionCount: Int,
        counts: StateCounts,
        sessions: [SessionGroup],
        blocks: [BlockSummary],
        voice: VoicePlaceState,
        voiceCaptions: [VoiceCaptionSegment]?,
        blockDetails: [String: DemoBlockDetailBody]?,
        activeFocus: ActiveFocusState? = nil
    ) {
        self.ok = ok
        self.protocolVersion = protocolVersion
        self.mode = mode
        self.revision = revision
        self.generatedAt = generatedAt
        self.host = host
        self.attentionCount = attentionCount
        self.counts = counts
        self.sessions = sessions
        self.blocks = blocks
        self.voice = voice
        self.voiceCaptions = voiceCaptions
        self.blockDetails = blockDetails
        self.activeFocus = activeFocus
    }
}

public struct DemoBlockDetailBody: Codable, Equatable, Sendable {
    public let process: ProcessInfoModel
    public let oscHistory: [OscStatusRecord]
    public let ports: [ListeningPort]
    public let modes: TerminalModes
    public let size: TerminalSize

    public init(
        process: ProcessInfoModel,
        oscHistory: [OscStatusRecord],
        ports: [ListeningPort],
        modes: TerminalModes,
        size: TerminalSize
    ) {
        self.process = process
        self.oscHistory = oscHistory
        self.ports = ports
        self.modes = modes
        self.size = size
    }
}

public struct HostInfo: Codable, Equatable, Sendable {
    public let hostId: String
    public let hostName: String
    public let tailnetUrl: String
    public let directRexUrl: String
    public let rexApiRevision: Int
    public let rexServerVersion: String
    public var rexConnected: Bool
    public var herdrConnected: Bool?
    public var herdrVersion: String?

    public init(
        hostId: String,
        hostName: String,
        tailnetUrl: String,
        directRexUrl: String,
        rexApiRevision: Int,
        rexServerVersion: String,
        rexConnected: Bool,
        herdrConnected: Bool? = nil,
        herdrVersion: String? = nil
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.tailnetUrl = tailnetUrl
        self.directRexUrl = directRexUrl
        self.rexApiRevision = rexApiRevision
        self.rexServerVersion = rexServerVersion
        self.rexConnected = rexConnected
        self.herdrConnected = herdrConnected
        self.herdrVersion = herdrVersion
    }
}

public struct StateCounts: Codable, Equatable, Sendable {
    public let all: Int
    public let pinned: Int
    public let needsYou: Int
    public let blocked: Int
    public let error: Int
    public let working: Int
    public let done: Int
    public let idle: Int
    public let unread: Int

    public static let empty = StateCounts(
        all: 0,
        pinned: 0,
        needsYou: 0,
        blocked: 0,
        error: 0,
        working: 0,
        done: 0,
        idle: 0,
        unread: 0
    )

    public init(
        all: Int,
        pinned: Int,
        needsYou: Int,
        blocked: Int,
        error: Int,
        working: Int,
        done: Int,
        idle: Int,
        unread: Int
    ) {
        self.all = all
        self.pinned = pinned
        self.needsYou = needsYou
        self.blocked = blocked
        self.error = error
        self.working = working
        self.done = done
        self.idle = idle
        self.unread = unread
    }
}

public struct BlockMeta: Codable, Equatable, Hashable, Sendable {
    public var pinned: Bool
    public var muted: Bool
    public var unread: Bool
    public var unreadCount: Int

    public init(
        pinned: Bool,
        muted: Bool,
        unread: Bool,
        unreadCount: Int
    ) {
        self.pinned = pinned
        self.muted = muted
        self.unread = unread
        self.unreadCount = unreadCount
    }
}

public struct BlockSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let blockId: String
    public let sessionId: String
    public let windowId: String
    public var sessionLabel: String
    public var windowLabel: String
    public var title: String
    public var agent: AgentKind
    public var agentApp: String
    public var state: BlockState
    public var blockedKind: PromptKind?
    public var progress: Int?
    public var lastWords: String
    public var cwd: String
    public var repo: String?
    public var branch: String?
    public var dirty: Bool
    public var diffAdded: Int
    public var diffRemoved: Int
    public var ports: [Int]
    public var hasTranscript: Bool
    public var transcriptProfile: String?
    public var voiceAttached: Bool
    public var lastExit: Int?
    public var mode2004: Bool
    public var cols: Int
    public var rows: Int
    public var ownerClientId: String?
    public var pinned: Bool
    public var muted: Bool
    public var unread: Bool
    public var unreadCount: Int
    public var updatedAt: String
    public var prompt: PromptCard?
    public var elevatedChildStatus: Bool
    public var flavor: String
    public var backend: String?
    public var remoteHost: String?
    public var herdrTerminalId: String?
    public var herdrSpaceId: String?
    public var herdrTabId: String?
    public var supportsGuestTyping: Bool?
    public var supportsResize: Bool?

    // Full opaque UUIDv7 blockId — never truncate to an 8-char prefix.
    public var id: String { blockId }

    public var isHerdr: Bool {
        backend == "herdr"
    }

    public var isRemote: Bool {
        guard let remoteHost else {
            return false
        }
        return !remoteHost.isEmpty
    }

    public var sourceBadgeLabel: String {
        if isHerdr {
            if let remoteHost, !remoteHost.isEmpty {
                return "\(remoteHost)·HRD"
            }
            return "HRD"
        }
        return "REX"
    }

    public var meta: BlockMeta {
        get {
            BlockMeta(
                pinned: pinned,
                muted: muted,
                unread: unread,
                unreadCount: unreadCount
            )
        }
        set {
            pinned = newValue.pinned
            muted = newValue.muted
            unread = newValue.unread
            unreadCount = newValue.unreadCount
        }
    }

    public var defaultTab: DetailTab {
        hasTranscript ? .stream : .terminal
    }

    public init(
        blockId: String,
        sessionId: String,
        windowId: String,
        sessionLabel: String,
        windowLabel: String,
        title: String,
        agent: AgentKind,
        agentApp: String,
        state: BlockState,
        blockedKind: PromptKind?,
        progress: Int?,
        lastWords: String,
        cwd: String,
        repo: String?,
        branch: String?,
        dirty: Bool,
        diffAdded: Int,
        diffRemoved: Int,
        ports: [Int],
        hasTranscript: Bool,
        transcriptProfile: String?,
        voiceAttached: Bool,
        lastExit: Int?,
        mode2004: Bool,
        cols: Int,
        rows: Int,
        ownerClientId: String?,
        pinned: Bool,
        muted: Bool,
        unread: Bool,
        unreadCount: Int,
        updatedAt: String,
        prompt: PromptCard?,
        elevatedChildStatus: Bool,
        flavor: String,
        backend: String? = nil,
        remoteHost: String? = nil,
        herdrTerminalId: String? = nil,
        herdrSpaceId: String? = nil,
        herdrTabId: String? = nil,
        supportsGuestTyping: Bool? = nil,
        supportsResize: Bool? = nil
    ) {
        self.blockId = blockId
        self.sessionId = sessionId
        self.windowId = windowId
        self.sessionLabel = sessionLabel
        self.windowLabel = windowLabel
        self.title = title
        self.agent = agent
        self.agentApp = agentApp
        self.state = state
        self.blockedKind = blockedKind
        self.progress = progress
        self.lastWords = lastWords
        self.cwd = cwd
        self.repo = repo
        self.branch = branch
        self.dirty = dirty
        self.diffAdded = diffAdded
        self.diffRemoved = diffRemoved
        self.ports = ports
        self.hasTranscript = hasTranscript
        self.transcriptProfile = transcriptProfile
        self.voiceAttached = voiceAttached
        self.lastExit = lastExit
        self.mode2004 = mode2004
        self.cols = cols
        self.rows = rows
        self.ownerClientId = ownerClientId
        self.pinned = pinned
        self.muted = muted
        self.unread = unread
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
        self.prompt = prompt
        self.elevatedChildStatus = elevatedChildStatus
        self.flavor = flavor
        self.backend = backend
        self.remoteHost = remoteHost
        self.herdrTerminalId = herdrTerminalId
        self.herdrSpaceId = herdrSpaceId
        self.herdrTabId = herdrTabId
        self.supportsGuestTyping = supportsGuestTyping
        self.supportsResize = supportsResize
    }
}

public struct SessionGroup: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let sessionId: String
    public var label: String
    public var revision: UInt64
    public var activeWindowId: String?
    public var windows: [WindowGroup]
    public var backend: String?
    public var remoteHost: String?

    public var id: String { sessionId }

    public var rexRevision: RexRevision { RexRevision(revision) }

    public var isHerdr: Bool {
        backend == "herdr"
    }

    public var sourceBadgeLabel: String {
        if isHerdr {
            if let remoteHost, !remoteHost.isEmpty {
                return "\(remoteHost)·HRD"
            }
            return "HRD"
        }
        return "REX"
    }

    public init(
        sessionId: String,
        label: String,
        revision: UInt64,
        activeWindowId: String?,
        windows: [WindowGroup],
        backend: String? = nil,
        remoteHost: String? = nil
    ) {
        self.sessionId = sessionId
        self.label = label
        self.revision = revision
        self.activeWindowId = activeWindowId
        self.windows = windows
        self.backend = backend
        self.remoteHost = remoteHost
    }
}

public struct WindowGroup: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let windowId: String
    public let sessionId: String
    public var label: String
    public var index: Int
    public var focusedBlockId: String?
    public var panes: [PaneRect]

    public var id: String { windowId }

    public init(
        windowId: String,
        sessionId: String,
        label: String,
        index: Int,
        focusedBlockId: String?,
        panes: [PaneRect]
    ) {
        self.windowId = windowId
        self.sessionId = sessionId
        self.label = label
        self.index = index
        self.focusedBlockId = focusedBlockId
        self.panes = panes
    }
}

public struct PaneRect: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let blockId: String
    public let layer: String
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double
    public var focused: Bool
    public var state: BlockState
    public var agent: AgentKind
    public var title: String

    public var id: String { blockId }
    public var isFloating: Bool { layer == "floating" }

    public init(
        blockId: String,
        layer: String,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        focused: Bool,
        state: BlockState,
        agent: AgentKind,
        title: String
    ) {
        self.blockId = blockId
        self.layer = layer
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.focused = focused
        self.state = state
        self.agent = agent
        self.title = title
    }
}

// MARK: - Prompt Cards

public struct PromptCard: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let promptId: String
    public let blockId: String
    public let kind: PromptKind
    public let title: String
    public let question: String
    public let commandPreview: String?
    public let fingerprint: String
    public let paintedAt: String
    public let armDelayMs: Int
    public let allowCustomText: Bool
    public let options: [PromptOption]

    public var id: String { promptId }

    public var inlineOptions: [PromptOption] {
        Array(options.filter(\.inlineVisible).prefix(2))
    }

    public var hasOverflowOptions: Bool {
        options.count > inlineOptions.count
    }

    public init(
        promptId: String,
        blockId: String,
        kind: PromptKind,
        title: String,
        question: String,
        commandPreview: String?,
        fingerprint: String,
        paintedAt: String,
        armDelayMs: Int,
        allowCustomText: Bool,
        options: [PromptOption]
    ) {
        self.promptId = promptId
        self.blockId = blockId
        self.kind = kind
        self.title = title
        self.question = question
        self.commandPreview = commandPreview
        self.fingerprint = fingerprint
        self.paintedAt = paintedAt
        self.armDelayMs = armDelayMs
        self.allowCustomText = allowCustomText
        self.options = options
    }
}

public struct PromptOption: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let optionId: String
    public let label: String
    public let shortLabel: String
    public let description: String?
    public let isDefault: Bool
    public let style: PromptOptionStyle
    public let requiresConfirm: Bool
    public let confirmLabel: String?
    public let inlineVisible: Bool

    public var id: String { optionId }

    public init(
        optionId: String,
        label: String,
        shortLabel: String,
        description: String?,
        isDefault: Bool,
        style: PromptOptionStyle,
        requiresConfirm: Bool,
        confirmLabel: String?,
        inlineVisible: Bool
    ) {
        self.optionId = optionId
        self.label = label
        self.shortLabel = shortLabel
        self.description = description
        self.isDefault = isDefault
        self.style = style
        self.requiresConfirm = requiresConfirm
        self.confirmLabel = confirmLabel
        self.inlineVisible = inlineVisible
    }
}

// MARK: - Transcript

public struct TranscriptResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let blockId: String
    public let source: String
    public let profilePath: String?
    public let sessionFile: String?
    public let hasMore: Bool
    public let nextCursor: String?
    public let totalTurns: Int
    public var turns: [TranscriptTurn]
    public let agentId: String?
    public let cursor: TranscriptCursor?

    public init(
        ok: Bool?,
        blockId: String,
        source: String,
        profilePath: String?,
        sessionFile: String?,
        hasMore: Bool,
        nextCursor: String?,
        totalTurns: Int,
        turns: [TranscriptTurn],
        agentId: String? = nil,
        cursor: TranscriptCursor? = nil
    ) {
        self.ok = ok
        self.blockId = blockId
        self.source = source
        self.profilePath = profilePath
        self.sessionFile = sessionFile
        self.hasMore = hasMore
        self.nextCursor = nextCursor
        self.totalTurns = totalTurns
        self.turns = turns
        self.agentId = agentId
        self.cursor = cursor
    }
}

public struct DemoTranscriptsFixture: Codable, Sendable {
    public let protocolVersion: String
    public let byBlockId: [String: TranscriptResponse]

    public init(
        protocolVersion: String,
        byBlockId: [String: TranscriptResponse]
    ) {
        self.protocolVersion = protocolVersion
        self.byBlockId = byBlockId
    }
}

public struct TranscriptTurn: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let turnId: String
    public let blockId: String
    public let role: String
    public var text: String
    public let timestamp: String
    public var streaming: Bool
    public let model: String?
    public var tools: [TranscriptToolCall]
    public let durationMs: Int?
    public var images: [ImageAttachment]?
    public var handoffs: [String]?
    public var byteCursor: String?
    public var truncated: Bool?

    public var id: String { turnId }

    public init(
        turnId: String,
        blockId: String,
        role: String,
        text: String,
        timestamp: String,
        streaming: Bool,
        model: String?,
        tools: [TranscriptToolCall],
        durationMs: Int?,
        images: [ImageAttachment]? = nil,
        handoffs: [String]? = nil,
        byteCursor: String? = nil,
        truncated: Bool? = nil
    ) {
        self.turnId = turnId
        self.blockId = blockId
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.streaming = streaming
        self.model = model
        self.tools = tools
        self.durationMs = durationMs
        self.images = images
        self.handoffs = handoffs
        self.byteCursor = byteCursor
        self.truncated = truncated
    }
}

public struct TranscriptToolCall: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let toolId: String
    public let name: String
    public let summary: String
    public let status: String
    public let outputPreview: String?
    public var images: [ImageAttachment]?
    public var outputMediaId: String?
    public var exitCode: Int?
    public var durationMs: Int?
    public var agentId: String?

    public var id: String { toolId }

    public init(
        toolId: String,
        name: String,
        summary: String,
        status: String,
        outputPreview: String?,
        images: [ImageAttachment]? = nil,
        outputMediaId: String? = nil,
        exitCode: Int? = nil,
        durationMs: Int? = nil,
        agentId: String? = nil
    ) {
        self.toolId = toolId
        self.name = name
        self.summary = summary
        self.status = status
        self.outputPreview = outputPreview
        self.images = images
        self.outputMediaId = outputMediaId
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.agentId = agentId
    }
}

// MARK: - Screen Snapshot

public struct ScreenResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let blockId: String
    public let format: String
    public let cols: Int
    public let rows: Int
    public let cursorX: Int
    public let cursorY: Int
    public let cursorVisible: Bool
    public let mode2004: Bool
    public let altScreen: Bool
    public let ownerClientId: String?
    public let snapshotSeq: Int
    public var content: String

    public init(
        ok: Bool?,
        blockId: String,
        format: String,
        cols: Int,
        rows: Int,
        cursorX: Int,
        cursorY: Int,
        cursorVisible: Bool,
        mode2004: Bool,
        altScreen: Bool,
        ownerClientId: String?,
        snapshotSeq: Int,
        content: String
    ) {
        self.ok = ok
        self.blockId = blockId
        self.format = format
        self.cols = cols
        self.rows = rows
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.cursorVisible = cursorVisible
        self.mode2004 = mode2004
        self.altScreen = altScreen
        self.ownerClientId = ownerClientId
        self.snapshotSeq = snapshotSeq
        self.content = content
    }
}

public struct DemoScreensFixture: Codable, Sendable {
    public let protocolVersion: String
    public let byBlockId: [String: ScreenResponse]

    public init(
        protocolVersion: String,
        byBlockId: [String: ScreenResponse]
    ) {
        self.protocolVersion = protocolVersion
        self.byBlockId = byBlockId
    }
}

// MARK: - Block Detail & Inspect

public struct BlockDetailResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let block: BlockSummary
    public let process: ProcessInfoModel
    public let oscHistory: [OscStatusRecord]
    public let ports: [ListeningPort]
    public let modes: TerminalModes
    public let size: TerminalSize

    public init(
        ok: Bool?,
        block: BlockSummary,
        process: ProcessInfoModel,
        oscHistory: [OscStatusRecord],
        ports: [ListeningPort],
        modes: TerminalModes,
        size: TerminalSize
    ) {
        self.ok = ok
        self.block = block
        self.process = process
        self.oscHistory = oscHistory
        self.ports = ports
        self.modes = modes
        self.size = size
    }
}

public struct ProcessNode: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let pid: Int
    public let name: String
    public let argv0: String
    public let path: String?
    public let cwd: String?

    public var id: Int { pid }

    public init(
        pid: Int,
        name: String,
        argv0: String,
        path: String?,
        cwd: String?
    ) {
        self.pid = pid
        self.name = name
        self.argv0 = argv0
        self.path = path
        self.cwd = cwd
    }
}

public struct ProcessInfoModel: Codable, Equatable, Sendable {
    public let lastExit: Int?
    public let home: String?
    public let child: ProcessNode?
    public let foreground: ProcessNode?
    public let ancestors: [ProcessNode]

    public init(
        lastExit: Int?,
        home: String?,
        child: ProcessNode?,
        foreground: ProcessNode?,
        ancestors: [ProcessNode]
    ) {
        self.lastExit = lastExit
        self.home = home
        self.child = child
        self.foreground = foreground
        self.ancestors = ancestors
    }
}

public struct OscStatusRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String?
    public let state: BlockState
    public let kind: PromptKind?
    public let app: String
    public let effectiveApp: String
    public let progress: Int?
    public let message: String?
    public let updatedAt: String
    public let ownerPid: Int
    public let ownerName: String
    public var stale: Bool
    public var elevated: Bool

    public var uniqueKey: String {
        "\(id ?? "root")|\(ownerPid)|\(updatedAt)|\(state.rawValue)"
    }

    public init(
        id: String?,
        state: BlockState,
        kind: PromptKind?,
        app: String,
        effectiveApp: String,
        progress: Int?,
        message: String?,
        updatedAt: String,
        ownerPid: Int,
        ownerName: String,
        stale: Bool,
        elevated: Bool
    ) {
        self.id = id
        self.state = state
        self.kind = kind
        self.app = app
        self.effectiveApp = effectiveApp
        self.progress = progress
        self.message = message
        self.updatedAt = updatedAt
        self.ownerPid = ownerPid
        self.ownerName = ownerName
        self.stale = stale
        self.elevated = elevated
    }
}

public struct ListeningPort: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let port: Int
    public let protocolName: String
    public let address: String
    public let pid: Int
    public let processName: String
    public let url: String

    public var id: String { "\(port)-\(pid)" }

    public enum CodingKeys: String, CodingKey {
        case port
        case protocolName = "protocol"
        case address
        case pid
        case processName
        case url
    }

    public init(
        port: Int,
        protocolName: String,
        address: String,
        pid: Int,
        processName: String,
        url: String
    ) {
        self.port = port
        self.protocolName = protocolName
        self.address = address
        self.pid = pid
        self.processName = processName
        self.url = url
    }
}

public struct TerminalModes: Codable, Equatable, Sendable {
    public let bracketedPaste2004: Bool
    public let altScreen: Bool
    public let applicationCursor: Bool
    public let focusEvents: Bool
    public let mouseTracking: Bool
    public let kittyKeyboard: Bool

    public init(
        bracketedPaste2004: Bool,
        altScreen: Bool,
        applicationCursor: Bool,
        focusEvents: Bool,
        mouseTracking: Bool,
        kittyKeyboard: Bool
    ) {
        self.bracketedPaste2004 = bracketedPaste2004
        self.altScreen = altScreen
        self.applicationCursor = applicationCursor
        self.focusEvents = focusEvents
        self.mouseTracking = mouseTracking
        self.kittyKeyboard = kittyKeyboard
    }
}

public struct TerminalSize: Codable, Equatable, Sendable {
    public let cols: Int
    public let rows: Int
    public let cellWidthPx: Int
    public let cellHeightPx: Int

    public init(
        cols: Int,
        rows: Int,
        cellWidthPx: Int,
        cellHeightPx: Int
    ) {
        self.cols = cols
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
    }
}

// MARK: - Git & Diff

public struct DiffResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let blockId: String
    public let git: GitInfo?
    public let truncated: Bool
    public let files: [DiffFile]
    public let mode: String?
    public let base: DiffBranchBase?
    public let head: DiffBranchHead?
    public let bases: [String]?
    public let stats: DiffStats?

    public var branchMeta: DiffBranchMeta {
        DiffBranchMeta(mode: mode, base: base, head: head, bases: bases, stats: stats)
    }

    public init(
        ok: Bool?,
        blockId: String,
        git: GitInfo?,
        truncated: Bool,
        files: [DiffFile],
        mode: String? = nil,
        base: DiffBranchBase? = nil,
        head: DiffBranchHead? = nil,
        bases: [String]? = nil,
        stats: DiffStats? = nil
    ) {
        self.ok = ok
        self.blockId = blockId
        self.git = git
        self.truncated = truncated
        self.files = files
        self.mode = mode
        self.base = base
        self.head = head
        self.bases = bases
        self.stats = stats
    }
}

public struct DemoDiffsFixture: Codable, Sendable {
    public let protocolVersion: String
    public let byBlockId: [String: DiffResponse]

    public init(
        protocolVersion: String,
        byBlockId: [String: DiffResponse]
    ) {
        self.protocolVersion = protocolVersion
        self.byBlockId = byBlockId
    }
}

public struct GitInfo: Codable, Equatable, Sendable {
    public let repo: String
    public let rootPath: String
    public let branch: String
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let dirty: Bool
    public let stagedCount: Int
    public let unstagedCount: Int
    public let untrackedCount: Int
    public let added: Int
    public let removed: Int

    public init(
        repo: String,
        rootPath: String,
        branch: String,
        upstream: String?,
        ahead: Int,
        behind: Int,
        dirty: Bool,
        stagedCount: Int,
        unstagedCount: Int,
        untrackedCount: Int,
        added: Int,
        removed: Int
    ) {
        self.repo = repo
        self.rootPath = rootPath
        self.branch = branch
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.dirty = dirty
        self.stagedCount = stagedCount
        self.unstagedCount = unstagedCount
        self.untrackedCount = untrackedCount
        self.added = added
        self.removed = removed
    }
}

public struct DiffFile: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let path: String
    public let status: String
    public let added: Int
    public let removed: Int
    public let binary: Bool
    public let patch: String
    public let fileId: String?
    public let patchHash: String?
    public let oldPath: String?
    public let additions: Int?
    public let deletions: Int?

    public var id: String { path }

    public var asExtended: ExtendedDiffFile { ExtendedDiffFile(file: self) }

    public init(
        path: String,
        status: String,
        added: Int,
        removed: Int,
        binary: Bool,
        patch: String,
        fileId: String? = nil,
        patchHash: String? = nil,
        oldPath: String? = nil,
        additions: Int? = nil,
        deletions: Int? = nil
    ) {
        self.path = path
        self.status = status
        self.added = added
        self.removed = removed
        self.binary = binary
        self.patch = patch
        self.fileId = fileId
        self.patchHash = patchHash
        self.oldPath = oldPath
        self.additions = additions
        self.deletions = deletions
    }
}

// MARK: - Actions & Search

public struct ActionsResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let clientId: String?
    public let clientLabel: String?
    public let actions: [RexActionItem]

    public init(
        ok: Bool?,
        clientId: String?,
        clientLabel: String?,
        actions: [RexActionItem]
    ) {
        self.ok = ok
        self.clientId = clientId
        self.clientLabel = clientLabel
        self.actions = actions
    }
}

public struct RexActionItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let name: String
    public let category: String
    public let label: String
    public let description: String
    public let requiresBlock: Bool
    public let destructive: Bool

    public var id: String { name }

    public init(
        name: String,
        category: String,
        label: String,
        description: String,
        requiresBlock: Bool,
        destructive: Bool
    ) {
        self.name = name
        self.category = category
        self.label = label
        self.description = description
        self.requiresBlock = requiresBlock
        self.destructive = destructive
    }
}

public struct ActionPerformResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let action: String
    public let performedAt: String

    public init(
        ok: Bool,
        action: String,
        performedAt: String
    ) {
        self.ok = ok
        self.action = action
        self.performedAt = performedAt
    }
}

public struct SearchResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let query: String
    public let scope: String
    public let capped: Bool
    public let elapsedMs: Int
    public let rosterHits: [RosterSearchHit]
    public let transcriptHits: [TranscriptSearchHit]

    public init(
        ok: Bool?,
        query: String,
        scope: String,
        capped: Bool,
        elapsedMs: Int,
        rosterHits: [RosterSearchHit],
        transcriptHits: [TranscriptSearchHit]
    ) {
        self.ok = ok
        self.query = query
        self.scope = scope
        self.capped = capped
        self.elapsedMs = elapsedMs
        self.rosterHits = rosterHits
        self.transcriptHits = transcriptHits
    }
}

public struct RosterSearchHit: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let blockId: String
    public let sessionId: String
    public let title: String
    public let sessionLabel: String
    public let windowLabel: String
    public let agent: AgentKind
    public let state: BlockState
    public let branch: String?
    public let ports: [Int]
    public let matchField: String
    public let snippet: String
    public let score: Double

    public var id: String { "\(blockId)-\(matchField)" }

    public init(
        blockId: String,
        sessionId: String,
        title: String,
        sessionLabel: String,
        windowLabel: String,
        agent: AgentKind,
        state: BlockState,
        branch: String?,
        ports: [Int],
        matchField: String,
        snippet: String,
        score: Double
    ) {
        self.blockId = blockId
        self.sessionId = sessionId
        self.title = title
        self.sessionLabel = sessionLabel
        self.windowLabel = windowLabel
        self.agent = agent
        self.state = state
        self.branch = branch
        self.ports = ports
        self.matchField = matchField
        self.snippet = snippet
        self.score = score
    }
}

public struct TranscriptSearchHit: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let blockId: String
    public let turnId: String
    public let role: String
    public let title: String
    public let agent: AgentKind
    public let timestamp: String
    public let snippet: String
    public let matchStart: Int
    public let matchLength: Int

    public var id: String { "\(blockId)-\(turnId)-\(matchStart)" }

    public init(
        blockId: String,
        turnId: String,
        role: String,
        title: String,
        agent: AgentKind,
        timestamp: String,
        snippet: String,
        matchStart: Int,
        matchLength: Int
    ) {
        self.blockId = blockId
        self.turnId = turnId
        self.role = role
        self.title = title
        self.agent = agent
        self.timestamp = timestamp
        self.snippet = snippet
        self.matchStart = matchStart
        self.matchLength = matchLength
    }
}

// MARK: - Mutations & Health

public struct HealthResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let protocolVersion: String
    public let version: String
    public let mode: String
    public let rexConnected: Bool
    public let rexApiRevision: Int
    public let rexServerVersion: String
    public let bosunAvailable: Bool
    public let sttAvailable: Bool
    public let hostName: String
    public let uptimeMs: Int
    public let now: String
    public let capabilities: [String]?
    public let herdrConnected: Bool?
    public let herdrVersion: String?

    public init(
        ok: Bool,
        protocolVersion: String,
        version: String,
        mode: String,
        rexConnected: Bool,
        rexApiRevision: Int,
        rexServerVersion: String,
        bosunAvailable: Bool,
        sttAvailable: Bool,
        hostName: String,
        uptimeMs: Int,
        now: String,
        capabilities: [String]? = nil,
        herdrConnected: Bool? = nil,
        herdrVersion: String? = nil
    ) {
        self.ok = ok
        self.protocolVersion = protocolVersion
        self.version = version
        self.mode = mode
        self.rexConnected = rexConnected
        self.rexApiRevision = rexApiRevision
        self.rexServerVersion = rexServerVersion
        self.bosunAvailable = bosunAvailable
        self.sttAvailable = sttAvailable
        self.hostName = hostName
        self.uptimeMs = uptimeMs
        self.now = now
        self.capabilities = capabilities
        self.herdrConnected = herdrConnected
        self.herdrVersion = herdrVersion
    }
}

public struct SendRequest: Codable, Equatable, Sendable {
    public let text: String
    public let submit: Bool
    public let idempotencyKey: String
    public let forceWhileTyping: Bool
    public let allowUnsafeNewlines: Bool
    public let flattenNewlines: Bool

    public init(
        text: String,
        submit: Bool,
        idempotencyKey: String,
        forceWhileTyping: Bool,
        allowUnsafeNewlines: Bool,
        flattenNewlines: Bool
    ) {
        self.text = text
        self.submit = submit
        self.idempotencyKey = idempotencyKey
        self.forceWhileTyping = forceWhileTyping
        self.allowUnsafeNewlines = allowUnsafeNewlines
        self.flattenNewlines = flattenNewlines
    }
}

public struct SendResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let idempotencyKey: String
    public let status: String
    public let bytesWritten: Int
    public let mode2004: Bool
    public let draftCheckMs: Int
    public let sentAt: String

    public init(
        ok: Bool,
        blockId: String,
        idempotencyKey: String,
        status: String,
        bytesWritten: Int,
        mode2004: Bool,
        draftCheckMs: Int,
        sentAt: String
    ) {
        self.ok = ok
        self.blockId = blockId
        self.idempotencyKey = idempotencyKey
        self.status = status
        self.bytesWritten = bytesWritten
        self.mode2004 = mode2004
        self.draftCheckMs = draftCheckMs
        self.sentAt = sentAt
    }
}

public struct KeyResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let key: String
    public let bytesWritten: Int

    public init(
        ok: Bool,
        blockId: String,
        key: String,
        bytesWritten: Int
    ) {
        self.ok = ok
        self.blockId = blockId
        self.key = key
        self.bytesWritten = bytesWritten
    }
}

public struct PromptAnswerRequest: Codable, Equatable, Sendable {
    public let promptId: String
    public let optionId: String
    public let fingerprint: String
    public let confirmed: Bool
    public let customText: String?
    public let idempotencyKey: String

    public init(
        promptId: String,
        optionId: String,
        fingerprint: String,
        confirmed: Bool,
        customText: String?,
        idempotencyKey: String
    ) {
        self.promptId = promptId
        self.optionId = optionId
        self.fingerprint = fingerprint
        self.confirmed = confirmed
        self.customText = customText
        self.idempotencyKey = idempotencyKey
    }
}

public struct PromptAnswerResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let promptId: String
    public let optionId: String
    public let status: String
    public let verified: Bool
    public let waitMs: Int

    public init(
        ok: Bool,
        blockId: String,
        promptId: String,
        optionId: String,
        status: String,
        verified: Bool,
        waitMs: Int
    ) {
        self.ok = ok
        self.blockId = blockId
        self.promptId = promptId
        self.optionId = optionId
        self.status = status
        self.verified = verified
        self.waitMs = waitMs
    }
}

public struct OwnBlockResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let owned: Bool
    public let ownerClientId: String?
    public let cols: Int
    public let rows: Int

    public init(
        ok: Bool,
        blockId: String,
        owned: Bool,
        ownerClientId: String?,
        cols: Int,
        rows: Int
    ) {
        self.ok = ok
        self.blockId = blockId
        self.owned = owned
        self.ownerClientId = ownerClientId
        self.cols = cols
        self.rows = rows
    }
}

public struct ResizeResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let cols: Int
    public let rows: Int

    public init(
        ok: Bool,
        blockId: String,
        cols: Int,
        rows: Int
    ) {
        self.ok = ok
        self.blockId = blockId
        self.cols = cols
        self.rows = rows
    }
}

public struct MetaUpdateResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let meta: BlockMeta

    public init(
        ok: Bool,
        blockId: String,
        meta: BlockMeta
    ) {
        self.ok = ok
        self.blockId = blockId
        self.meta = meta
    }
}

public struct WorkspaceCreateResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let sessionId: String
    public let windowId: String
    public let blockId: String
    public let replayed: Bool?

    public init(
        ok: Bool,
        sessionId: String,
        windowId: String,
        blockId: String,
        replayed: Bool? = nil
    ) {
        self.ok = ok
        self.sessionId = sessionId
        self.windowId = windowId
        self.blockId = blockId
        self.replayed = replayed
    }
}

public struct CloseBlockResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let emptySessionRemaining: Bool

    public init(
        ok: Bool,
        blockId: String,
        emptySessionRemaining: Bool
    ) {
        self.ok = ok
        self.blockId = blockId
        self.emptySessionRemaining = emptySessionRemaining
    }
}

public struct FocusMacResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String
    public let clientId: String

    public init(
        ok: Bool,
        blockId: String,
        clientId: String
    ) {
        self.ok = ok
        self.blockId = blockId
        self.clientId = clientId
    }
}

// MARK: - Voice Models

public struct VoicePlaceState: Codable, Equatable, Sendable {
    public var place: VoicePlace
    public var app: Bool
    public var appBusy: Bool
    public var daemon: Bool
    public var call: VoiceCallState
    public var audio: VoiceAudioTarget
    public var other: String?
    public var transition: String?
    public var helper: Bool
    public var active: String
    public var error: String?
    public var mode: VoiceMode
    public var attachedBlockId: String?
    public var attachedSessionId: String?
    public var room: String
    public var livekitUrl: String?

    public static let initialOff = VoicePlaceState(
        place: .off,
        app: false,
        appBusy: false,
        daemon: false,
        call: .closed,
        audio: .none,
        other: nil,
        transition: nil,
        helper: false,
        active: "",
        error: nil,
        mode: .operator,
        attachedBlockId: nil,
        attachedSessionId: nil,
        room: "bosun",
        livekitUrl: nil
    )

    public init(
        place: VoicePlace,
        app: Bool,
        appBusy: Bool,
        daemon: Bool,
        call: VoiceCallState,
        audio: VoiceAudioTarget,
        other: String?,
        transition: String?,
        helper: Bool,
        active: String,
        error: String?,
        mode: VoiceMode,
        attachedBlockId: String?,
        attachedSessionId: String?,
        room: String,
        livekitUrl: String?
    ) {
        self.place = place
        self.app = app
        self.appBusy = appBusy
        self.daemon = daemon
        self.call = call
        self.audio = audio
        self.other = other
        self.transition = transition
        self.helper = helper
        self.active = active
        self.error = error
        self.mode = mode
        self.attachedBlockId = attachedBlockId
        self.attachedSessionId = attachedSessionId
        self.room = room
        self.livekitUrl = livekitUrl
    }
}

public struct VoiceCaptionSegment: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let role: String
    public let text: String
    public let closed: Bool
    public let at: String
    public let blockId: String?

    public init(
        id: String,
        role: String,
        text: String,
        closed: Bool,
        at: String,
        blockId: String?
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.closed = closed
        self.at = at
        self.blockId = blockId
    }
}

public struct VoiceWarning: Codable, Equatable, Identifiable, Sendable {
    public let code: String
    public let blockId: String?
    public let message: String
    public let at: String

    public var id: String { "\(code)-\(at)-\(blockId ?? "global")" }

    public init(
        code: String,
        blockId: String?,
        message: String,
        at: String
    ) {
        self.code = code
        self.blockId = blockId
        self.message = message
        self.at = at
    }
}

public struct VoiceTokenResponse: Codable, Equatable, Sendable {
    public let ok: Bool?
    public let url: String
    public let token: String
    public let room: String
    public let identity: String
    public let expiresInSec: Int
    public let demo: Bool?

    public init(
        ok: Bool?,
        url: String,
        token: String,
        room: String,
        identity: String,
        expiresInSec: Int,
        demo: Bool?
    ) {
        self.ok = ok
        self.url = url
        self.token = token
        self.room = room
        self.identity = identity
        self.expiresInSec = expiresInSec
        self.demo = demo
    }
}

public struct VoiceClaimResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let via: String
    public let place: VoicePlace
    public let transition: String?
    public let reason: String?

    public init(
        ok: Bool,
        via: String,
        place: VoicePlace,
        transition: String?,
        reason: String?
    ) {
        self.ok = ok
        self.via = via
        self.place = place
        self.transition = transition
        self.reason = reason
    }
}

public struct VoiceAttachResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let status: BosunAttachStatus
    public let mode: VoiceMode
    public let blockId: String?
    public let sessionId: String?
    public let current: String?
    public let message: String?

    public init(
        ok: Bool,
        status: BosunAttachStatus,
        mode: VoiceMode,
        blockId: String?,
        sessionId: String?,
        current: String?,
        message: String?
    ) {
        self.ok = ok
        self.status = status
        self.mode = mode
        self.blockId = blockId
        self.sessionId = sessionId
        self.current = current
        self.message = message
    }
}

public struct VoiceStopAgentResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let blockId: String?
    public let action: String
    public let message: String?

    public init(
        ok: Bool,
        blockId: String?,
        action: String,
        message: String?
    ) {
        self.ok = ok
        self.blockId = blockId
        self.action = action
        self.message = message
    }
}

public struct DictateResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let text: String
    public let durationMs: Int
    public let engine: String

    public init(
        ok: Bool,
        text: String,
        durationMs: Int,
        engine: String
    ) {
        self.ok = ok
        self.text = text
        self.durationMs = durationMs
        self.engine = engine
    }
}

// MARK: - Timestamp Helpers

public enum RexTime {
    public static func parseISO(_ raw: String) -> Date? {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? fractional.parse(raw) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw)
    }

    public static func nowISO() -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())
    }

    public static func relativeString(from iso: String, relativeTo reference: Date) -> String {
        guard let date = parseISO(iso) else {
            return ""
        }
        let delta = max(0, Int(reference.timeIntervalSince(date)))
        if delta < 60 {
            return "\(delta)s"
        }
        let minutes = delta / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        let days = hours / 24
        return "\(days)d"
    }
}
