import Foundation
import Observation
import RexCore

/// Observable terminal buffer for a single `blockId`.
/// Guards `isUserScrolling` during programmatic snapshot resets (`terminal_ready { reset: true }`).
@Observable
@MainActor
public final class TerminalBuffer {
    public let blockId: String
    private var parser = AnsiParser(maxLines: 10_000)

    public private(set) var lines: [ParsedTerminalLine] = []
    public private(set) var generation: Int = 0
    public private(set) var cols: Int = 120
    public private(set) var rows: Int = 40
    public private(set) var mode2004: Bool = true
    public private(set) var altScreen: Bool = false
    public private(set) var ownerClientId: String?
    public private(set) var isFitMode: Bool = false

    /// Whether the user deliberately scrolled away from the bottom.
    /// NEVER flipped by `resetForSnapshot()`.
    public var isUserScrolling: Bool = false
    public private(set) var suppressScrollUpdates: Bool = false

    public init(blockId: String) {
        self.blockId = blockId
    }

    /// Resets VT state for `terminal_ready { reset: true }` without disturbing `isUserScrolling`.
    public func resetForSnapshot(
        cols: Int,
        rows: Int,
        mode2004: Bool,
        altScreen: Bool,
        ownerClientId: String?
    ) {
        let savedScrolling = isUserScrolling
        suppressScrollUpdates = true
        parser.reset()
        self.cols = cols
        self.rows = rows
        self.mode2004 = mode2004
        self.altScreen = altScreen
        self.ownerClientId = ownerClientId
        lines = []
        generation += 1
        isUserScrolling = savedScrolling
        Task { @MainActor [weak self] in
            self?.suppressScrollUpdates = false
        }
    }

    public func replaceWithScreen(_ screen: ScreenResponse) {
        let savedScrolling = isUserScrolling
        suppressScrollUpdates = true
        parser.reset()
        parser.feed(screen.content)
        cols = screen.cols
        rows = screen.rows
        mode2004 = screen.mode2004
        altScreen = screen.altScreen
        ownerClientId = screen.ownerClientId
        lines = parser.snapshotLines()
        generation += 1
        isUserScrolling = savedScrolling
        Task { @MainActor [weak self] in
            self?.suppressScrollUpdates = false
        }
    }

    public func appendVT(_ data: Data) {
        guard !data.isEmpty else {
            return
        }
        parser.feed(data)
        if let m = parser.mode2004Hint {
            mode2004 = m
        }
        if let a = parser.altScreenHint {
            altScreen = a
        }
        lines = parser.snapshotLines()
        generation += 1
    }

    public func appendVT(_ text: String) {
        appendVT(Data(text.utf8))
    }

    public func updateMeta(
        cols: Int?,
        rows: Int?,
        mode2004: Bool?,
        altScreen: Bool?,
        ownerClientId: String?
    ) {
        if let cols { self.cols = cols }
        if let rows { self.rows = rows }
        if let mode2004 { self.mode2004 = mode2004 }
        if let altScreen { self.altScreen = altScreen }
        if let ownerClientId { self.ownerClientId = ownerClientId }
    }

    public func setFitMode(_ fit: Bool) {
        isFitMode = fit
    }

    public func setUserScrollingFromViewport(_ scrolledUp: Bool) {
        guard !suppressScrollUpdates else {
            return
        }
        if isUserScrolling != scrolledUp {
            isUserScrolling = scrolledUp
        }
    }

    public func copyAllPlainText() -> String {
        lines.map(\.plainText).joined(separator: "\n")
    }
}
