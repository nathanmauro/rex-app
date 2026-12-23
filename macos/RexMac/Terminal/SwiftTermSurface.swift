import AppKit
import CoreGraphics
import CoreText
import Foundation
import RexCore
import RexCoreUI
import RexTerminalKit
import SwiftTerm

/// `SwiftTerm.TerminalView` subclass enforcing Mythos §1.2 invariants:
/// - Tracks alternate-screen transitions synchronously inside `bufferActivated`.
/// - Drops emulator-originated bytes (`DSR`/`DA`/etc.) whenever `shouldSuppressEmulatorOutput`
///   is active during `load` or `feed` (S2).
/// - Accepts click-to-focus as the window's home responder (F1).
final class RexSwiftTermView: SwiftTerm.TerminalView {
    var shouldSuppressEmulatorOutput: (() -> Bool)?
    var onSuppressedEmulatorBytes: ((Int) -> Void)?
    var onAlternateScreenTransition: ((Bool) -> Void)?
    var onScrolledStateChanged: ((Bool) -> Void)?
    var onUserMouseEngage: (() -> Void)?
    var onBackingPropertiesChanged: (() -> Void)?

    private var lastObservedAltScreen = false

    override func mouseDown(with event: NSEvent) {
        onUserMouseEngage?()
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onBackingPropertiesChanged?()
    }

    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        if shouldSuppressEmulatorOutput?() == true {
            onSuppressedEmulatorBytes?(data.count)
            return
        }
        super.send(source: source, data: data)
    }

    override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        let isAlt = source.isCurrentBufferAlternate
        if isAlt != lastObservedAltScreen {
            lastObservedAltScreen = isAlt
            onAlternateScreenTransition?(isAlt)
        }
        onScrolledStateChanged?(computeIsScrolledBack())
    }

    override func scrolled(source terminal: Terminal, yDisp: Int) {
        super.scrolled(source: terminal, yDisp: yDisp)
        onScrolledStateChanged?(computeIsScrolledBack())
    }

    func syncObservedAltScreen() -> Bool {
        let isAlt = getTerminal().isCurrentBufferAlternate
        let previous = lastObservedAltScreen
        lastObservedAltScreen = isAlt
        return previous && !isAlt
    }

    func computeIsScrolledBack() -> Bool {
        if getTerminal().isCurrentBufferAlternate {
            return false
        }
        guard canScroll else {
            return false
        }
        return scrollPosition < 0.999
    }

    /// Hides SwiftTerm's private scroller so it neither reserves a right-edge gutter nor draws
    /// a track hairline (P1-7). Wheel and trackpad scrolling are unaffected.
    func hideBuiltInScroller() {
        for case let scroller as NSScroller in subviews {
            scroller.isHidden = true
        }
    }

    /// Width SwiftTerm subtracts from the frame before deriving columns (0 once hidden).
    var reservedScrollerWidth: CGFloat {
        let visible = subviews.contains { view in
            view is NSScroller && !view.isHidden
        }
        guard visible else {
            return 0
        }
        return NSScroller.scrollerWidth(for: .regular, scrollerStyle: scrollerStyle)
    }
}

/// Native macOS `TerminalSurfaceHosting` adapter backed by exact-pinned `SwiftTerm`.
///
/// Surface invariants (§1.2):
/// - S1: `sizeChanged(source:newCols:newRows:)` is never forwarded to resize the server PTY.
///   Only `setGrid(_:)` updates the emulator dimensions.
/// - S2: `isFeeding` wraps `load(_:)` and `feed(_:)`; any bytes emitted by the emulator during
///   feeding (DSR/DA query replies) are silently dropped before reaching `delegate`.
/// - S3: Zero transport knowledge (no sockets, tickets, or tokens).
@MainActor
public final class SwiftTermSurface: NSObject, TerminalSurfaceHosting {
    public static let minCols = 10
    public static let minRows = 4
    public static let defaultFontFamily = TerminalFontCatalog.defaultFamily
    public static let defaultFontSize: CGFloat = TerminalFontCatalog.defaultPointSize
    public static let minFontSize: CGFloat = 9.0
    public static let maxFontSize: CGFloat = 22.0

    public var capabilities: SurfaceCapabilities { [] }
    public weak var delegate: (any TerminalSurfaceDelegate)?

    public var onGridApplied: ((TerminalGrid, CGSize) -> Void)?
    public var onScrollStateChanged: ((Bool) -> Void)?
    public var onUserEngage: (() -> Void)?
    /// Fires with the effective (`serverTheme ?? localTheme`) theme after every theme change.
    public var onThemeApplied: ((TerminalTheme) -> Void)?
    /// Fires when the logical font size or backing scale changes, so capacity is re-reported.
    public var onMetricsChanged: (() -> Void)?

    public private(set) var currentGrid: TerminalGrid
    public private(set) var appliedTheme: TerminalTheme
    public private(set) var appliedAnsi16Count: Int = 0
    /// Preferred font family (or `TerminalFontCatalog.sfMonoSentinel`).
    public private(set) var fontFamily: String
    /// PostScript name of the resolved logical font face used for metric & viewport keying.
    public var resolvedFontPostScriptName: String {
        Self.monospaceFont(family: fontFamily, size: fontSize).fontName
    }
    /// Logical font size; capacity is always computed from it (S1).
    public private(set) var fontSize: CGFloat
    /// Font size the emulator actually renders at (`<= fontSize` when scaled as a guest).
    public private(set) var renderedFontSize: CGFloat
    public private(set) var isFeeding = false
    public private(set) var droppedReplyByteCount = 0
    /// Keep the viewport pinned to the newest line. Set on reset and seed, cleared only when
    /// the user scrolls away from the bottom.
    public private(set) var followTail = true

    private var localTheme: TerminalTheme
    private var serverTheme: TerminalTheme?

    let terminalView: RexSwiftTermView

    public var platformView: PlatformView {
        terminalView
    }

    public var displayScale: CGFloat {
        fontSize > 0 ? renderedFontSize / fontSize : 1
    }

    public var isAlternateScreenActive: Bool {
        terminalView.getTerminal().isCurrentBufferAlternate
    }

    public var isUserScrolledBack: Bool {
        terminalView.computeIsScrolledBack()
    }

    public var backingScaleFactor: CGFloat {
        terminalView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    public var reservedScrollerWidth: CGFloat {
        terminalView.reservedScrollerWidth
    }

    public init(
        initialGrid: TerminalGrid = TerminalGrid(cols: 120, rows: 36),
        theme: TerminalTheme = TerminalTheme(theme: .charcoal),
        fontSize: CGFloat = SwiftTermSurface.defaultFontSize,
        fontFamily: String = SwiftTermSurface.defaultFontFamily
    ) {
        let clampedFont = Self.clampFontSize(fontSize)
        let resolvedFont = Self.monospaceFont(family: fontFamily, size: clampedFont)
        let safeGrid = TerminalGrid(
            cols: max(Self.minCols, initialGrid.cols),
            rows: max(Self.minRows, initialGrid.rows),
            cellWidthPx: initialGrid.cellWidthPx,
            cellHeightPx: initialGrid.cellHeightPx
        )

        self.fontFamily = fontFamily
        self.fontSize = clampedFont
        self.renderedFontSize = clampedFont
        self.currentGrid = safeGrid
        self.appliedTheme = theme
        self.localTheme = theme
        self.terminalView = RexSwiftTermView(
            frame: CGRect(x: 0, y: 0, width: 960, height: 600),
            font: resolvedFont
        )

        super.init()

        terminalView.terminalDelegate = self
        terminalView.scrollerStyle = .overlay
        terminalView.hideBuiltInScroller()
        terminalView.optionAsMetaKey = true
        terminalView.allowMouseReporting = true
        terminalView.wantsLayer = true

        wireTerminalViewCallbacks()

        applyEffectiveTheme()
        applyGridToEmulator(safeGrid, force: true)
    }

    public func reset(to grid: TerminalGrid) {
        isFeeding = true
        isSilentFeed = true
        defer {
            isSilentFeed = false
            isFeeding = false
        }

        terminalView.getTerminal().resetToInitialState()
        followTail = true
        let safeGrid = sanitizedGrid(grid)
        applyGridToEmulator(safeGrid, force: true)

        // §5 #6: a reset is not a live alt-screen exit; sync the flag without a resync.
        _ = terminalView.syncObservedAltScreen()
        scrollToTailIfFollowing()
        onScrollStateChanged?(isUserScrolledBack)
    }

    public func load(_ seed: TerminalSeed) {
        let bytes: Data
        switch seed {
        case .vt(let data):
            bytes = data
        case .ghosttySnapshot:
            // SwiftTerm advertises empty `capabilities` (S4); snapshot bytes are ignored here.
            return
        }
        followTail = true
        feedBytes(bytes, isLive: false)
        scrollToTailIfFollowing()
        onScrollStateChanged?(isUserScrolledBack)
    }

    /// Live output. Only this path may report an alternate-screen exit (§5 #6).
    public func feed(_ bytes: Data) {
        feedBytes(bytes, isLive: true)
    }

    public func setGrid(_ grid: TerminalGrid) {
        let safeGrid = sanitizedGrid(grid)
        applyGridToEmulator(safeGrid)
    }

    /// Pure cell-capacity calculation from view size using exact monospace cell metrics.
    /// Never mutates the active terminal grid or emulator frame (S1).
    public func capacity(for size: CGSize) -> TerminalGrid {
        let metrics = cellMetrics()
        let cellWidthPx = max(1, Int(metrics.width.rounded()))
        let cellHeightPx = max(1, Int(metrics.height.rounded()))
        guard size.width > 0, size.height > 0, metrics.width > 0, metrics.height > 0 else {
            return TerminalGrid(
                cols: Self.minCols,
                rows: Self.minRows,
                cellWidthPx: cellWidthPx,
                cellHeightPx: cellHeightPx
            )
        }

        let usableWidth = max(0, size.width - reservedScrollerWidth)
        let cols = max(Self.minCols, Int(floor(usableWidth / metrics.width)))
        let rows = max(Self.minRows, Int(floor(size.height / metrics.height)))
        return TerminalGrid(
            cols: cols,
            rows: rows,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx
        )
    }

    /// Local (app-chosen) theme. A server `.theme` still wins while one is set.
    public func apply(theme: TerminalTheme) {
        localTheme = theme
        applyEffectiveTheme()
    }

    /// Theme announced by the server for this pane (`.theme` APC).
    public func applyServerTheme(_ theme: TerminalTheme?) {
        serverTheme = theme
        applyEffectiveTheme()
    }

    public func updateFontSize(_ newSize: CGFloat) {
        setFont(family: fontFamily, size: newSize)
    }

    public func updateFontFamily(_ newFamily: String) {
        setFont(family: newFamily, size: fontSize)
    }

    public func setFont(family newFamily: String, size newSize: CGFloat) {
        let clamped = Self.clampFontSize(newSize)
        let familyChanged = newFamily != fontFamily
        let sizeChanged = abs(clamped - fontSize) > 0.01
        guard familyChanged || sizeChanged else {
            return
        }
        fontFamily = newFamily
        fontSize = clamped
        // The container re-solves the guest font and refreshes capacity via `onMetricsChanged`.
        swapRenderedFont(to: clamped, force: familyChanged, notify: onMetricsChanged == nil)
        onMetricsChanged?()
    }

    /// Renders at `size` (clamped to `[GuestViewport.minFontSize, fontSize]`) without changing
    /// the logical font, so a guest can fit a larger remote grid with sharp CoreText glyphs.
    public func setRenderedFontSize(_ size: CGFloat) {
        let floorFont = min(fontSize, GuestViewport.minFontSize)
        let clamped = min(fontSize, max(floorFont, size))
        guard abs(clamped - renderedFontSize) > 0.01 else {
            return
        }
        swapRenderedFont(to: clamped)
    }

    /// Exact grid size at the rendered font (cells plus any scroller reserve).
    public func renderedContentSize() -> CGSize {
        GuestViewport.contentSize(
            grid: currentGrid,
            cell: cellMetrics(forFontSize: renderedFontSize),
            reservedWidth: reservedScrollerWidth
        )
    }

    public func scrollToBottom() {
        followTail = true
        performProgrammaticScrollToBottom()
        onScrollStateChanged?(isUserScrolledBack)
    }

    public func copySelection() {
        terminalView.copy(self)
    }

    public func pasteClipboard() {
        terminalView.paste(self)
    }

    // MARK: - Cell metrics (§5 #3)

    /// Cell size at the logical font. Pure: depends only on the font and backing scale, never on
    /// the live emulator grid.
    public func cellMetrics() -> CGSize {
        cellMetrics(forFontSize: fontSize)
    }

    public func cellMetrics(forFontSize size: CGFloat) -> CGSize {
        Self.cellMetrics(
            forFontSize: size,
            backingScaleFactor: backingScaleFactor,
            fontFamily: fontFamily
        )
    }

    struct MetricsKey: Hashable {
        let postScriptName: String
        let pointSize: CGFloat
        let backingScale: CGFloat
    }

    private static var metricsCache: [MetricsKey: CGSize] = [:]

    static func metricsKey(
        fontFamily: String = defaultFontFamily,
        fontSize size: CGFloat,
        backingScaleFactor: CGFloat
    ) -> MetricsKey {
        let scale = max(1, backingScaleFactor)
        let font = monospaceFont(family: fontFamily, size: size)
        return MetricsKey(postScriptName: font.fontName, pointSize: size, backingScale: scale)
    }

    /// Mirrors SwiftTerm's `computeFontDimensions`: `W` advance and `ascent + descent + leading`,
    /// snapped to the backing pixel grid, cached per resolved font face, size, and scale.
    public static func cellMetrics(
        forFontSize size: CGFloat,
        backingScaleFactor: CGFloat,
        fontFamily: String = defaultFontFamily
    ) -> CGSize {
        let scale = max(1, backingScaleFactor)
        let font = monospaceFont(family: fontFamily, size: size)
        let key = MetricsKey(postScriptName: font.fontName, pointSize: size, backingScale: scale)
        if let cached = metricsCache[key] {
            return cached
        }

        let ctFont = font as CTFont
        let lineHeight = ceil(
            CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        var advance = font.advancement(forGlyph: font.glyph(withName: "W")).width
        if advance <= 0 {
            var ch: UniChar = 0x57
            var glyph: CGGlyph = 0
            if CTFontGetGlyphsForCharacters(ctFont, &ch, &glyph, 1) {
                var sizeAdvance = CGSize.zero
                CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &sizeAdvance, 1)
                advance = sizeAdvance.width
            }
        }

        let snappedWidth = (advance * scale).rounded() / scale
        let snappedHeight = ceil(lineHeight * scale) / scale
        let metrics = CGSize(width: max(1, snappedWidth), height: max(1, snappedHeight))
        metricsCache[key] = metrics
        return metrics
    }

    public static func clampFontSize(_ value: CGFloat) -> CGFloat {
        min(maxFontSize, max(minFontSize, (value * 2).rounded() / 2))
    }

    public static func monospaceFont(size: CGFloat) -> NSFont {
        monospaceFont(family: defaultFontFamily, size: size)
    }

    public static func monospaceFont(family: String, size: CGFloat) -> NSFont {
        TerminalFontCatalog.resolveFont(family: family, size: size)
    }

    // MARK: - Private

    private func wireTerminalViewCallbacks() {
        terminalView.shouldSuppressEmulatorOutput = { [weak self] in
            self?.isFeeding ?? false
        }
        terminalView.onSuppressedEmulatorBytes = { [weak self] count in
            self?.droppedReplyByteCount += count
        }
        terminalView.onAlternateScreenTransition = { [weak self] isAlt in
            self?.handleAlternateScreenTransition(isAlt)
        }
        terminalView.onScrolledStateChanged = { [weak self] scrolledBack in
            self?.onScrollStateChanged?(scrolledBack)
        }
        terminalView.onUserMouseEngage = { [weak self] in
            self?.onUserEngage?()
        }
        terminalView.onBackingPropertiesChanged = { [weak self] in
            self?.handleBackingChange()
        }
    }

    /// Set while bytes that are not live output (reset/seed) are fed, so an alt-screen exit inside
    /// them never triggers `requestResync` (which would refetch the seed, possibly forever).
    private var isSilentFeed = false
    private var isApplyingLayout = false
    private var isProgrammaticScroll = false
    private var lastReportedScrolledBack: Bool?

    private func handleAlternateScreenTransition(_ isAlt: Bool) {
        guard !isAlt, !isSilentFeed else {
            return
        }
        delegate?.surfaceDidLeaveAlternateScreen(self)
    }

    private func feedBytes(_ bytes: Data, isLive: Bool) {
        guard !bytes.isEmpty else {
            return
        }

        let wasAltBeforeFeed = terminalView.getTerminal().isCurrentBufferAlternate
        isFeeding = true
        // Defer alt-screen exit reporting until the full buffer finishes so atomic replacement
        // frames carrying `1049l ... 1049h` (Herdr screen repaints) never trigger a resync loop.
        isSilentFeed = true
        let array = [UInt8](bytes)
        terminalView.feed(byteArray: array[...])
        isSilentFeed = false
        isFeeding = false

        _ = terminalView.syncObservedAltScreen()
        if isLive, wasAltBeforeFeed, !terminalView.getTerminal().isCurrentBufferAlternate {
            delegate?.surfaceDidLeaveAlternateScreen(self)
        }
        if isLive {
            let scrolledBack = isUserScrolledBack
            if scrolledBack != lastReportedScrolledBack {
                lastReportedScrolledBack = scrolledBack
                onScrollStateChanged?(scrolledBack)
            }
        }
    }

    private func applyEffectiveTheme() {
        let theme = serverTheme ?? localTheme
        appliedTheme = theme

        terminalView.nativeBackgroundColor = theme.background.nsColor
        terminalView.nativeForegroundColor = theme.foreground.nsColor
        terminalView.caretColor = theme.cursor.nsColor
        terminalView.caretTextColor = theme.background.nsColor
        terminalView.selectedTextBackgroundColor = theme.selection.nsColor
        terminalView.layer?.backgroundColor = theme.background.nsColor.cgColor

        if theme.ansi16.count == 16 {
            let palette = theme.ansi16.map { rgb in
                SwiftTerm.Color(
                    red: UInt16(rgb.r) * 257,
                    green: UInt16(rgb.g) * 257,
                    blue: UInt16(rgb.b) * 257
                )
            }
            terminalView.installColors(palette)
            appliedAnsi16Count = palette.count
        }
        terminalView.needsDisplay = true
        onThemeApplied?(theme)
    }

    private func handleBackingChange() {
        // SwiftTerm snaps cell size to the backing scale only when the font is set; re-set it
        // so the emulator and `cellMetrics` agree on the new screen.
        swapRenderedFont(to: renderedFontSize, force: true)
        onMetricsChanged?()
    }

    /// §5 #4: swaps the rendered font without the emulator ever passing through another grid.
    ///
    /// SwiftTerm's font setter re-derives `cols x rows` from the current frame (and soft-resets
    /// modes such as application cursor keys and the scroll region). Collapsing the frame first
    /// makes it skip that step; `applyGridToEmulator` then sizes the frame for the new font so
    /// the emulator lands directly on `currentGrid`.
    private func swapRenderedFont(to size: CGFloat, force: Bool = false, notify: Bool = true) {
        guard force || abs(size - renderedFontSize) > 0.01 else {
            return
        }
        isApplyingLayout = true
        defer { isApplyingLayout = false }

        renderedFontSize = size
        terminalView.setFrameSize(.zero)
        terminalView.font = Self.monospaceFont(family: fontFamily, size: size)
        applyGridToEmulator(currentGrid, force: true, notify: notify)
    }

    private func sanitizedGrid(_ grid: TerminalGrid) -> TerminalGrid {
        let metrics = cellMetrics()
        let cellWidthPx = grid.cellWidthPx > 0 ? grid.cellWidthPx : Int(metrics.width.rounded())
        let cellHeightPx =
            grid.cellHeightPx > 0 ? grid.cellHeightPx : Int(metrics.height.rounded())
        return TerminalGrid(
            cols: max(Self.minCols, grid.cols),
            rows: max(Self.minRows, grid.rows),
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx
        )
    }

    /// Frame for `grid` at the rendered font, plus half a cell of slack on each axis so float
    /// rounding inside SwiftTerm's `Int(width / cellWidth)` can never shave a column or row.
    /// SwiftTerm draws rows from the top, so the slack falls right and below the grid.
    private func emulatorFrameSize(for grid: TerminalGrid) -> CGSize {
        let cell = cellMetrics(forFontSize: renderedFontSize)
        let exact = GuestViewport.contentSize(
            grid: grid,
            cell: cell,
            reservedWidth: reservedScrollerWidth
        )
        return CGSize(
            width: exact.width + floor(cell.width / 2),
            height: exact.height + floor(cell.height / 2)
        )
    }

    private func applyGridToEmulator(
        _ grid: TerminalGrid,
        force: Bool = false,
        notify: Bool = true
    ) {
        let wasApplyingLayout = isApplyingLayout
        isApplyingLayout = true
        defer { isApplyingLayout = wasApplyingLayout }

        let gridChanged = grid.cols != currentGrid.cols || grid.rows != currentGrid.rows
        currentGrid = grid
        let terminal = terminalView.getTerminal()

        // Keep the frame pinned to `cols x rows` so SwiftTerm's own `processSizeChange` lands on
        // the server-authoritative grid instead of diverging from it.
        let frameSize = emulatorFrameSize(for: grid)
        let frameChanged =
            abs(terminalView.frame.width - frameSize.width) > 0.25
            || abs(terminalView.frame.height - frameSize.height) > 0.25
        if frameChanged {
            terminalView.setFrameSize(frameSize)
        }

        // Fallback only: resize the emulator directly. `TerminalView.resize(cols:rows:)` would
        // also soft-reset terminal modes, so it is never used here.
        if terminal.cols != grid.cols || terminal.rows != grid.rows {
            terminal.resize(cols: grid.cols, rows: grid.rows)
            terminalView.sizeChanged(source: terminal)
        }
        assert(
            terminal.cols == grid.cols && terminal.rows == grid.rows,
            "Emulator grid \(terminal.cols)x\(terminal.rows) != \(grid.cols)x\(grid.rows)"
        )

        guard force || gridChanged || frameChanged else {
            return
        }
        scrollToTailIfFollowing()
        if notify {
            onGridApplied?(grid, terminalView.frame.size)
        }
        terminalView.needsDisplay = true
    }

    private func scrollToTailIfFollowing() {
        guard followTail, !terminalView.getTerminal().isCurrentBufferAlternate else {
            return
        }
        performProgrammaticScrollToBottom()
    }

    private func performProgrammaticScrollToBottom() {
        isProgrammaticScroll = true
        defer { isProgrammaticScroll = false }
        terminalView.scroll(toPosition: 1.0)
    }

    /// Reads the visible text lines from the emulator for deterministic test assertions.
    func debugVisibleLines() -> [String] {
        let terminal = terminalView.getTerminal()
        return (0..<terminal.rows).compactMap { row in
            terminal.getLine(row: row)?.translateToString(trimRight: true)
        }
    }
}

extension SwiftTermSurface: SwiftTerm.TerminalViewDelegate {
    public nonisolated func sizeChanged(
        source: SwiftTerm.TerminalView,
        newCols: Int,
        newRows: Int
    ) {
        // Invariant S1: NEVER forward SwiftTerm's layout callback to resize the server PTY.
    }

    public nonisolated func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
        // Bridge owns canonical pane titles per §2.1 authority table.
    }

    public nonisolated func hostCurrentDirectoryUpdate(
        source: SwiftTerm.TerminalView,
        directory: String?
    ) {
        // Bridge owns canonical CWD per §2.1 authority table.
    }

    public nonisolated func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Data(data)
        MainActor.assumeIsolated {
            // Invariant S2: drop any emulator reply generated synchronously during `load` or `feed`.
            if isFeeding {
                droppedReplyByteCount += bytes.count
                return
            }
            guard !bytes.isEmpty else {
                return
            }
            onUserEngage?()
            delegate?.surface(self, userInput: bytes)
        }
    }

    public nonisolated func scrolled(source: SwiftTerm.TerminalView, position: Double) {
        MainActor.assumeIsolated {
            let scrolledBack = isUserScrolledBack
            if !isFeeding && !isApplyingLayout && !isProgrammaticScroll {
                followTail = !scrolledBack
            }
            onScrollStateChanged?(scrolledBack)
        }
    }

    public nonisolated func requestOpenLink(
        source: SwiftTerm.TerminalView,
        link: String,
        params: [String: String]
    ) {
        guard let url = URL(string: link),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https"
        else {
            return
        }
        MainActor.assumeIsolated {
            delegate?.surface(self, openLink: url)
        }
    }

    public nonisolated func bell(source: SwiftTerm.TerminalView) {
        MainActor.assumeIsolated {
            NSSound.beep()
        }
    }

    public nonisolated func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else {
            return
        }
        MainActor.assumeIsolated {
            PreferredEditor.copyToPasteboard(text)
        }
    }

    public nonisolated func clipboardRead(source: SwiftTerm.TerminalView) -> Data? {
        nil
    }

    public nonisolated func iTermContent(
        source: SwiftTerm.TerminalView,
        content: ArraySlice<UInt8>
    ) {}

    public nonisolated func rangeChanged(
        source: SwiftTerm.TerminalView,
        startY: Int,
        endY: Int
    ) {}
}
