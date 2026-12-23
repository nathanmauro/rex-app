import AppKit
import CoreGraphics
import RexCore
import RexCoreUI
import RexTerminalKit
import XCTest

@testable import RexMac

@MainActor
final class SwiftTermSurfaceTests: XCTestCase {
    func testInvariantS2SuppressesEmulatorRepliesDuringFeedAndLoad() {
        let surface = SwiftTermSurface(
            initialGrid: TerminalGrid(cols: 80, rows: 24),
            theme: TerminalTheme(theme: .charcoal),
            fontSize: 13
        )
        let spy = SurfaceDelegateSpy()
        surface.delegate = spy

        // Feed Primary DA (`ESC [ c`), Secondary DA (`ESC [ > c`), and DSR cursor position
        // query (`ESC [ 6 n`), all of which make xterm/SwiftTerm emit reply bytes synchronously.
        let queries = Data("\u{1B}[c\u{1B}[>c\u{1B}[6n".utf8)
        surface.load(.vt(queries))
        surface.feed(queries)

        XCTAssertFalse(surface.isFeeding, "isFeeding flag must reset after synchronous feed")
        XCTAssertTrue(
            spy.receivedInput.isEmpty,
            "Emulator DSR/DA replies emitted during load/feed must NEVER reach delegate userInput"
        )
        XCTAssertGreaterThan(
            surface.droppedReplyByteCount,
            0,
            "Expected SwiftTerm to attempt DSR/DA reply bytes that S2 intercepted and dropped"
        )

        // Once feeding finishes, normal user input passes directly to the delegate.
        let userBytes: [UInt8] = Array("ls\r".utf8)
        surface.send(source: surface.terminalView, data: userBytes[...])
        XCTAssertEqual(spy.receivedInput, [Data("ls\r".utf8)])
    }

    func testInvariantS1CapacityIsPureAndDoesNotMutateGrid() {
        let initial = TerminalGrid(cols: 118, rows: 42)
        let surface = SwiftTermSurface(
            initialGrid: initial,
            theme: TerminalTheme(theme: .charcoal),
            fontSize: 13
        )

        XCTAssertEqual(surface.currentGrid.cols, 118)
        XCTAssertEqual(surface.currentGrid.rows, 42)

        let smallCap = surface.capacity(for: CGSize(width: 320, height: 200))
        let largeCap = surface.capacity(for: CGSize(width: 1600, height: 900))

        XCTAssertLessThan(smallCap.cols, largeCap.cols)
        XCTAssertLessThan(smallCap.rows, largeCap.rows)
        XCTAssertGreaterThanOrEqual(smallCap.cols, SwiftTermSurface.minCols)
        XCTAssertGreaterThanOrEqual(smallCap.rows, SwiftTermSurface.minRows)

        // Pure calculation must NEVER mutate the server-authoritative grid.
        XCTAssertEqual(surface.currentGrid.cols, 118)
        XCTAssertEqual(surface.currentGrid.rows, 42)
        XCTAssertEqual(surface.terminalView.getTerminal().cols, 118)
        XCTAssertEqual(surface.terminalView.getTerminal().rows, 42)

        // Only explicit `setGrid` updates emulator dimensions.
        surface.setGrid(TerminalGrid(cols: 96, rows: 30))
        XCTAssertEqual(surface.currentGrid.cols, 96)
        XCTAssertEqual(surface.currentGrid.rows, 30)
        XCTAssertEqual(surface.terminalView.getTerminal().cols, 96)
        XCTAssertEqual(surface.terminalView.getTerminal().rows, 30)
    }

    func testCellMetricsArePureAndIndependentOfLiveGridOrDisplayScale() {
        let surface = SwiftTermSurface(
            initialGrid: TerminalGrid(cols: 80, rows: 24),
            theme: TerminalTheme(theme: .charcoal),
            fontSize: 13
        )

        let initialMetrics = surface.cellMetrics()
        surface.setGrid(TerminalGrid(cols: 241, rows: 70))
        surface.setRenderedFontSize(9.0)

        XCTAssertEqual(surface.cellMetrics(), initialMetrics)
        XCTAssertEqual(
            surface.cellMetrics(forFontSize: 13),
            SwiftTermSurface.cellMetrics(
                forFontSize: 13,
                backingScaleFactor: surface.backingScaleFactor
            )
        )
        XCTAssertEqual(surface.reservedScrollerWidth, 0)
    }

    func testAppliesAnsi16PaletteAcrossAllFourThemes() {
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24))

        for themeID in RexThemeID.allCases {
            let rexTheme = RexTheme.resolve(themeID)
            let termTheme = TerminalTheme(theme: rexTheme)
            surface.apply(theme: termTheme)

            XCTAssertEqual(surface.appliedTheme, termTheme)
            XCTAssertEqual(surface.appliedAnsi16Count, 16)
            XCTAssertEqual(
                surface.terminalView.nativeBackgroundColor,
                rexTheme.termBgRGB.nsColor
            )
            XCTAssertEqual(
                surface.terminalView.nativeForegroundColor,
                rexTheme.termFgRGB.nsColor
            )
            XCTAssertEqual(
                surface.terminalView.caretColor,
                rexTheme.termCursorRGB.nsColor
            )
            XCTAssertEqual(
                surface.terminalView.selectedTextBackgroundColor,
                rexTheme.termSelectionRGB.nsColor
            )
        }
    }

    func testServerThemeOverridesLocalThemeAndFiresOnThemeApplied() {
        let localA = TerminalTheme(theme: .charcoal)
        let localB = TerminalTheme(theme: .light)
        var server = TerminalTheme(theme: .oled)
        server.background = RexRGB(r: 12, g: 34, b: 56)

        let surface = SwiftTermSurface(
            initialGrid: TerminalGrid(cols: 80, rows: 24),
            theme: localA
        )
        var observed: [RexRGB] = []
        surface.onThemeApplied = { theme in
            observed.append(theme.background)
        }

        surface.applyServerTheme(server)
        XCTAssertEqual(surface.appliedTheme.background, server.background)

        // Subsequent local theme writes must not clobber the server `.theme`.
        surface.apply(theme: localB)
        XCTAssertEqual(surface.appliedTheme.background, server.background)

        // Clearing the server theme reveals the latest local theme.
        surface.applyServerTheme(nil)
        XCTAssertEqual(surface.appliedTheme.background, localB.background)

        XCTAssertEqual(observed, [server.background, server.background, localB.background])
    }

    func testAlternateScreenExitNotifiesDelegateOnlyOnLiveOutput() {
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24))
        let spy = SurfaceDelegateSpy()
        surface.delegate = spy

        XCTAssertFalse(surface.isAlternateScreenActive)
        surface.feed(Data("\u{1B}[?1049hALT".utf8))
        XCTAssertTrue(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 0)

        // §5 #6: reset from alternate screen must sync silently without firing resync.
        surface.reset(to: TerminalGrid(cols: 80, rows: 24))
        XCTAssertFalse(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 0)

        // §5 #6: seed entering and exiting alternate screen must never fire resync.
        surface.load(.vt(Data("\u{1B}[?1049hSEED_ALT\u{1B}[?1049lSEED_MAIN".utf8)))
        XCTAssertFalse(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 0)

        // Seed leaving us in alt-screen, followed by live exit, fires exactly once.
        surface.load(.vt(Data("\u{1B}[?1049hSEED_ALT".utf8)))
        XCTAssertTrue(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 0)

        surface.feed(Data("\u{1B}[?1049l".utf8))
        XCTAssertFalse(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 1)
    }

    func testAtomicAltScreenRepaintDoesNotTriggerResync() {
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24))
        let spy = SurfaceDelegateSpy()
        surface.delegate = spy

        surface.load(.vt(Data("\u{1B}[?1049hALT".utf8)))
        XCTAssertTrue(surface.isAlternateScreenActive)

        // Herdr replacement snapshots exit and re-enter alternate screen within one frame.
        surface.feed(Data("\u{1B}[?1049l\u{1B}[2J\u{1B}[?1049hREDRAW".utf8))
        XCTAssertTrue(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 0)

        // A genuine exit to the main buffer still fires once.
        surface.feed(Data("\u{1B}[?1049lMAIN".utf8))
        XCTAssertFalse(surface.isAlternateScreenActive)
        XCTAssertEqual(spy.altScreenExitCount, 1)
    }

    func testRenderedFontSwapPreservesAltScreenGridContentAndModes() {
        let grid = TerminalGrid(cols: 120, rows: 30)
        let surface = SwiftTermSurface(initialGrid: grid, fontSize: 14)

        // Enter alt-screen, turn on application cursor keys (`DECCKM`), and write at the far edge.
        let marker = "EDGE_OK"
        let payload = "\u{1B}[?1049h\u{1B}[?1h\u{1B}[1;114H\(marker)\u{1B}[30;1HBOTTOM"
        surface.feed(Data(payload.utf8))
        XCTAssertTrue(surface.terminalView.getTerminal().applicationCursor)

        // Shrink down to floor and grow back up to base font without truncating right columns.
        surface.setRenderedFontSize(9.0)
        XCTAssertEqual(surface.terminalView.getTerminal().cols, 120)
        XCTAssertEqual(surface.terminalView.getTerminal().rows, 30)

        surface.setRenderedFontSize(14.0)
        XCTAssertEqual(surface.terminalView.getTerminal().cols, 120)
        XCTAssertEqual(surface.terminalView.getTerminal().rows, 30)
        XCTAssertTrue(surface.terminalView.getTerminal().applicationCursor)

        let lines = surface.debugVisibleLines()
        XCTAssertTrue(
            lines.first?.hasSuffix(marker) == true, "Got first line: \(lines.first ?? "")")
        XCTAssertEqual(lines.last, "BOTTOM")
    }

    func testFollowTailPinsBottomUntilUserScrollsUp() {
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 40, rows: 10), fontSize: 13)
        let seedLines = (1...80).map { "line-\($0)" }.joined(separator: "\r\n")
        surface.load(.vt(Data(seedLines.utf8)))

        XCTAssertTrue(surface.followTail)
        XCTAssertFalse(surface.isUserScrolledBack)
        XCTAssertTrue(surface.debugVisibleLines().contains("line-80"))

        // While followTail is true, grid and font changes stay pinned at the bottom.
        surface.setGrid(TerminalGrid(cols: 40, rows: 12))
        XCTAssertTrue(surface.followTail)
        XCTAssertFalse(surface.isUserScrolledBack)

        surface.updateFontSize(11)
        XCTAssertTrue(surface.followTail)
        XCTAssertFalse(surface.isUserScrolledBack)

        // User scrolling away clears followTail and leaves the viewport scrolled back.
        surface.terminalView.scrollUp(lines: 25)
        XCTAssertFalse(surface.followTail)
        XCTAssertTrue(surface.isUserScrolledBack)

        let scrolledPos = surface.terminalView.scrollPosition
        XCTAssertLessThan(scrolledPos, 0.999)
        surface.setGrid(TerminalGrid(cols: 40, rows: 14))
        XCTAssertFalse(surface.followTail)
        XCTAssertTrue(surface.isUserScrolledBack)
        XCTAssertLessThan(surface.terminalView.scrollPosition, 0.999)

        // Explicit scrollToBottom re-enables followTail.
        surface.scrollToBottom()
        XCTAssertTrue(surface.followTail)
        XCTAssertFalse(surface.isUserScrolledBack)

        // Seed and reset also restore followTail after user scrolls back.
        surface.terminalView.scrollUp(lines: 20)
        XCTAssertFalse(surface.followTail)
        surface.load(.vt(Data("\r\nline-81".utf8)))
        XCTAssertTrue(surface.followTail)
        XCTAssertFalse(surface.isUserScrolledBack)

        surface.terminalView.scrollUp(lines: 20)
        XCTAssertFalse(surface.followTail)
        surface.reset(to: TerminalGrid(cols: 40, rows: 10))
        XCTAssertTrue(surface.followTail)
    }
}

@MainActor
private final class SurfaceDelegateSpy: TerminalSurfaceDelegate {
    var receivedInput: [Data] = []
    var altScreenExitCount = 0
    var openedLinks: [URL] = []

    func surface(_ s: any TerminalSurfaceHosting, userInput: Data) {
        receivedInput.append(userInput)
    }

    func surfaceDidLeaveAlternateScreen(_ s: any TerminalSurfaceHosting) {
        altScreenExitCount += 1
    }

    func surface(_ s: any TerminalSurfaceHosting, openLink: URL) {
        openedLinks.append(openLink)
    }
}
