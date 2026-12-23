import AppKit
import Foundation
import Observation
import RexCore
import RexCoreUI
import RexTerminalKit
import RexVoice
import RexWire

public enum SidebarViewMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case shelves
    case spaces

    public var id: String { rawValue }
}

public enum SidebarFilterChip: String, CaseIterable, Codable, Identifiable, Sendable {
    case all
    case needsYou = "needs_you"
    case working

    public var id: String { rawValue }
}

public enum SidebarBackendFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case rex
    case herdr

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "All"
        case .rex: "Rex"
        case .herdr: "Herdr"
        }
    }

    public func matches(_ block: BlockSummary) -> Bool {
        switch self {
        case .all: true
        case .rex: !block.isHerdr
        case .herdr: block.isHerdr
        }
    }

    public func matches(_ session: SessionGroup, blocks: [BlockSummary]) -> Bool {
        switch self {
        case .all:
            return true
        case .rex:
            if session.backend != nil {
                return !session.isHerdr
            }
            return !session.sessionId.hasPrefix("herdr-space:")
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

public enum SelectionOrigin: Equatable, Sendable {
    case user
    case system
    case follow
}

public enum CockpitShelfKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case needsYou
    case working
    case idle

    public var id: String { rawValue }

    public var headerTitle: String {
        switch self {
        case .needsYou: "NEEDS YOU"
        case .working: "WORKING"
        case .idle: "IDLE"
        }
    }
}

public struct CockpitShelfSection: Identifiable, Equatable, Sendable {
    public let kind: CockpitShelfKind
    public let blocks: [BlockSummary]

    public var id: CockpitShelfKind { kind }
}

public enum PendingDestructiveAction: Identifiable, Equatable, Sendable {
    case closeBlock(blockId: String, title: String, isActiveWork: Bool)
    case destroySession(sessionId: String, label: String, paneCount: Int, hasActiveWork: Bool)

    public var id: String {
        switch self {
        case .closeBlock(let blockId, _, _): "close:\(blockId)"
        case .destroySession(let sessionId, _, _, _): "destroy:\(sessionId)"
        }
    }
}

public struct ToastMessage: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let isError: Bool

    public init(id: UUID = UUID(), text: String, isError: Bool = false) {
        self.id = id
        self.text = text
        self.isError = isError
    }
}

/// Top-level `@MainActor @Observable` state coordinator for `RexMac`.
@Observable
@MainActor
public final class CockpitStore {
    public static let defaultBridgeURL = "http://127.0.0.1:7460"
    public static let defaultRexUnixSocketPath =
        "\(NSHomeDirectory())/Library/Application Support/rex/server.sock"
    public static let defaultSidebarWidth: CGFloat = CockpitLayout.defaultSidebarWidth
    public static let minSidebarWidth: CGFloat = CockpitLayout.sidebarRange.lowerBound
    public static let maxSidebarWidth: CGFloat = CockpitLayout.sidebarRange.upperBound
    public static let maxWarmStreams = 4
    /// A window hidden for longer than this releases its PTY claim (occluded, minimized, or on
    /// another Space). Shorter blips (Mission Control, a sheet sliding over) keep it.
    public static let windowHiddenReleaseDelay: Duration = .seconds(1)
    /// Demo launches keep every preference in their own domain so they never touch the live app.
    public static let demoDefaultsSuiteName = "dev.nathan.rex.mac.demo"

    private enum DefaultsKey {
        static let themeID = "dev.nathan.rex.mac.themeID"
        static let sidebarWidth = "dev.nathan.rex.mac.sidebarWidth"
        static let lensWidth = "dev.nathan.rex.mac.lensWidth"
        /// Legacy proportional split; migrated once into `lensWidth`, then removed.
        static let legacyRightSplitRatio = "dev.nathan.rex.mac.rightSplitRatio"
        static let terminalFontSize = "dev.nathan.rex.mac.terminalFontSize"
        static let terminalFontFamily = "dev.nathan.rex.mac.terminalFontFamily"
        static let sidecarMode = "dev.nathan.rex.mac.sidecarMode"
        static let followFocusEnabled = "dev.nathan.rex.mac.followFocusEnabled"
        static let defaultOwnershipIntent = "dev.nathan.rex.mac.defaultOwnershipIntent"
        static let preferredEditor = "dev.nathan.rex.mac.preferredEditor"
        static let bridgeURL = "dev.nathan.rex.mac.bridgeURL"
        static let rexUnixSocketPath = "dev.nathan.rex.mac.rexUnixSocketPath"
        static let sidebarMode = "dev.nathan.rex.mac.sidebarMode"
    }

    // MARK: - Dependencies

    public let defaults: UserDefaults
    public let focusCoordinator: FocusCoordinator
    public let voiceCoordinator: VoiceCoordinator
    public let lensStore: LensStore

    public private(set) var transport: any RexTransport
    public private(set) var terminalBackend: any TerminalBackend
    public private(set) var followFocusController: FollowFocusController!
    private var compositeBackend: CompositeTerminalBackend?
    private var liveRexBackend: LiveRexTerminalBackend?
    private var bridgeTerminalBackend: BridgeTerminalBackend?
    private let injectedTransport: (any RexTransport)?
    private let injectedTerminalBackend: (any TerminalBackend)?

    // MARK: - Persisted Preferences

    public var themeID: RexThemeID {
        didSet {
            defaults.set(themeID.rawValue, forKey: DefaultsKey.themeID)
            let termTheme = TerminalTheme(theme: theme)
            for controller in warmControllers.values {
                controller.applyTheme(termTheme)
            }
        }
    }

    public var sidebarWidth: CGFloat {
        didSet {
            let clamped = Self.clampSidebarWidth(sidebarWidth)
            if clamped != sidebarWidth {
                sidebarWidth = clamped
                return
            }
            defaults.set(Double(clamped), forKey: DefaultsKey.sidebarWidth)
        }
    }

    /// Preferred docked lens width in points. The effective width comes from `CockpitLayout`.
    public var lensWidth: CGFloat {
        didSet {
            let clamped = Self.clampLensWidth(lensWidth)
            if clamped != lensWidth {
                lensWidth = clamped
                return
            }
            defaults.set(Double(clamped), forKey: DefaultsKey.lensWidth)
        }
    }

    public var terminalFontSize: CGFloat {
        didSet {
            let clamped = SwiftTermSurface.clampFontSize(terminalFontSize)
            if abs(clamped - terminalFontSize) > 0.001 {
                terminalFontSize = clamped
                return
            }
            defaults.set(Double(clamped), forKey: DefaultsKey.terminalFontSize)
            for controller in warmControllers.values {
                controller.setFont(family: terminalFontFamily, size: clamped)
            }
        }
    }

    public var terminalFontFamily: String {
        didSet {
            defaults.set(terminalFontFamily, forKey: DefaultsKey.terminalFontFamily)
            let activeId = selectedBlockId
            for (blockId, controller) in warmControllers {
                if blockId == activeId {
                    controller.setFont(family: terminalFontFamily, size: terminalFontSize)
                } else {
                    controller.stop()
                    warmControllers.removeValue(forKey: blockId)
                    warmLRUOrder.removeAll { $0 == blockId }
                }
            }
        }
    }

    /// Persisted opt-in focus following. Defaults to `false` in full cockpit and `true` while
    /// Sidecar Mode is active unless the user explicitly toggles and persists a preference.
    public var isFollowFocusEnabled: Bool {
        didSet {
            if !suppressFollowFocusPersistence {
                hasExplicitFollowFocusPreference = true
                defaults.set(isFollowFocusEnabled, forKey: DefaultsKey.followFocusEnabled)
            }
            followFocusController?.setEnabled(isFollowFocusEnabled)
        }
    }

    public var defaultOwnershipIntent: TerminalOwnershipIntent {
        didSet {
            // Only `.request` and `.watch` are offered as defaults.
            if defaultOwnershipIntent == .take {
                defaultOwnershipIntent = .request
                return
            }
            defaults.set(
                defaultOwnershipIntent.rawValue, forKey: DefaultsKey.defaultOwnershipIntent)
            reconcilePaneIntents()
        }
    }

    public var preferredEditor: PreferredEditor {
        didSet {
            defaults.set(preferredEditor.rawValue, forKey: DefaultsKey.preferredEditor)
        }
    }

    public var bridgeURLString: String {
        didSet {
            defaults.set(bridgeURLString, forKey: DefaultsKey.bridgeURL)
        }
    }

    public var rexUnixSocketPath: String {
        didSet {
            defaults.set(rexUnixSocketPath, forKey: DefaultsKey.rexUnixSocketPath)
        }
    }

    public var sidebarMode: SidebarViewMode {
        didSet {
            defaults.set(sidebarMode.rawValue, forKey: DefaultsKey.sidebarMode)
        }
    }

    // MARK: - Layout & Shell State

    public var sidebarCollapsed = false
    public private(set) var isSidecarMode: Bool
    public private(set) var isEnteringSidecar = false
    public private(set) var savedCockpitWindowWidth: CGFloat?
    public var onRequestWindowSidecarTransition:
        ((_ entering: Bool, _ restoreWidth: CGFloat?) -> Void)?
    public var lensMode: LensMode = .docked
    /// Window width last laid out, so lens toggles know whether the dock is auto-hidden.
    public var layoutWindowWidth: CGFloat = CockpitLayout.defaultWindowWidth
    public var isSplitDragging = false

    public var isTerminalMounted: Bool {
        !isSidecarMode && !isEnteringSidecar
    }

    public var windowMinWidth: CGFloat {
        isSidecarMode ? CockpitLayout.sidecarMinWidth : CockpitLayout.windowMinWidth
    }

    /// Compatibility view of `lensMode` for menus and the header toggle.
    public var lensCollapsed: Bool {
        get {
            lensMode == .collapsed
        }
        set {
            if newValue {
                lensMode = .collapsed
            } else if lensMode == .collapsed {
                lensMode = .docked
            }
        }
    }

    /// Invariant O3: the full-width Lens Rack is an overlay over the workspace. Flipping this
    /// NEVER alters terminal frame bounds or triggers `SIGWINCH`.
    public var isLensExpanded: Bool {
        get {
            lensMode.isExpanded
        }
        set {
            if newValue {
                if !lensMode.isExpanded {
                    lensMode = .expanded(wasDocked: lensMode == .docked)
                }
            } else if case .expanded(let wasDocked) = lensMode {
                lensMode = wasDocked ? .docked : .collapsed
            }
        }
    }

    public var layout: CockpitLayout {
        layout(forWindowWidth: layoutWindowWidth)
    }

    /// True when the Lens Rack is visibly on screen (expanded, Sidecar, or docked without auto-hide).
    public var isLensShown: Bool {
        isSidecarMode || lensMode.isExpanded || (lensMode == .docked && !layout.isLensAutoHidden)
    }

    public func layout(forWindowWidth width: CGFloat) -> CockpitLayout {
        CockpitLayout.solve(
            windowWidth: width,
            sidebarPref: sidebarWidth,
            sidebarCollapsed: sidebarCollapsed,
            lensPref: lensWidth,
            lensMode: lensMode,
            sidecarMode: isSidecarMode
        )
    }
    /// True while the expanded lens or Sidecar hides the terminal; gates capacity reports via
    /// `LiveResizeSource.obscured`.
    public var isTerminalObscured: Bool {
        isLensExpanded || isSidecarMode || isEnteringSidecar
    }
    public var sidebarFilter: SidebarFilterChip = .all
    public var backendFilter: SidebarBackendFilter = .all
    public private(set) var hasMoreHistoryByBlock: [String: Bool] = [:]

    // MARK: - Connection & Roster State

    public private(set) var isDemoMode: Bool
    public private(set) var connectionHealth: ConnectionHealth = .disconnected
    public private(set) var snapshot: StateSnapshot?
    public private(set) var blocks: [BlockSummary] = []
    public private(set) var sessions: [SessionGroup] = []
    public private(set) var counts: StateCounts = .empty
    public private(set) var attentionCount: Int = 0
    public private(set) var selectedBlockId: String?
    public private(set) var lastKnownTerminalCapacity: TerminalGrid?

    // MARK: - Shell Lens Rack Seam State

    public var openLensTabsByBlock: [String: [ShellLensTab]] = [:]
    public var activeLensTabByBlock: [String: ShellLensTab] = [:]
    public var lineageByBlockId: [String: LineageResponse] = [:]

    // MARK: - Modals, Popovers & Transient Feedback

    public var isQuickJumpPresented = false
    public var isSearchPresented = false
    public var searchInitialQuery = ""
    public var searchInitialScope: SearchScope = .all
    public var isNewSessionPresented = false
    public var isSettingsPresented = false
    public var isVoicePopoverPresented = false
    public var renamingBlock: BlockSummary?
    public var pendingDestructiveAction: PendingDestructiveAction?
    public var submittingPromptBlockId: String?
    public var toast: ToastMessage?

    // MARK: - Warm Stream LRU Cache (Invariant O4: 1 visible + up to 3 warm)

    private var warmControllers: [String: ShellTerminalPaneController] = [:]
    private var warmLRUOrder: [String] = []

    // MARK: - Cross-Window PTY Ownership

    /// What the user chose per pane (Watch / Request / Take). The wire intent is derived by
    /// `reconcilePaneIntents()`: only the selected pane of a visible window may claim.
    private var userIntentByBlock: [String: TerminalOwnershipIntent] = [:]
    public private(set) var isWindowVisible = true
    /// Optional live probe of the hosting `NSWindow` occlusion state; consulted when the hidden
    /// debounce fires so a pre-orderFront notification can never latch the pane into `.watch`.
    public var liveWindowVisibilityProbe: (() -> Bool)?
    private var windowHiddenTask: Task<Void, Never>?
    private var dragStartWidth: CGFloat?

    // MARK: - Internal Tasks & Counters

    private var eventLoopTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var upsertFlushTask: Task<Void, Never>?
    private var pendingBlockUpserts: [String: BlockSummary] = [:]
    private var pendingUpsertRevision: UInt64?
    private var pendingUpsertAttention: Int?
    private var pendingUpsertCounts: StateCounts?
    private var sidecarTransitionGeneration: UInt64 = 0
    private var hasExplicitFollowFocusPreference = false
    private var suppressFollowFocusPersistence = false
    private var clockDate = Date()
    private var hasBooted = false
    private var pendingLaunchBlockId: String?
    private var pendingLaunchLens: ShellLensKind?
    private var attentionCycleIndex = 0
    private var lastClosedBlockBackup: BlockSummary?

    /// Count of explicit `focusOnMac` calls (useful for invariant testing).
    public private(set) var focusOnMacCallCount = 0

    // MARK: - Computed Properties

    public var theme: RexTheme {
        RexTheme.resolve(themeID)
    }

    public var hostName: String {
        snapshot?.host.hostName ?? "Mac"
    }

    public var herdrConnected: Bool {
        snapshot?.host.herdrConnected == true
    }

    public var showsBackendFilter: Bool {
        herdrConnected || blocks.contains(where: \.isHerdr)
    }

    public var showsRowSourceBadges: Bool {
        blocks.contains(where: \.isHerdr) && blocks.contains(where: { !$0.isHerdr })
    }

    public var filteredSessions: [SessionGroup] {
        guard backendFilter != .all else {
            return sessions
        }
        return sessions.filter { backendFilter.matches($0, blocks: blocks) }
    }

    public var activeEndpointDisplay: String {
        transport.displayEndpoint
    }

    public var selectedBlock: BlockSummary? {
        guard let selectedBlockId else {
            return nil
        }
        return blocks.first { $0.blockId == selectedBlockId }
    }

    public var activeTerminalController: ShellTerminalPaneController? {
        guard let selectedBlockId else {
            return nil
        }
        return warmControllers[selectedBlockId]
    }

    public var warmStreamBlockIds: [String] {
        warmLRUOrder
    }

    public var referenceDate: Date {
        if isDemoMode, let iso = snapshot?.generatedAt, let snapDate = RexTime.parseISO(iso) {
            return snapDate
        }
        return clockDate
    }

    public var bridgeOfflineBanner: String? {
        guard !isDemoMode else {
            return nil
        }
        switch connectionHealth {
        case .connected, .connecting:
            return nil
        case .reconnecting(let attempt):
            return "Bridge reconnecting (attempt \(attempt))…"
        case .unreachable:
            return "Bridge offline at \(bridgeURLString)"
        case .authDenied(let code, _):
            return "Bridge auth denied (\(code))"
        case .disconnected:
            return hasBooted ? "Bridge disconnected" : nil
        }
    }

    public var openLensTabs: [ShellLensTab] {
        guard let blockId = selectedBlockId else {
            return Self.defaultLensTabs
        }
        return openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
    }

    public var activeLensTab: ShellLensTab? {
        guard let blockId = selectedBlockId else {
            return Self.defaultLensTabs.first
        }
        let tabs = openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
        if let active = activeLensTabByBlock[blockId], tabs.contains(active) {
            return active
        }
        return tabs.first
    }

    public static let defaultLensTabs: [ShellLensTab] = [
        .builtin(.lineage),
        .builtin(.changes),
        .builtin(.transcript),
    ]

    /// T3-style Shelves mode sections:
    /// - `NEEDS YOU` (`blocked` + `error`, shown only when non-empty)
    /// - `WORKING` (`working`)
    /// - `IDLE` (`done` + `idle`, collapsible)
    public var shelfSections: [CockpitShelfSection] {
        let filtered: [BlockSummary] = blocks.filter { block in
            guard backendFilter.matches(block) else {
                return false
            }
            switch sidebarFilter {
            case .all:
                return true
            case .needsYou:
                return block.state == .blocked || block.state == .error
            case .working:
                return block.state == .working
            }
        }

        let sorted = PulseSorting.sortBlocks(filtered)
        var needsYou: [BlockSummary] = []
        var working: [BlockSummary] = []
        var idle: [BlockSummary] = []

        for block in sorted {
            switch block.state {
            case .blocked, .error:
                needsYou.append(block)
            case .working:
                working.append(block)
            case .done, .idle:
                idle.append(block)
            }
        }

        var result: [CockpitShelfSection] = []
        if !needsYou.isEmpty {
            result.append(CockpitShelfSection(kind: .needsYou, blocks: needsYou))
        }
        if !working.isEmpty {
            result.append(CockpitShelfSection(kind: .working, blocks: working))
        }
        if !idle.isEmpty {
            result.append(CockpitShelfSection(kind: .idle, blocks: idle))
        }
        return result
    }

    // MARK: - Init

    public init(
        launchArgs: CockpitLaunchArgs = CockpitLaunchArgs.parse(),
        defaults: UserDefaults? = nil,
        focusCoordinator: FocusCoordinator? = nil,
        voiceCoordinator: VoiceCoordinator? = nil,
        transport: (any RexTransport)? = nil,
        terminalBackend: (any TerminalBackend)? = nil
    ) {
        let defaults =
            defaults
            ?? Self.resolveDefaults(isDemo: launchArgs.isDemo || transport?.mode == .demo)
        self.defaults = defaults
        self.focusCoordinator = focusCoordinator ?? FocusCoordinator()
        // INVARIANT #10: macOS voice coordinator starts strictly `.off` with zero network/mic.
        self.voiceCoordinator =
            voiceCoordinator
            ?? VoiceCoordinator(
                audioManager: NoOpVoiceAudioSessionController(),
                defaultDeviceId: "mac-app",
                defaultDeviceKind: "mac"
            )
        self.injectedTransport = transport
        self.injectedTerminalBackend = terminalBackend

        let savedTheme =
            defaults.string(forKey: DefaultsKey.themeID).flatMap { RexThemeID(flexible: $0) }
            ?? .charcoal
        self.themeID = launchArgs.theme ?? savedTheme

        let savedSidebar = defaults.double(forKey: DefaultsKey.sidebarWidth)
        let resolvedSidebar =
            savedSidebar > 0
            ? Self.clampSidebarWidth(CGFloat(savedSidebar))
            : Self.defaultSidebarWidth
        self.sidebarWidth = resolvedSidebar

        self.lensWidth = Self.loadLensWidth(from: defaults, sidebarWidth: resolvedSidebar)

        let savedFont = defaults.double(forKey: DefaultsKey.terminalFontSize)
        self.terminalFontSize =
            savedFont > 0
            ? SwiftTermSurface.clampFontSize(CGFloat(savedFont))
            : SwiftTermSurface.defaultFontSize

        let savedFontFamily = defaults.string(forKey: DefaultsKey.terminalFontFamily)
        self.terminalFontFamily =
            (savedFontFamily?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? savedFontFamily!
            : SwiftTermSurface.defaultFontFamily

        let startSidecar = launchArgs.sidecarMode ?? defaults.bool(forKey: DefaultsKey.sidecarMode)
        self.isSidecarMode = startSidecar
        if defaults.object(forKey: DefaultsKey.followFocusEnabled) != nil {
            self.hasExplicitFollowFocusPreference = true
            self.isFollowFocusEnabled = defaults.bool(forKey: DefaultsKey.followFocusEnabled)
        } else {
            self.hasExplicitFollowFocusPreference = false
            self.isFollowFocusEnabled = startSidecar
        }

        let savedIntent =
            defaults.string(forKey: DefaultsKey.defaultOwnershipIntent)
            .flatMap { TerminalOwnershipIntent(rawValue: $0) }
        self.defaultOwnershipIntent = savedIntent == .watch ? .watch : .request

        self.preferredEditor =
            defaults.string(forKey: DefaultsKey.preferredEditor)
            .flatMap { PreferredEditor(rawValue: $0) }
            ?? .zed

        let savedBridge = defaults.string(forKey: DefaultsKey.bridgeURL)
        let resolvedBridgeURL =
            launchArgs.bridgeURL
            ?? ((savedBridge?.isEmpty == false) ? savedBridge! : Self.defaultBridgeURL)
        self.bridgeURLString = resolvedBridgeURL

        let savedSocket = defaults.string(forKey: DefaultsKey.rexUnixSocketPath)
        let resolvedSocketPath =
            (savedSocket?.isEmpty == false) ? savedSocket! : Self.defaultRexUnixSocketPath
        self.rexUnixSocketPath = resolvedSocketPath

        self.sidebarMode =
            defaults.string(forKey: DefaultsKey.sidebarMode)
            .flatMap { SidebarViewMode(rawValue: $0) }
            ?? .shelves

        let startDemo = launchArgs.isDemo || (transport?.mode == .demo)
        self.isDemoMode = startDemo

        if let sidebarCollapsed = launchArgs.sidebarCollapsed {
            self.sidebarCollapsed = sidebarCollapsed
        }
        if let expandLens = launchArgs.expandLens {
            self.lensMode = expandLens ? .expanded(wasDocked: true) : .docked
        }
        if let openVoice = launchArgs.voiceSheetOpen {
            // UI only — NEVER auto-starts LiveKit or opens mic.
            self.isVoicePopoverPresented = openVoice
        }

        self.pendingLaunchBlockId = launchArgs.blockId
        self.pendingLaunchLens = launchArgs.lens

        if let transport {
            self.transport = transport
            if let lensProvider = transport as? any LensDataProviding {
                self.lensStore = LensStore(provider: lensProvider, defaults: defaults)
            } else {
                self.lensStore = LensStore(provider: DemoLensDataProvider(), defaults: defaults)
            }
            if let terminalBackend {
                self.terminalBackend = terminalBackend
                self.compositeBackend = terminalBackend as? CompositeTerminalBackend
                self.liveRexBackend = terminalBackend as? LiveRexTerminalBackend
                self.bridgeTerminalBackend = terminalBackend as? BridgeTerminalBackend
            } else if transport.mode == .demo {
                self.terminalBackend = DemoTerminalBackend()
                self.compositeBackend = nil
                self.liveRexBackend = nil
                self.bridgeTerminalBackend = nil
            } else {
                let wired = Self.makeLiveTerminalBackend(
                    socketPath: resolvedSocketPath,
                    transport: transport
                )
                self.terminalBackend = wired.composite
                self.compositeBackend = wired.composite
                self.liveRexBackend = wired.live
                self.bridgeTerminalBackend = wired.bridge
            }
        } else if startDemo {
            self.transport = DemoOfflineTransport()
            self.lensStore = LensStore(provider: DemoLensDataProvider(), defaults: defaults)
            self.terminalBackend = terminalBackend ?? DemoTerminalBackend()
            self.compositeBackend = nil
            self.liveRexBackend = nil
            self.bridgeTerminalBackend = nil
        } else {
            let liveTransport = BridgeTransport(
                baseURLString: resolvedBridgeURL,
                platformTag: "macos",
                clientName: "rex-cockpit"
            )
            self.transport = liveTransport
            self.lensStore = LensStore(provider: liveTransport, defaults: defaults)
            if let terminalBackend {
                self.terminalBackend = terminalBackend
                self.compositeBackend = terminalBackend as? CompositeTerminalBackend
                self.liveRexBackend = terminalBackend as? LiveRexTerminalBackend
                self.bridgeTerminalBackend = terminalBackend as? BridgeTerminalBackend
            } else {
                let wired = Self.makeLiveTerminalBackend(
                    socketPath: resolvedSocketPath,
                    transport: liveTransport
                )
                self.terminalBackend = wired.composite
                self.compositeBackend = wired.composite
                self.liveRexBackend = wired.live
                self.bridgeTerminalBackend = wired.bridge
            }
        }

        let initialFollowEnabled = self.isFollowFocusEnabled
        self.followFocusController = FollowFocusController(
            onSubscribe: { [weak self] backends in
                let target = await MainActor.run { self?.transport }
                await target?.sendSubscribeFocus(backends: backends)
            },
            onUnsubscribe: { [weak self] in
                let target = await MainActor.run { self?.transport }
                await target?.sendUnsubscribeFocus()
            },
            onSelectBlock: { [weak self] blockId in
                guard let self, self.blocks.contains(where: { $0.blockId == blockId }) else {
                    return
                }
                self.selectBlock(blockId, origin: .follow)
            }
        )
        self.followFocusController.setEnabled(initialFollowEnabled)
        if let bridge = self.bridgeTerminalBackend {
            installBridgeCallbacks(on: bridge)
        }

        // Configure endpoint metadata only — zero network/audio started.
        self.voiceCoordinator.configure(
            mode: startDemo ? .demo : .bridge,
            bridgeURL: resolvedBridgeURL
        )

        if let filter = launchArgs.base.filter {
            switch filter {
            case .needsYou: self.sidebarFilter = .needsYou
            case .working: self.sidebarFilter = .working
            default: self.sidebarFilter = .all
            }
        }
        if let route = launchArgs.base.route {
            switch route {
            case "spaces": self.sidebarMode = .spaces
            case "search":
                self.searchInitialQuery = launchArgs.base.query ?? ""
                self.isSearchPresented = true
            case "settings":
                self.isSettingsPresented = true
            case "voice":
                self.isVoicePopoverPresented = true
            default:
                break
            }
        }
    }

    // MARK: - Lifecycle

    /// Demo launches read and write `dev.nathan.rex.mac.demo` so they never leak layout, tabs, or
    /// demo block ids into the live app's domain. `-dev.nathan.rex.mac.*` launch arguments still
    /// apply: the argument domain sits in front of every suite.
    public static func resolveDefaults(isDemo: Bool) -> UserDefaults {
        guard isDemo, let suite = UserDefaults(suiteName: demoDefaultsSuiteName) else {
            return .standard
        }
        return suite
    }

    public func boot() async {
        guard !hasBooted else {
            return
        }
        hasBooted = true
        followFocusController.start()
        await startTransportConnection()
    }

    private static func makeLiveTerminalBackend(
        socketPath: String,
        transport: any RexTransport
    ) -> (
        composite: CompositeTerminalBackend,
        live: LiveRexTerminalBackend?,
        bridge: BridgeTerminalBackend
    ) {
        let bridge = BridgeTerminalBackend(transport: transport)
        let expanded = (socketPath as NSString).expandingTildeInPath
        let live: LiveRexTerminalBackend?
        if !expanded.isEmpty, FileManager.default.fileExists(atPath: expanded) {
            live = LiveRexTerminalBackend(unixPath: expanded)
        } else {
            live = nil
        }
        let composite = CompositeTerminalBackend(liveRexBackend: live, bridgeBackend: bridge)
        return (composite, live, bridge)
    }

    private func installBridgeCallbacks(on bridge: BridgeTerminalBackend) {
        Task {
            await bridge.setCallbacks(
                onHistoryStateChanged: { [weak self] blockId, hasMore, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.hasMoreHistoryByBlock[blockId] != hasMore {
                            self.hasMoreHistoryByBlock[blockId] = hasMore
                        }
                    }
                },
                onStreamError: { [weak self] _, message in
                    Task { @MainActor [weak self] in
                        self?.showToast("Terminal stream error: \(message)", isError: true)
                    }
                }
            )
        }
    }

    private func shutdownActiveBackends() async {
        if let composite = compositeBackend {
            await composite.shutdown()
            compositeBackend = nil
            liveRexBackend = nil
            bridgeTerminalBackend = nil
            return
        }
        if let bridge = bridgeTerminalBackend {
            await bridge.shutdown()
            bridgeTerminalBackend = nil
        }
        if let live = liveRexBackend {
            await live.shutdown()
            liveRexBackend = nil
        }
    }

    public func shutdown() async {
        eventLoopTask?.cancel()
        eventLoopTask = nil
        toastTask?.cancel()
        toastTask = nil
        upsertFlushTask?.cancel()
        upsertFlushTask = nil
        pendingBlockUpserts.removeAll()
        followFocusController.stop()
        await stopAllWarmControllersAndDrain()
        await shutdownActiveBackends()
        await transport.disconnect()
    }

    public func reconnectBridge() {
        guard !isDemoMode else {
            return
        }
        let target = transport
        Task { @MainActor in
            await target.disconnect()
            await target.connect()
        }
    }

    public func applyBridgeURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        bridgeURLString = trimmed
        if !isDemoMode {
            switchToLiveMode()
        } else {
            voiceCoordinator.configure(mode: .demo, bridgeURL: trimmed)
        }
    }

    public func switchToDemoMode() {
        guard !isDemoMode || !hasBooted else {
            return
        }
        Task { @MainActor in
            eventLoopTask?.cancel()
            upsertFlushTask?.cancel()
            pendingBlockUpserts.removeAll()
            hasMoreHistoryByBlock.removeAll()
            await stopAllWarmControllersAndDrain()
            await shutdownActiveBackends()
            await transport.disconnect()
            lineageByBlockId.removeAll()

            isDemoMode = true
            transport = DemoOfflineTransport()
            lensStore.setProvider(DemoLensDataProvider())
            terminalBackend = DemoTerminalBackend()
            followFocusController.resetSequence()
            voiceCoordinator.configure(mode: .demo, bridgeURL: bridgeURLString)
            selectedBlockId = nil
            hasBooted = true
            await startTransportConnection()
            showToast("Switched to Demo workspace")
        }
    }

    public func switchToLiveMode() {
        Task { @MainActor in
            eventLoopTask?.cancel()
            upsertFlushTask?.cancel()
            pendingBlockUpserts.removeAll()
            hasMoreHistoryByBlock.removeAll()
            await stopAllWarmControllersAndDrain()
            await shutdownActiveBackends()
            await transport.disconnect()
            lineageByBlockId.removeAll()

            isDemoMode = false
            let liveTransport = BridgeTransport(
                baseURLString: bridgeURLString,
                platformTag: "macos",
                clientName: "rex-cockpit"
            )
            transport = liveTransport
            lensStore.setProvider(liveTransport)
            let wired = Self.makeLiveTerminalBackend(
                socketPath: rexUnixSocketPath,
                transport: liveTransport
            )
            terminalBackend = wired.composite
            compositeBackend = wired.composite
            liveRexBackend = wired.live
            bridgeTerminalBackend = wired.bridge
            installBridgeCallbacks(on: wired.bridge)
            followFocusController.resetSequence()
            voiceCoordinator.configure(mode: .bridge, bridgeURL: bridgeURLString)
            selectedBlockId = nil
            hasBooted = true
            await startTransportConnection()
            followFocusController.resendSubscriptionIfNeeded()
        }
    }

    // MARK: - Selection & Warm LRU (ZERO `/focus-mac`, ZERO resize on browse)

    /// Selects a block locally inside `RexMac`.
    /// Never calls `/focus-mac` — desktop focus is touched ONLY via `showInRexApp`.
    /// Selections arriving with `origin == .follow` never mutate ownership intent or steal focus.
    public func selectBlock(_ blockId: String, origin: SelectionOrigin = .user) {
        guard let block = blocks.first(where: { $0.blockId == blockId }) else {
            return
        }

        // Leaving a pane releases it (`.watch` via reconcile). A one-off "Fit here" take does not
        // follow the user back: re-selecting the pane requests, it never silently preempts.
        if origin != .follow, let previousId = selectedBlockId, previousId != blockId {
            dropExplicitTake(for: previousId)
        }

        selectedBlockId = blockId
        ensureLensTabsInitialized(for: blockId)
        if !isSidecarMode && !isEnteringSidecar {
            let controller = ensureWarmController(for: block)
            if origin != .follow {
                focusCoordinator.registerHomeResponder(controller.surface.platformView)
            }
            if origin != .follow {
                reconcilePaneIntents()
            }
        }

        if let pendingLens = pendingLaunchLens {
            pendingLaunchLens = nil
            openLens(pendingLens)
        }
    }

    public func block(for blockId: String) -> BlockSummary? {
        blocks.first { $0.blockId == blockId }
    }

    public func cycleAttentionPane() {
        let targets = PulseSorting.attentionTargets(in: blocks)
        guard !targets.isEmpty else {
            showToast("All panes clear — none need attention")
            return
        }
        let target = targets[attentionCycleIndex % targets.count]
        attentionCycleIndex += 1
        selectBlock(target.blockId)
        focusCoordinator.returnFocusHome(reason: "attention-cycle")
    }

    // MARK: - Terminal Controls

    public func handleTerminalCapacityChanged(_ capacity: TerminalGrid, for blockId: String) {
        guard !isSidecarMode, !isEnteringSidecar else {
            return
        }
        lastKnownTerminalCapacity = capacity
        warmControllers[blockId]?.noteContainerCapacity(capacity)
    }

    public func loadEarlierHistory(for blockId: String) {
        guard let bridge = bridgeTerminalBackend else {
            return
        }
        Task {
            await bridge.loadEarlierHistory(for: blockId)
        }
    }

    public func setOwnershipIntent(_ intent: TerminalOwnershipIntent, for blockId: String) {
        userIntentByBlock[blockId] = intent
        reconcilePaneIntents()
    }

    /// Explicit "Fit here": takes the PTY for the selected, visible pane. Always re-sent, even
    /// when the pane already holds `.take` and was preempted since.
    public func fitHere(blockId: String) {
        userIntentByBlock[blockId] = .take
        guard blockId == selectedBlockId, isWindowVisible else {
            reconcilePaneIntents()
            return
        }
        warmControllers[blockId]?.fitHere()
    }

    /// The intent the user chose for a pane (falls back to the Settings default).
    public func userIntent(for blockId: String) -> TerminalOwnershipIntent {
        userIntentByBlock[blockId] ?? defaultOwnershipIntent
    }

    /// Wire intent for a pane: a claim (and therefore any `terminal.resize`) may exist only for
    /// the selected pane of a visible window. Warm LRU streams and hidden windows watch.
    public func effectiveIntent(for blockId: String) -> TerminalOwnershipIntent {
        guard !isSidecarMode, !isEnteringSidecar, blockId == selectedBlockId, isWindowVisible
        else {
            return .watch
        }
        return userIntent(for: blockId)
    }

    /// Applies `effectiveIntent` to every warm stream. Called on selection, window visibility,
    /// and LRU changes. Never called on resign-key: clicking between two side-by-side windows
    /// must not resize the PTY.
    public func reconcilePaneIntents() {
        for (blockId, controller) in warmControllers {
            let effective = effectiveIntent(for: blockId)
            if controller.intent != effective {
                controller.setIntent(effective)
            }
        }
    }

    /// Window occlusion / miniaturize / Space changes. Becoming visible applies immediately;
    /// becoming hidden releases claims only after `windowHiddenReleaseDelay`, and a return
    /// within that window cancels the release.
    public func setWindowVisible(_ visible: Bool) {
        if visible {
            windowHiddenTask?.cancel()
            windowHiddenTask = nil
            guard !isWindowVisible else {
                return
            }
            isWindowVisible = true
            followFocusController.setWindowVisible(true)
            reconcilePaneIntents()
            return
        }

        guard isWindowVisible, windowHiddenTask == nil else {
            return
        }
        windowHiddenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.windowHiddenReleaseDelay)
            guard let self, !Task.isCancelled else {
                return
            }
            self.windowHiddenTask = nil
            if self.liveWindowVisibilityProbe?() == true {
                return
            }
            self.applyWindowHidden()
        }
    }

    /// Test seam: applies a hidden window immediately, skipping the debounce.
    func applyWindowHidden() {
        isWindowVisible = false
        followFocusController.setWindowVisible(false)
        if let selectedBlockId {
            dropExplicitTake(for: selectedBlockId)
        }
        reconcilePaneIntents()
    }

    private func dropExplicitTake(for blockId: String) {
        if userIntentByBlock[blockId] == .take {
            userIntentByBlock[blockId] = nil
        }
    }

    public func resyncActiveTerminal() {
        activeTerminalController?.requestResync()
        showToast("Resyncing terminal screen…")
    }

    public func zoomInTerminal() {
        terminalFontSize = SwiftTermSurface.clampFontSize(terminalFontSize + 1)
    }

    public func zoomOutTerminal() {
        terminalFontSize = SwiftTermSurface.clampFontSize(terminalFontSize - 1)
    }

    public func resetTerminalZoom() {
        terminalFontSize = SwiftTermSurface.defaultFontSize
    }

    public func jumpToPTY(blockId: String) {
        if blocks.contains(where: { $0.blockId == blockId }) {
            selectBlock(blockId)
        }
        if isLensExpanded {
            isLensExpanded = false
        }
        activeTerminalController?.scrollToBottom()
        focusCoordinator.returnFocusHome(reason: "jump-to-pty")
    }

    // MARK: - Split & Overlay Layout (Invariant O3)

    public func toggleSidecarMode() {
        let target = !(isSidecarMode || isEnteringSidecar)
        Task { @MainActor [weak self] in
            await self?.setSidecarMode(target)
        }
    }

    public func toggleFollowFocus() {
        isFollowFocusEnabled.toggle()
    }

    /// Strict Sidecar Mode transition (Mythos §4):
    /// - Enter: release active takes -> stop & drain all warm terminal sessions -> unmount
    ///   terminal view hierarchy -> save cockpit width and shrink window min width to 360 pt.
    /// - Exit: restore window frame & raise min width to 760 pt -> mount terminal view -> reopen
    ///   the selection without resuming any prior `.take`.
    public func setSidecarMode(_ enabled: Bool) async {
        sidecarTransitionGeneration &+= 1
        let generation = sidecarTransitionGeneration

        if enabled {
            guard !isSidecarMode else {
                return
            }
            isEnteringSidecar = true

            // Step 1: release any active explicit `.take` claims before touching streams or bounds.
            for (blockId, intent) in userIntentByBlock where intent == .take {
                userIntentByBlock[blockId] = nil
            }
            for controller in warmControllers.values where controller.intent != .watch {
                controller.setIntent(.watch)
            }
            for controller in warmControllers.values {
                await controller.drainPendingRPCs()
            }
            guard generation == sidecarTransitionGeneration else {
                return
            }

            // Step 2: stop & close active + all warm LRU sessions across both terminal backends.
            await stopAllWarmControllersAndDrain()
            hasMoreHistoryByBlock.removeAll()
            guard generation == sidecarTransitionGeneration else {
                return
            }

            // Step 3: record prior cockpit width & unmount terminal NSViews.
            if layoutWindowWidth >= CockpitLayout.windowMinWidth {
                savedCockpitWindowWidth = layoutWindowWidth
            }
            isSidecarMode = true
            isEnteringSidecar = false
            defaults.set(true, forKey: DefaultsKey.sidecarMode)
            if !hasExplicitFollowFocusPreference {
                suppressFollowFocusPersistence = true
                isFollowFocusEnabled = true
                suppressFollowFocusPersistence = false
            }

            // Step 4: lower window.minSize to 360 pt and resize the window after unmount.
            onRequestWindowSidecarTransition?(true, nil)
            return
        }

        isEnteringSidecar = false
        guard isSidecarMode else {
            return
        }

        // Step 1: restore saved frame and raise window.minSize back to 760 pt before remounting.
        let restoreWidth = CockpitLayout.restoredCockpitWidth(savedWidth: savedCockpitWindowWidth)
        onRequestWindowSidecarTransition?(false, restoreWidth)

        // Step 2: flip mode so the center terminal view mounts again.
        isSidecarMode = false
        defaults.set(false, forKey: DefaultsKey.sidecarMode)
        if !hasExplicitFollowFocusPreference {
            suppressFollowFocusPersistence = true
            isFollowFocusEnabled = false
            suppressFollowFocusPersistence = false
        }

        // Step 3: reopen selected pane without implicitly resuming `.take`.
        if let selectedBlockId {
            dropExplicitTake(for: selectedBlockId)
        }
        if let block = selectedBlock {
            let controller = ensureWarmController(for: block)
            focusCoordinator.registerHomeResponder(controller.surface.platformView)
            reconcilePaneIntents()
        }
    }

    public func toggleSidebar() {
        sidebarCollapsed.toggle()
        focusCoordinator.returnFocusHome(reason: "toggle-sidebar")
    }

    public func toggleLensCollapsed() {
        // A dock squeezed out by a narrow window shows as the overlay instead of vanishing.
        if lensMode == .docked, layout.isLensAutoHidden {
            lensMode = .expanded(wasDocked: true)
        } else if lensMode == .collapsed {
            lensMode = .docked
        } else {
            lensMode = .collapsed
        }
        focusCoordinator.returnFocusHome(reason: "toggle-lens")
    }

    /// Toggles full-width Lens Rack overlay (`Cmd+E` / `⤢`).
    /// Does NOT unmount the terminal or change its frame (O3).
    public func toggleLensExpanded() {
        switch lensMode {
        case .collapsed:
            lensMode = .expanded(wasDocked: false)
        case .docked:
            lensMode = .expanded(wasDocked: true)
        case .expanded(let wasDocked):
            lensMode = wasDocked ? .docked : .collapsed
        }
        if !isLensExpanded {
            focusCoordinator.returnFocusHome(reason: "restore-lens-split")
        }
    }

    public func resetSidebarWidth() {
        sidebarWidth = Self.defaultSidebarWidth
    }

    public func resetLensWidth() {
        lensWidth = CockpitLayout.defaultLensWidth
    }

    // Divider drags apply cumulative translation to the width captured at drag start, so the
    // handle stays under the pointer even after a clamp.

    public func beginSidebarDrag() {
        dragStartWidth = sidebarWidth
        isSplitDragging = true
    }

    public func updateSidebarDrag(translation: CGFloat) {
        let start = dragStartWidth ?? sidebarWidth
        sidebarWidth = Self.clampSidebarWidth(start + translation)
    }

    /// `effectiveWidth` is the lens width on screen at drag start (it may be below the
    /// preference when the window is narrow).
    public func beginLensDrag(effectiveWidth: CGFloat) {
        dragStartWidth = effectiveWidth
        isSplitDragging = true
    }

    /// The lens sits right of its divider, so dragging right shrinks it.
    public func updateLensDrag(translation: CGFloat, maxWidth: CGFloat) {
        let start = dragStartWidth ?? lensWidth
        let proposed = (start - translation).rounded()
        lensWidth = min(
            max(CockpitLayout.lensMinWidth, maxWidth), max(CockpitLayout.lensMinWidth, proposed))
    }

    public func endSplitDrag() {
        dragStartWidth = nil
        isSplitDragging = false
    }

    public static func clampSidebarWidth(_ width: CGFloat) -> CGFloat {
        CockpitLayout.clampSidebar(width)
    }

    public static func clampLensWidth(_ width: CGFloat) -> CGFloat {
        min(4_000, max(CockpitLayout.lensMinWidth, width.rounded()))
    }

    private static func loadLensWidth(from defaults: UserDefaults, sidebarWidth: CGFloat)
        -> CGFloat
    {
        let saved = defaults.double(forKey: DefaultsKey.lensWidth)
        if saved > 0 {
            return clampLensWidth(CGFloat(saved))
        }
        let legacyRatio = defaults.double(forKey: DefaultsKey.legacyRightSplitRatio)
        guard legacyRatio > 0 else {
            return CockpitLayout.defaultLensWidth
        }
        let migrated = clampLensWidth(
            CockpitLayout.migratedLensWidth(
                fromRatio: CGFloat(legacyRatio), sidebarWidth: sidebarWidth))
        defaults.set(Double(migrated), forKey: DefaultsKey.lensWidth)
        defaults.removeObject(forKey: DefaultsKey.legacyRightSplitRatio)
        return migrated
    }

    // MARK: - Shell Lens Rack Tab Seam

    private static func mapToBuiltinLensKind(_ kind: ShellLensKind) -> BuiltinLensKind {
        switch kind {
        case .changes: .changes
        case .lineage: .lineage
        case .transcript: .transcript
        case .commands: .commands
        case .bosun: .bosun
        }
    }

    public func openLens(_ kind: ShellLensKind) {
        revealLensForTabAction()
        guard let blockId = selectedBlockId else {
            return
        }
        let tab = ShellLensTab.builtin(kind)
        var tabs = openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
        if !tabs.contains(tab) {
            tabs.append(tab)
            openLensTabsByBlock[blockId] = tabs
        }
        activeLensTabByBlock[blockId] = tab
        lensStore.openBuiltin(Self.mapToBuiltinLensKind(kind), for: blockId)
    }

    public func openLineageEpoch(_ epoch: LineageEpoch) {
        revealLensForTabAction()
        guard let blockId = selectedBlockId else {
            return
        }
        let title = (epoch.title?.isEmpty == false) ? epoch.title! : epoch.sessionId
        let tab = ShellLensTab.epoch(epochId: epoch.epochId, title: title, source: epoch.source)
        var tabs = openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
        if !tabs.contains(tab) {
            tabs.append(tab)
            openLensTabsByBlock[blockId] = tabs
        }
        activeLensTabByBlock[blockId] = tab
        lensStore.openBuiltin(.lineage, for: blockId)
    }

    public func selectLensTab(_ tab: ShellLensTab) {
        guard let blockId = selectedBlockId else {
            return
        }
        activeLensTabByBlock[blockId] = tab
        if case .builtin(let kind) = tab {
            lensStore.openBuiltin(Self.mapToBuiltinLensKind(kind), for: blockId)
        }
    }

    public func selectLensTab(oneBasedIndex: Int) {
        guard oneBasedIndex >= 1, let blockId = selectedBlockId else {
            return
        }
        let realTabs = lensStore.tabs(for: blockId)
        if oneBasedIndex <= realTabs.count {
            lensCollapsed = false
            lensStore.selectTab(at: oneBasedIndex - 1, for: blockId)
        }
        let tabs = openLensTabs
        if oneBasedIndex <= tabs.count {
            lensCollapsed = false
            activeLensTabByBlock[blockId] = tabs[oneBasedIndex - 1]
        }
    }

    public func closeLensTab(_ tab: ShellLensTab) {
        guard let blockId = selectedBlockId else {
            return
        }
        var tabs = openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
        guard let idx = tabs.firstIndex(of: tab) else {
            return
        }
        tabs.remove(at: idx)
        openLensTabsByBlock[blockId] = tabs

        if activeLensTabByBlock[blockId] == tab {
            if tabs.isEmpty {
                activeLensTabByBlock[blockId] = nil
            } else {
                let nextIdx = min(idx, tabs.count - 1)
                activeLensTabByBlock[blockId] = tabs[nextIdx]
            }
        }
        if case .builtin(let kind) = tab {
            lensStore.closeTab(.builtin(Self.mapToBuiltinLensKind(kind)), for: blockId)
        }
        focusCoordinator.returnFocusHome(reason: "close-lens-tab")
    }

    private func revealLensForTabAction() {
        if lensMode == .collapsed {
            lensMode = .docked
        }
        if lensMode == .docked, layout.isLensAutoHidden {
            lensMode = .expanded(wasDocked: true)
        }
    }

    public func closeActiveLensTab() {
        guard isLensShown, let blockId = selectedBlockId else {
            return
        }
        lensStore.closeActiveTab(for: blockId)
        if let active = activeLensTab {
            var tabs = openLensTabsByBlock[blockId] ?? Self.defaultLensTabs
            if let idx = tabs.firstIndex(of: active) {
                tabs.remove(at: idx)
                openLensTabsByBlock[blockId] = tabs
                activeLensTabByBlock[blockId] =
                    tabs.isEmpty ? nil : tabs[min(idx, tabs.count - 1)]
            }
        }
        focusCoordinator.returnFocusHome(reason: "close-lens-tab")
    }

    // MARK: - Lineage Preview Loading

    public func lineage(for blockId: String) -> LineageResponse? {
        lensStore.lineageByBlock[blockId] ?? lineageByBlockId[blockId]
    }

    public func ensureLineageLoaded(for blockId: String) {
        if lensStore.lineageByBlock[blockId] != nil || lineageByBlockId[blockId] != nil {
            return
        }
        refreshLineage(for: blockId)
    }

    public func refreshLineage(for blockId: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.lensStore.loadLineage(blockId: blockId, force: true)
            if let loaded = self.lensStore.lineageByBlock[blockId] {
                self.lineageByBlockId[blockId] = loaded
            } else if self.isDemoMode {
                self.lineageByBlockId[blockId] = self.makeDemoLineage(for: blockId)
            }
        }
    }

    // MARK: - Modals & Focus

    public func presentQuickJump() {
        _ = focusCoordinator.mintTokenFromCurrentEvent(target: .quickJump)
        isQuickJumpPresented = true
    }

    public func dismissQuickJump() {
        isQuickJumpPresented = false
        focusCoordinator.returnFocusHome(reason: "dismiss-quick-jump")
    }

    public func presentSearch(query: String = "", scope: SearchScope = .all) {
        _ = focusCoordinator.mintTokenFromCurrentEvent(target: .search)
        searchInitialQuery = query
        searchInitialScope = scope
        isSearchPresented = true
    }

    public func dismissSearch() {
        isSearchPresented = false
        focusCoordinator.returnFocusHome(reason: "dismiss-search")
    }

    public func presentNewSessionSheet() {
        _ = focusCoordinator.mintTokenFromCurrentEvent(target: .sheet)
        isNewSessionPresented = true
    }

    public func dismissNewSessionSheet() {
        isNewSessionPresented = false
        focusCoordinator.returnFocusHome(reason: "dismiss-new-session")
    }

    public func presentSettings() {
        _ = focusCoordinator.mintTokenFromCurrentEvent(target: .sheet)
        isSettingsPresented = true
    }

    public func dismissSettings() {
        isSettingsPresented = false
        focusCoordinator.returnFocusHome(reason: "dismiss-settings")
    }

    public func requestRenameBlock(_ block: BlockSummary) {
        _ = focusCoordinator.mintTokenFromCurrentEvent(target: .sheet)
        renamingBlock = block
    }

    public func requestCloseBlock(_ block: BlockSummary) {
        let isActiveWork = block.state == .working || block.state == .blocked
        pendingDestructiveAction = .closeBlock(
            blockId: block.blockId,
            title: block.title,
            isActiveWork: isActiveWork
        )
    }

    public func requestDestroySession(_ session: SessionGroup) {
        let paneIds = Set(session.windows.flatMap { $0.panes.map(\.blockId) })
        let hasActiveWork = blocks.contains {
            paneIds.contains($0.blockId) && ($0.state == .working || $0.state == .blocked)
        }
        pendingDestructiveAction = .destroySession(
            sessionId: session.sessionId,
            label: session.label,
            paneCount: paneIds.count,
            hasActiveWork: hasActiveWork
        )
    }

    // MARK: - Bridge Actions & Mutations

    public func showInRexApp(blockId: String) {
        focusOnMacCallCount += 1
        let isHerdr = block(for: blockId)?.isHerdr == true
        let target = transport
        Task { @MainActor [weak self] in
            do {
                _ = try await target.focusOnMac(blockId: blockId)
                self?.showToast(isHerdr ? "Focused pane in Herdr" : "Focused pane in Rex.app")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func togglePin(blockId: String) {
        guard let block = block(for: blockId) else {
            return
        }
        let next = !block.pinned
        let target = transport
        Task { @MainActor [weak self] in
            do {
                let resp = try await target.updateBlockMeta(
                    blockId: blockId,
                    pinned: next,
                    muted: nil,
                    unread: nil
                )
                self?.applyMetaUpdate(blockId: blockId, meta: resp.meta)
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func toggleMute(blockId: String) {
        guard let block = block(for: blockId) else {
            return
        }
        let next = !block.muted
        let target = transport
        Task { @MainActor [weak self] in
            do {
                let resp = try await target.updateBlockMeta(
                    blockId: blockId,
                    pinned: nil,
                    muted: next,
                    unread: nil
                )
                self?.applyMetaUpdate(blockId: blockId, meta: resp.meta)
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func createSession(
        label: String?,
        cwd: String?,
        preset: AgentKind,
        backend: String? = nil,
        machine: String? = nil
    ) async throws {
        let cleanedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedBackend = backend?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedMachine = machine?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resp = try await transport.createSession(
            label: (cleanedLabel?.isEmpty == false) ? cleanedLabel : nil,
            cwd: (cleanedCwd?.isEmpty == false) ? cleanedCwd : nil,
            preset: preset,
            backend: (cleanedBackend?.isEmpty == false) ? cleanedBackend : nil,
            machine: (cleanedMachine?.isEmpty == false) ? cleanedMachine : nil
        )
        if let fresh = try? await transport.fetchState() {
            applySnapshot(fresh)
        }
        selectBlock(resp.blockId)
        if !isSidecarMode {
            focusCoordinator.returnFocusHome(reason: "create-session")
        }
        showToast("Created \(preset.displayName) session")
    }

    public func createWindow(in session: SessionGroup, preset: AgentKind = .shell) {
        let target = transport
        Task { @MainActor [weak self] in
            do {
                let resp = try await target.createWindow(
                    sessionId: session.sessionId,
                    label: nil,
                    cwd: nil,
                    preset: preset
                )
                if let fresh = try? await target.fetchState() {
                    self?.applySnapshot(fresh)
                }
                self?.selectBlock(resp.blockId)
                self?.showToast("Opened window in \(session.label)")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func splitBlock(_ blockId: String, direction: String, preset: AgentKind = .shell) {
        let cwd = block(for: blockId)?.cwd
        let target = transport
        Task { @MainActor [weak self] in
            do {
                let resp = try await target.splitBlock(
                    blockId: blockId,
                    direction: direction,
                    cwd: cwd,
                    preset: preset
                )
                if let fresh = try? await target.fetchState() {
                    self?.applySnapshot(fresh)
                }
                self?.selectBlock(resp.blockId)
                self?.focusCoordinator.returnFocusHome(reason: "split-block")
                self?.showToast("Split pane \(direction)")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func renameBlock(_ blockId: String, to newLabel: String) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }

        if let idx = blocks.firstIndex(where: { $0.blockId == blockId }) {
            blocks[idx].title = trimmed
        }

        if isDemoMode {
            showToast("Renamed pane to \(trimmed)")
            return
        }

        let baseURL = TransportURLHelper.normalizedBaseURL(bridgeURLString)
        let encoded = TransportURLHelper.encodePathSegment(blockId)
        guard let url = URL(string: "\(baseURL.absoluteString)/api/blocks/\(encoded)/rename") else {
            return
        }
        Task { @MainActor [weak self] in
            do {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONEncoder().encode(["label": trimmed])
                let (_, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    self?.showToast("Rename failed (HTTP \(http.statusCode))", isError: true)
                    return
                }
                self?.showToast("Renamed pane to \(trimmed)")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func confirmPendingDestructiveAction() {
        guard let action = pendingDestructiveAction else {
            return
        }
        pendingDestructiveAction = nil

        switch action {
        case .closeBlock(let blockId, let title, _):
            lastClosedBlockBackup = block(for: blockId)
            let target = transport
            Task { @MainActor [weak self] in
                do {
                    _ = try await target.closeBlock(blockId: blockId, confirmed: true)
                    self?.removeWarmController(for: blockId)
                    if let fresh = try? await target.fetchState() {
                        self?.applySnapshot(fresh)
                    }
                    self?.showToast("Closed \(title) — ⌘⇧T to undo")
                } catch {
                    self?.showToast(error.localizedDescription, isError: true)
                }
            }

        case .destroySession(let sessionId, let label, _, _):
            if isDemoMode {
                let ids = blocks.filter { $0.sessionId == sessionId }.map(\.blockId)
                for id in ids {
                    removeWarmController(for: id)
                }
                blocks.removeAll { $0.sessionId == sessionId }
                sessions.removeAll { $0.sessionId == sessionId }
                recomputeCounts()
                ensureValidSelection()
                showToast("Destroyed session \(label) (Demo)")
                return
            }

            let baseURL = TransportURLHelper.normalizedBaseURL(bridgeURLString)
            let encoded = TransportURLHelper.encodePathSegment(sessionId)
            guard let url = URL(string: "\(baseURL.absoluteString)/api/sessions/\(encoded)/destroy")
            else {
                return
            }
            let target = transport
            Task { @MainActor [weak self] in
                do {
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = Data(#"{"confirmed":true,"undoableForSecs":30}"#.utf8)
                    let (_, response) = try await URLSession.shared.data(for: req)
                    if let http = response as? HTTPURLResponse,
                        !(200...299).contains(http.statusCode)
                    {
                        self?.showToast("Destroy failed (HTTP \(http.statusCode))", isError: true)
                        return
                    }
                    if let fresh = try? await target.fetchState() {
                        self?.applySnapshot(fresh)
                    }
                    self?.showToast("Destroyed session \(label) — ⌘⇧T to undo")
                } catch {
                    self?.showToast(error.localizedDescription, isError: true)
                }
            }
        }
        focusCoordinator.returnFocusHome(reason: "confirm-destructive")
    }

    public func undoClose() {
        if isDemoMode {
            if let restored = lastClosedBlockBackup {
                lastClosedBlockBackup = nil
                if !blocks.contains(where: { $0.blockId == restored.blockId }) {
                    blocks.append(restored)
                    blocks = PulseSorting.sortBlocks(blocks)
                    recomputeCounts()
                }
                selectBlock(restored.blockId)
                showToast("Restored \(restored.title)")
            } else {
                showToast("Nothing to undo")
            }
            return
        }

        let baseURL = TransportURLHelper.normalizedBaseURL(bridgeURLString)
        guard let url = URL(string: "\(baseURL.absoluteString)/api/undo-close") else {
            return
        }
        let target = transport
        Task { @MainActor [weak self] in
            do {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = Data("{}".utf8)
                let (_, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 409 {
                        self?.showToast("Nothing to undo")
                        return
                    }
                    if !(200...299).contains(http.statusCode) {
                        self?.showToast("Undo failed (HTTP \(http.statusCode))", isError: true)
                        return
                    }
                }
                if let fresh = try? await target.fetchState() {
                    self?.applySnapshot(fresh)
                }
                self?.showToast("Restored closed pane")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func answerPrompt(
        blockId: String,
        prompt: PromptCard,
        option: PromptOption,
        confirmed: Bool
    ) {
        submittingPromptBlockId = blockId
        let request = PromptAnswerRequest(
            promptId: prompt.promptId,
            optionId: option.optionId,
            fingerprint: prompt.fingerprint,
            confirmed: confirmed,
            customText: nil,
            idempotencyKey: "mac-\(UUID().uuidString.lowercased())"
        )
        let target = transport
        Task { @MainActor [weak self] in
            defer {
                if self?.submittingPromptBlockId == blockId {
                    self?.submittingPromptBlockId = nil
                }
            }
            do {
                _ = try await target.answerPrompt(blockId: blockId, request: request)
                self?.showToast("Sent: \(option.shortLabel)")
            } catch {
                self?.showToast(error.localizedDescription, isError: true)
            }
        }
    }

    public func search(query: String, scope: SearchScope, limit: Int = 40) async throws
        -> SearchResponse
    {
        try await transport.search(query: query, scope: scope, limit: limit)
    }

    public func openExternalURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Deep Links (`rexapp://`)

    public func handleDeepLink(_ url: URL) {
        guard let action = DeepLinkRouter.parse(url) else {
            return
        }
        switch action {
        case .pulse(let filter, _, _):
            sidebarMode = .shelves
            if let filter {
                switch filter {
                case .needsYou: sidebarFilter = .needsYou
                case .working: sidebarFilter = .working
                default: sidebarFilter = .all
                }
            }

        case .spaces:
            sidebarMode = .spaces

        case .session(let blockId, let tab):
            if blocks.contains(where: { $0.blockId == blockId }) {
                selectBlock(blockId)
            } else {
                pendingLaunchBlockId = blockId
            }
            if let tab {
                switch tab {
                case .stream: openLens(.transcript)
                case .inspect: openLens(.commands)
                case .terminal:
                    isLensExpanded = false
                    focusCoordinator.returnFocusHome(reason: "deeplink-terminal")
                }
            }

        case .search(let query, let scope):
            presentSearch(query: query, scope: scope)

        case .voice(_, let blockId):
            // INVARIANT #10: Display popover UI ONLY — never auto-start LiveKit or mic!
            if let blockId, blocks.contains(where: { $0.blockId == blockId }) {
                selectBlock(blockId)
            }
            isVoicePopoverPresented = true

        case .settings:
            presentSettings()

        case .theme(let id, _):
            themeID = id

        case .demo(let bridgeURL):
            if let bridgeURL, !bridgeURL.isEmpty {
                bridgeURLString = bridgeURL
            }
            switchToDemoMode()
        }
    }

    // MARK: - Toast

    public func showToast(_ text: String, isError: Bool = false) {
        toastTask?.cancel()
        toast = ToastMessage(text: text, isError: isError)
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            if !Task.isCancelled {
                self?.toast = nil
            }
        }
    }

    // MARK: - Internal Transport Event Loop

    private func startTransportConnection() async {
        eventLoopTask?.cancel()
        let activeTransport = transport
        let stream = activeTransport.events

        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else {
                    break
                }
                self.handleTransportEvent(event)
            }
        }

        await activeTransport.connect()
    }

    private func handleTransportEvent(_ event: RexTransportEvent) {
        switch event {
        case .connectionChanged(let health):
            // Dual-path isolation: bridge health transitions never close active terminal streams.
            clockDate = Date()
            connectionHealth = health
            // Invoke synchronously under the backend's lock so disconnect never races past a
            // subsequent reconnect's `terminal_ready`.
            bridgeTerminalBackend?.handleConnectionChanged(health)
            if case .connected = health {
                followFocusController.resetSequence()
            }

        case .snapshot(let snap):
            clockDate = Date()
            discardPendingBlockUpserts()
            applySnapshot(snap)

        case .blockUpsert(let revision, let block, let nextAttention, let nextCounts):
            enqueueBlockUpsert(
                revision: revision,
                block: block,
                attentionCount: nextAttention,
                counts: nextCounts
            )

        case .blockRemoved(let revision, let blockId, _, _, let nextAttention, let nextCounts):
            clockDate = Date()
            flushPendingBlockUpserts()
            snapshot?.revision = revision
            attentionCount = nextAttention
            counts = nextCounts
            blocks.removeAll { $0.blockId == blockId }
            hasMoreHistoryByBlock.removeValue(forKey: blockId)
            removeWarmController(for: blockId)
            if selectedBlockId == blockId {
                ensureValidSelection()
            }

        case .sessionsChanged(let revision, let nextSessions):
            clockDate = Date()
            snapshot?.revision = revision
            sessions = nextSessions

        case .metaUpdated(let revision, let blockId, let meta):
            clockDate = Date()
            flushPendingBlockUpserts()
            snapshot?.revision = revision
            applyMetaUpdate(blockId: blockId, meta: meta)

        case .voicePlace(let place):
            voiceCoordinator.applyPlaceUpdate(place)

        case .voiceCaption(let caption):
            voiceCoordinator.appendCaption(caption)

        case .voiceWarning(let warning):
            voiceCoordinator.appendWarning(warning)

        case .terminalReady, .terminalData, .terminalMeta, .terminalClosed:
            bridgeTerminalBackend?.forwardBridgeEvent(event)

        case .terminalError(_, _, let message):
            bridgeTerminalBackend?.forwardBridgeEvent(event)
            showToast("Terminal stream error: \(message)", isError: true)

        case .focusChanged(let focus):
            snapshot?.activeFocus = focus
            followFocusController.handleFocusChanged(focus)

        case .protocolError(_, let message):
            showToast(message, isError: true)

        case .transcriptAppend(let blockId, let turns):
            lensStore.appendLiveTurns(blockId: blockId, turns: turns)

        case .transcriptUpdate(let blockId, let turn):
            lensStore.updateLiveTurn(blockId: blockId, turn: turn)
        }
    }

    private func enqueueBlockUpsert(
        revision: UInt64,
        block: BlockSummary,
        attentionCount nextAttention: Int,
        counts nextCounts: StateCounts
    ) {
        let current =
            pendingBlockUpserts[block.blockId]
            ?? blocks.first(where: { $0.blockId == block.blockId })
        if current == block,
            (pendingUpsertAttention ?? attentionCount) == nextAttention,
            (pendingUpsertCounts ?? counts) == nextCounts
        {
            return
        }
        pendingBlockUpserts[block.blockId] = block
        pendingUpsertRevision = revision
        pendingUpsertAttention = nextAttention
        pendingUpsertCounts = nextCounts

        guard upsertFlushTask == nil else {
            return
        }
        upsertFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else {
                return
            }
            self.flushPendingBlockUpserts()
        }
    }

    func flushPendingBlockUpserts() {
        upsertFlushTask?.cancel()
        upsertFlushTask = nil
        guard !pendingBlockUpserts.isEmpty else {
            return
        }
        let batch = pendingBlockUpserts
        pendingBlockUpserts.removeAll(keepingCapacity: true)
        let rev = pendingUpsertRevision
        let nextAttention = pendingUpsertAttention
        let nextCounts = pendingUpsertCounts
        pendingUpsertRevision = nil
        pendingUpsertAttention = nil
        pendingUpsertCounts = nil

        clockDate = Date()
        if let rev {
            snapshot?.revision = rev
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
        if let nextAttention, attentionCount != nextAttention {
            attentionCount = nextAttention
        }
        if let nextCounts, counts != nextCounts {
            counts = nextCounts
        }
        if selectedBlockId == nil {
            ensureValidSelection()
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

    private func applySnapshot(_ snap: StateSnapshot) {
        snapshot = snap
        sessions = snap.sessions
        blocks = PulseSorting.sortBlocks(snap.blocks)
        counts = PulseSorting.computeCounts(for: blocks)
        attentionCount = PulseSorting.computeAttentionCount(for: blocks)
        voiceCoordinator.applyPlaceUpdate(snap.voice)

        if let desired = pendingLaunchBlockId, blocks.contains(where: { $0.blockId == desired }) {
            pendingLaunchBlockId = nil
            selectBlock(desired)
        } else {
            ensureValidSelection()
        }

        if let blockId = selectedBlockId {
            ensureLineageLoaded(for: blockId)
        }
    }

    private func ensureValidSelection() {
        if let current = selectedBlockId, blocks.contains(where: { $0.blockId == current }) {
            return
        }
        if let first = shelfSections.first?.blocks.first ?? blocks.first {
            selectBlock(first.blockId)
        } else {
            selectedBlockId = nil
            reconcilePaneIntents()
        }
    }

    private func applyMetaUpdate(blockId: String, meta: BlockMeta) {
        guard let idx = blocks.firstIndex(where: { $0.blockId == blockId }) else {
            return
        }
        blocks[idx].meta = meta
        blocks = PulseSorting.sortBlocks(blocks)
        recomputeCounts()
    }

    private func recomputeCounts() {
        counts = PulseSorting.computeCounts(for: blocks)
        attentionCount = PulseSorting.computeAttentionCount(for: blocks)
    }

    // MARK: - Warm Terminal Controller LRU

    private func ensureWarmController(for block: BlockSummary) -> ShellTerminalPaneController {
        if let existing = warmControllers[block.blockId] {
            touchLRU(block.blockId)
            return existing
        }

        let initialGrid = TerminalGrid(
            cols: max(SwiftTermSurface.minCols, block.cols),
            rows: max(SwiftTermSurface.minRows, block.rows)
        )
        let effective =
            (block.blockId == selectedBlockId) ? effectiveIntent(for: block.blockId) : .watch
        let controller = ShellTerminalPaneController(
            blockId: block.blockId,
            sessionId: block.sessionId,
            initialGrid: initialGrid,
            intent: effective,
            theme: TerminalTheme(theme: theme),
            fontSize: terminalFontSize,
            fontFamily: terminalFontFamily,
            backend: terminalBackend,
            onOpenURL: { [weak self] url in
                self?.openExternalURL(url)
            }
        )
        controller.shouldReportCapacity = { [weak self] in
            guard let self else {
                return false
            }
            return !self.isSidecarMode && !self.isEnteringSidecar
        }
        warmControllers[block.blockId] = controller
        touchLRU(block.blockId)
        evictWarmControllersIfNeeded()

        // Background warm-up never claims or resizes: watch streams open with no capacity.
        controller.start(initialCapacity: effective == .watch ? nil : lastKnownTerminalCapacity)
        return controller
    }

    private func touchLRU(_ blockId: String) {
        warmLRUOrder.removeAll { $0 == blockId }
        warmLRUOrder.insert(blockId, at: 0)
    }

    private func evictWarmControllersIfNeeded() {
        while warmLRUOrder.count > Self.maxWarmStreams {
            guard let victim = warmLRUOrder.last, victim != selectedBlockId else {
                break
            }
            removeWarmController(for: victim)
        }
    }

    private func removeWarmController(for blockId: String) {
        warmLRUOrder.removeAll { $0 == blockId }
        userIntentByBlock.removeValue(forKey: blockId)
        warmControllers.removeValue(forKey: blockId)?.stop()
    }

    private func stopAllWarmControllers() {
        for controller in warmControllers.values {
            controller.stop()
        }
        warmControllers.removeAll()
        warmLRUOrder.removeAll()
    }

    private func stopAllWarmControllersAndDrain() async {
        let active = Array(warmControllers.values)
        warmControllers.removeAll()
        warmLRUOrder.removeAll()
        for controller in active {
            await controller.stopAndDrain()
        }
    }

    private func ensureLensTabsInitialized(for blockId: String) {
        if openLensTabsByBlock[blockId] == nil {
            openLensTabsByBlock[blockId] = Self.defaultLensTabs
        }
        if activeLensTabByBlock[blockId] == nil {
            activeLensTabByBlock[blockId] = Self.defaultLensTabs.first
        }
    }

    // MARK: - Demo Lineage Generator (matches Reference Screenshot 1)

    private func makeDemoLineage(for blockId: String) -> LineageResponse {
        let block = self.block(for: blockId)
        let now = referenceDate
        let fmt = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        func isoAgo(seconds: TimeInterval) -> String {
            fmt.format(now.addingTimeInterval(-seconds))
        }

        let source =
            switch block?.agent {
            case .codex: "codex"
            case .agy: "agy"
            case .shell: "shell"
            default: "claude"
            }

        let previous: [LineageEpoch] =
            block?.agent == .shell
            ? []
            : [
                LineageEpoch(
                    epochId: "ep:\(blockId):1",
                    source: source,
                    sessionId: "checkout-train-3",
                    title: "checkout-train-3",
                    startedAt: isoAgo(seconds: 5.4 * 3600),
                    endedAt: fmt.format(now),
                    current: false
                ),
                LineageEpoch(
                    epochId: "ep:\(blockId):2",
                    source: source,
                    sessionId: "checkout-train-3b",
                    title: "checkout-train-3b",
                    startedAt: isoAgo(seconds: 2.9 * 3600),
                    endedAt: fmt.format(now),
                    current: false
                ),
                LineageEpoch(
                    epochId: "ep:\(blockId):3",
                    source: source,
                    sessionId: "survey-checkout",
                    title: block?.title ?? "Survey checkout resume…",
                    startedAt: isoAgo(seconds: 120),
                    endedAt: nil,
                    current: true
                ),
            ]

        return LineageResponse(
            blockId: blockId,
            etag: "demo-etag-1",
            generatedAt: fmt.format(now),
            host: LineageHost(name: hostName),
            root: block.map {
                LineageRoot(
                    source: source,
                    sessionId: $0.blockId,
                    title: $0.title,
                    cwd: $0.cwd,
                    model: $0.agent == .claude
                        ? "opus-4-6" : ($0.agent == .codex ? "gpt-5.3-codex" : nil),
                    startedAt: isoAgo(seconds: 1800),
                    profile: $0.transcriptProfile
                )
            },
            runs: [],
            agents: [],
            previousAgents: previous,
            truncated: false
        )
    }
}
