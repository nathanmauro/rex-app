import AppKit
import CoreGraphics
import RexCoreUI
import RexTerminalKit

/// Why capacity reporting is paused. Live whenever non-empty (§5 #1): each source toggles only
/// its own bit, so a split drag ending never clears a window live-resize still in progress.
public struct LiveResizeSource: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// AppKit window live resize.
    public static let window = LiveResizeSource(rawValue: 1 << 0)
    /// Split divider drag (`CockpitStore.isSplitDragging`).
    public static let split = LiveResizeSource(rawValue: 1 << 1)
    /// Terminal hidden under the expanded lens (`CockpitStore.isTerminalObscured`).
    public static let obscured = LiveResizeSource(rawValue: 1 << 2)
}

/// AppKit container holding the active `SwiftTermSurface` at its exact server-authoritative
/// `cols x rows`. A grid that fits renders at the user's font anchored top-leading; a larger
/// remote grid renders at a smaller quantized font (`GuestViewport`), scrolling horizontally
/// only if it still overflows at 9 pt. Never mutates the emulator grid on container resize (S1).
@MainActor
public final class TerminalGridContainerView: NSView {
    public static let contentPadding = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)

    public var onCapacityChanged: ((TerminalGrid) -> Void)?
    public var onLiveResizeChanged: ((Bool) -> Void)?
    public var onBackgroundClick: (() -> Void)?

    public private(set) var lastReportedCapacity: TerminalGrid?
    public private(set) var liveResizeSources: LiveResizeSource = []
    public private(set) var viewportLayout: GuestViewport.Layout?

    public var isLiveResizing: Bool {
        !liveResizeSources.isEmpty
    }

    public var currentScale: CGFloat {
        hostedSurface?.displayScale ?? 1.0
    }

    private let scrollView = HorizontalGuestScrollView()
    private let documentView = FlippedContainerNSView()
    private let scaleHostView = FlippedContainerNSView()
    private let rightHairline = NSView()
    private let bottomHairline = NSView()
    private weak var hostedSurface: SwiftTermSurface?
    private var hairlineColor: NSColor = .separatorColor
    private var showsGuestHairlines = true
    private var solvedInputs: SolveInputs?
    /// A font swap re-enters through `onGridApplied`; the outer pass already places the result.
    private var isLayingOut = false

    /// Inputs that force a fresh font solve even mid live-resize.
    private struct SolveInputs: Equatable {
        let cols: Int
        let rows: Int
        let fontPostScriptName: String
        let baseFont: CGFloat
        let backingScale: CGFloat
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { false }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        configureScrollView()
        configureHairline(rightHairline)
        configureHairline(bottomHairline)

        scaleHostView.wantsLayer = true
        scaleHostView.layer?.masksToBounds = true
        documentView.addSubview(scaleHostView)
        documentView.addSubview(rightHairline)
        documentView.addSubview(bottomHairline)
        documentView.onMouseDown = { [weak self] in
            self?.handleBackgroundClick()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Theme hairline drawn at the grid's right and bottom edges when the grid is smaller than
    /// the viewport.
    public func setHairlineColor(_ color: NSColor) {
        guard color != hairlineColor else {
            return
        }
        hairlineColor = color
        rightHairline.layer?.backgroundColor = color.cgColor
        bottomHairline.layer?.backgroundColor = color.cgColor
    }

    /// Suppresses edge hairlines while acting as driver so full-fit and mid-drag frames stay
    /// borderless (P1-7).
    public func setShowsGuestHairlines(_ shows: Bool) {
        guard shows != showsGuestHairlines else {
            return
        }
        showsGuestHairlines = shows
        if let surface = hostedSurface, let viewport = viewportLayout {
            placeHairlines(viewport: viewport, avail: availableGridSize(), surface: surface)
        } else {
            rightHairline.isHidden = true
            bottomHairline.isHidden = true
        }
    }

    public func attach(surface: SwiftTermSurface?) {
        // D4: SwiftUI calls this on every body evaluation; an unchanged surface costs nothing.
        guard hostedSurface !== surface else {
            return
        }

        if let previous = hostedSurface {
            previous.onGridApplied = nil
            previous.onThemeApplied = nil
            previous.onMetricsChanged = nil
            previous.platformView.removeFromSuperview()
        }

        hostedSurface = surface
        // §5 #2: capacity is consumed per block, so a new pane must always get a report.
        lastReportedCapacity = nil
        solvedInputs = nil

        if let surface {
            let child = surface.platformView
            child.removeFromSuperview()
            scaleHostView.addSubview(child)
            applyBackground(surface.appliedTheme)

            surface.onGridApplied = { [weak self] _, _ in
                self?.layoutHostedSurface()
            }
            surface.onThemeApplied = { [weak self] theme in
                self?.applyBackground(theme)
            }
            surface.onMetricsChanged = { [weak self] in
                self?.forceCapacityRefresh()
            }
        }

        layoutHostedSurface()
        reportCapacityIfNeeded()
    }

    public func availableGridSize() -> CGSize {
        let insets = Self.contentPadding
        return CGSize(
            width: max(0, bounds.width - insets.left - insets.right),
            height: max(0, bounds.height - insets.top - insets.bottom)
        )
    }

    public func currentCapacity() -> TerminalGrid? {
        guard let surface = hostedSurface else {
            return nil
        }
        let avail = availableGridSize()
        guard avail.width >= 60, avail.height >= 40 else {
            return nil
        }
        return surface.capacity(for: avail)
    }

    public override func layout() {
        super.layout()
        layoutHostedSurface()
        reportCapacityIfNeeded()
    }

    public override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        setLiveResizeSource(.window, active: true)
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        setLiveResizeSource(.window, active: false)
    }

    public override func mouseDown(with event: NSEvent) {
        handleBackgroundClick()
    }

    /// Split-drag source only (§5 #1); never touches `.window` or `.obscured`.
    public func notifyExternalLiveResize(_ active: Bool) {
        setLiveResizeSource(.split, active: active)
    }

    /// Expanded-lens source: capacity is held while hidden and flushed once when revealed.
    public func notifyObscured(_ obscured: Bool) {
        setLiveResizeSource(.obscured, active: obscured)
    }

    public func setLiveResizeSource(_ source: LiveResizeSource, active: Bool) {
        let wasLive = isLiveResizing
        if active {
            liveResizeSources.insert(source)
        } else {
            liveResizeSources.remove(source)
        }
        guard wasLive != isLiveResizing else {
            return
        }
        onLiveResizeChanged?(isLiveResizing)
        if !isLiveResizing {
            forceCapacityRefresh()
        }
    }

    public func forceCapacityRefresh() {
        solvedInputs = nil
        layoutHostedSurface()
        reportCapacityIfNeeded(force: true)
    }

    // MARK: - Private

    private func configureScrollView() {
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScrollElasticity = .none
        scrollView.horizontalScrollElasticity = .none
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = documentView
        addSubview(scrollView)

        documentView.wantsLayer = true
        documentView.layer?.masksToBounds = true
    }

    private func configureHairline(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = hairlineColor.cgColor
        view.isHidden = true
    }

    private func handleBackgroundClick() {
        onBackgroundClick?()
        if let home = hostedSurface?.platformView, let window {
            window.makeFirstResponder(home)
        }
    }

    private var terminalBackgroundColor: NSColor = .black

    private func applyBackground(_ theme: TerminalTheme) {
        terminalBackgroundColor = theme.background.nsColor
        scaleHostView.layer?.backgroundColor = terminalBackgroundColor.cgColor
        updateContainerBackdrop(isLetterboxed: !rightHairline.isHidden || !bottomHairline.isHidden)
    }

    private func updateContainerBackdrop(isLetterboxed: Bool) {
        guard isLetterboxed else {
            layer?.backgroundColor = terminalBackgroundColor.cgColor
            return
        }
        let rgb = terminalBackgroundColor.usingColorSpace(.deviceRGB) ?? terminalBackgroundColor
        let fraction: CGFloat = rgb.brightnessComponent > 0.5 ? 0.05 : 0.34
        let backdrop = rgb.blended(withFraction: fraction, of: .black) ?? terminalBackgroundColor
        layer?.backgroundColor = backdrop.cgColor
    }

    private func layoutHostedSurface() {
        guard !isLayingOut else {
            return
        }
        isLayingOut = true
        defer { isLayingOut = false }

        let insets = Self.contentPadding
        let avail = availableGridSize()
        let scrollFrame = CGRect(
            x: insets.left, y: insets.top, width: avail.width, height: avail.height)
        if scrollView.frame != scrollFrame {
            scrollView.frame = scrollFrame
        }

        guard let surface = hostedSurface, avail.width > 0, avail.height > 0 else {
            viewportLayout = nil
            return
        }

        let viewport = solveViewport(surface: surface, avail: avail)
        viewportLayout = viewport
        surface.setRenderedFontSize(viewport.fontSize)
        place(surface: surface, viewport: viewport, avail: avail)
    }

    /// Re-solves the font on settle; mid live-resize the font is held and only placement is
    /// recomputed, unless the grid, font, or screen changed underneath.
    private func solveViewport(surface: SwiftTermSurface, avail: CGSize) -> GuestViewport.Layout {
        let backingScale = surface.backingScaleFactor
        let inputs = SolveInputs(
            cols: surface.currentGrid.cols,
            rows: surface.currentGrid.rows,
            fontPostScriptName: surface.resolvedFontPostScriptName,
            baseFont: surface.fontSize,
            backingScale: backingScale
        )

        if isLiveResizing, inputs == solvedInputs, let previous = viewportLayout {
            return GuestViewport.layout(
                font: previous.fontSize,
                avail: avail,
                grid: surface.currentGrid,
                reservedWidth: surface.reservedScrollerWidth,
                cellAtFont: surface.cellMetrics(forFontSize: previous.fontSize)
            )
        }

        solvedInputs = inputs
        return GuestViewport.solve(
            avail: avail,
            grid: surface.currentGrid,
            cell: surface.cellMetrics(),
            baseFont: surface.fontSize,
            backingScaleFactor: backingScale,
            reservedWidth: surface.reservedScrollerWidth,
            cellForFont: { [weak surface] font in
                surface?.cellMetrics(forFontSize: font) ?? .zero
            }
        )
    }

    private func place(surface: SwiftTermSurface, viewport: GuestViewport.Layout, avail: CGSize) {
        let content = viewport.contentSize
        let child = surface.platformView
        if child.frame.origin != .zero {
            child.setFrameOrigin(.zero)
        }

        let documentSize = CGSize(width: max(content.width, avail.width), height: avail.height)
        if documentView.frame.size != documentSize {
            documentView.setFrameSize(documentSize)
        }

        let hostFrame = CGRect(origin: viewport.origin, size: content)
        if scaleHostView.frame != hostFrame {
            scaleHostView.frame = hostFrame
        }

        if scrollView.hasHorizontalScroller != viewport.needsHorizontalScroll {
            scrollView.hasHorizontalScroller = viewport.needsHorizontalScroll
            scrollView.horizontalScrollElasticity =
                viewport.needsHorizontalScroll ? .automatic : .none
            scrollView.updateWheelMonitor()
            if !viewport.needsHorizontalScroll {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        placeHairlines(viewport: viewport, avail: avail, surface: surface)
    }

    private func placeHairlines(
        viewport: GuestViewport.Layout,
        avail: CGSize,
        surface: SwiftTermSurface
    ) {
        let pixel = 1 / max(1, surface.backingScaleFactor)
        let content = viewport.contentSize
        let visibleHeight = min(content.height, avail.height)

        let showRight = showsGuestHairlines && viewport.showsRightHairline
        rightHairline.isHidden = !showRight
        let rightPad: CGFloat = min(3, max(0, avail.width - content.width - pixel))
        if showRight {
            let frame = CGRect(
                x: content.width + rightPad, y: 0, width: pixel, height: visibleHeight + pixel
            )
            if rightHairline.frame != frame {
                rightHairline.frame = frame
            }
        }

        let showBottom = showsGuestHairlines && viewport.showsBottomHairline
        bottomHairline.isHidden = !showBottom
        if showBottom {
            let bottomWidth = showRight ? content.width + rightPad + pixel : content.width
            let frame = CGRect(x: 0, y: content.height, width: bottomWidth, height: pixel)
            if bottomHairline.frame != frame {
                bottomHairline.frame = frame
            }
        }
        updateContainerBackdrop(isLetterboxed: showRight || showBottom)
    }

    private func reportCapacityIfNeeded(force: Bool = false) {
        guard !isLiveResizing else {
            return
        }
        guard let next = currentCapacity() else {
            return
        }
        if !force, next == lastReportedCapacity {
            return
        }
        lastReportedCapacity = next
        onCapacityChanged?(next)
    }
}

private final class FlippedContainerNSView: NSView {
    var onMouseDown: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if let onMouseDown {
            onMouseDown()
        } else {
            super.mouseDown(with: event)
        }
    }
}

/// Horizontal-only scroll view for overflowing guest grids at the 9 pt floor.
///
/// `SwiftTerm.TerminalView.scrollWheel` is `public` (non-open) and returns early when
/// `scrollingDeltaY == 0`, swallowing horizontal trackpad swipes. A local monitor active only
/// while horizontal scrolling is enabled routes horizontal-dominant wheel events here while
/// leaving vertical wheel events untouched for SwiftTerm's scrollback.
@MainActor
private final class HorizontalGuestScrollView: NSScrollView {
    private var wheelMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateWheelMonitor()
    }

    func updateWheelMonitor() {
        let shouldMonitor = hasHorizontalScroller && window != nil
        if shouldMonitor, wheelMonitor == nil {
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) {
                [weak self] event in
                guard let self else {
                    return event
                }
                return self.interceptScrollWheel(event)
            }
        } else if !shouldMonitor, let monitor = wheelMonitor {
            NSEvent.removeMonitor(monitor)
            wheelMonitor = nil
        }
    }

    private func interceptScrollWheel(_ event: NSEvent) -> NSEvent? {
        guard hasHorizontalScroller,
            let window,
            event.window === window,
            !isHiddenOrHasHiddenAncestor,
            abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        else {
            return event
        }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else {
            return event
        }
        super.scrollWheel(with: event)
        return nil
    }
}
