import CoreGraphics
import Foundation
import RexCore
import RexCoreUI

#if canImport(UIKit)
    import UIKit
    public typealias PlatformView = UIView
#elseif canImport(AppKit)
    import AppKit
    public typealias PlatformView = NSView
#endif

public struct TerminalGrid: Equatable, Hashable, Sendable {
    public var cols: Int
    public var rows: Int
    public var cellWidthPx: Int
    public var cellHeightPx: Int

    public init(cols: Int, rows: Int, cellWidthPx: Int = 0, cellHeightPx: Int = 0) {
        self.cols = cols
        self.rows = rows
        self.cellWidthPx = cellWidthPx
        self.cellHeightPx = cellHeightPx
    }
}

public struct SurfaceCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let ghosttySnapshot = SurfaceCapabilities(rawValue: 1 << 0)
}

public enum TerminalSeed: Equatable, Sendable {
    case ghosttySnapshot(Data)
    case vt(Data)
}

public struct TerminalTheme: Equatable, Hashable, Sendable {
    public var background: RexRGB
    public var foreground: RexRGB
    public var cursor: RexRGB
    public var selection: RexRGB
    public var ansi16: [RexRGB]

    public init(
        background: RexRGB,
        foreground: RexRGB,
        cursor: RexRGB,
        selection: RexRGB,
        ansi16: [RexRGB]
    ) {
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.ansi16 = ansi16
    }

    public init(theme: RexTheme) {
        self.background = theme.termBgRGB
        self.foreground = theme.termFgRGB
        self.cursor = theme.termCursorRGB
        self.selection = theme.termSelectionRGB
        self.ansi16 = theme.ansi16
    }
}

public enum TerminalFidelity: Equatable, Hashable, Sendable {
    public enum ApproximateReason: String, Codable, Equatable, Hashable, Sendable {
        case busy
        case altScreen
        case resyncing
        case disconnected
    }

    case exact
    case approximate(ApproximateReason)
}

public enum TerminalRole: Equatable, Hashable, Sendable {
    case watching
    case guest(ownerClientId: String?)
    case driver
}

public enum TerminalOwnershipIntent: String, CaseIterable, Codable, Hashable, Sendable {
    case watch
    case request
    case take
}

public enum TerminalSessionEvent: Equatable, Sendable {
    case epochBegan(TerminalGrid)
    case seed(TerminalSeed)
    case output(Data)
    case grid(TerminalGrid)
    case theme(TerminalTheme)
    case role(TerminalRole)
    case fidelity(TerminalFidelity)
    case ended(exitCode: Int?)
    /// The block no longer exists server-side (`block_closed`, `session_destroyed`, or a
    /// `data.connect` 404). Controllers stop with no retry.
    case closed(reason: String)
}

/// Renderer-agnostic terminal surface seam (§1.2).
///
/// Surface invariants:
/// - S1: Grid is server-authoritative; changed only via `setGrid` from an in-band `resize` APC.
/// - S2: Reply suppression during `load` and `feed` (never emit emulator DSR/DA replies as input).
/// - S3: Zero transport knowledge (no sockets, tickets, or tokens).
/// - S4: Capability-driven seeding (`.ghosttySnapshot` vs VT seed splice).
@MainActor
public protocol TerminalSurfaceHosting: AnyObject {
    var platformView: PlatformView { get }
    var capabilities: SurfaceCapabilities { get }
    var delegate: (any TerminalSurfaceDelegate)? { get set }

    func reset(to grid: TerminalGrid)
    func load(_ seed: TerminalSeed)
    func feed(_ bytes: Data)
    func setGrid(_ grid: TerminalGrid)
    func capacity(for size: CGSize) -> TerminalGrid
    func apply(theme: TerminalTheme)

    var isAlternateScreenActive: Bool { get }
    var isUserScrolledBack: Bool { get }
}

@MainActor
public protocol TerminalSurfaceDelegate: AnyObject {
    func surface(_ s: any TerminalSurfaceHosting, userInput: Data)
    func surfaceDidLeaveAlternateScreen(_ s: any TerminalSurfaceHosting)
    func surface(_ s: any TerminalSurfaceHosting, openLink: URL)
}

/// Transport-side contract paired with `TerminalSurfaceHosting` by `TerminalPaneController`.
public protocol TerminalBackend: Sendable {
    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent>

    func closeSession(blockId: String) async
    func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async
    func updateCapacity(_ grid: TerminalGrid, for blockId: String) async
    func sendInput(_ data: Data, to blockId: String) async
    func requestResync(for blockId: String) async
    func noteUserEngagement(for blockId: String) async

    /// Token-keyed open: `closeSession(blockId:sessionToken:)` with the same token closes only
    /// this session, so a late close from a previous `stop()` never finishes a newer stream.
    func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent>

    func closeSession(blockId: String, sessionToken: UUID) async

    /// Human-readable name of another client (e.g. `Rex.app`) for guest chips, if known.
    func clientDisplayName(for clientId: String) async -> String?
}

extension TerminalBackend {
    public func noteUserEngagement(for blockId: String) async {}

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        await openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities
        )
    }

    public func closeSession(blockId: String, sessionToken: UUID) async {
        await closeSession(blockId: blockId)
    }

    public func clientDisplayName(for clientId: String) async -> String? {
        nil
    }
}
