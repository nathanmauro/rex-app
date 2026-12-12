import CoreGraphics
import RexTerminalKit

/// Pure geometry for rendering a server-authoritative `cols x rows` grid inside the pane
/// (Mythos §1 "Guest rendering").
///
/// - A grid that fits is drawn at the user's font, anchored top-leading (never centred).
/// - A grid wider or taller than the viewport is drawn at
///   `max(9, quantize(baseFont * min(1, fitW, fitH)))`, quantized to 0.5 pt on Retina and whole
///   points at 1x so glyphs stay on the pixel grid.
/// - If it still overflows at 9 pt, the width scrolls horizontally and the height is
///   bottom-anchored so the cursor rows stay visible.
public enum GuestViewport {
    public static let minFontSize: CGFloat = 9.0

    public struct Layout: Equatable, Sendable {
        /// Font size the emulator renders at (`<= baseFont`).
        public var fontSize: CGFloat
        /// Exact grid size at `fontSize`: `cols * cellW + reservedWidth` by `rows * cellH`.
        public var contentSize: CGSize
        /// Grid origin inside the viewport. `x` is always 0 (top-leading); `y` is negative when
        /// the grid is taller than the viewport and bottom-anchored.
        public var origin: CGPoint
        public var needsHorizontalScroll: Bool
        /// True when at least one empty column of viewport remains right of the grid.
        public var showsRightHairline: Bool
        /// True when at least one empty row of viewport remains below the grid.
        public var showsBottomHairline: Bool
    }

    /// Font quantum: 0.5 pt on Retina, whole points at 1x.
    public static func quantum(backingScaleFactor: CGFloat) -> CGFloat {
        backingScaleFactor > 1 ? 0.5 : 1.0
    }

    /// Rounds down to the quantum so a quantized font never overflows where the raw one fit.
    public static func quantize(_ size: CGFloat, backingScaleFactor: CGFloat) -> CGFloat {
        let step = quantum(backingScaleFactor: backingScaleFactor)
        return ((size / step) + 1e-6).rounded(.down) * step
    }

    /// Solves the rendered font and placement for `grid` inside `avail`.
    ///
    /// - Parameters:
    ///   - cell: cell size at `baseFont`.
    ///   - reservedWidth: fixed width the emulator adds right of the cells (scroller gutter).
    ///   - cellForFont: exact cell size for a font size. Defaults to scaling `cell` linearly;
    ///     the surface passes its pixel-snapped metrics so the overflow check is exact.
    public static func solve(
        avail: CGSize,
        grid: TerminalGrid,
        cell: CGSize,
        baseFont: CGFloat,
        backingScaleFactor: CGFloat,
        reservedWidth: CGFloat = 0,
        cellForFont: ((CGFloat) -> CGSize)? = nil
    ) -> Layout {
        let metrics = metricsProvider(cell: cell, baseFont: baseFont, cellForFont: cellForFont)
        let font = solveFont(
            avail: avail,
            grid: grid,
            cell: cell,
            baseFont: baseFont,
            backingScaleFactor: backingScaleFactor,
            reservedWidth: reservedWidth,
            metrics: metrics
        )
        return layout(
            font: font,
            avail: avail,
            grid: grid,
            reservedWidth: reservedWidth,
            cellAtFont: metrics(font)
        )
    }

    /// Places `grid` at a fixed `font`; used during live resize, where the font is held until
    /// the resize settles.
    public static func layout(
        font: CGFloat,
        avail: CGSize,
        grid: TerminalGrid,
        reservedWidth: CGFloat = 0,
        cellAtFont: CGSize
    ) -> Layout {
        let content = contentSize(grid: grid, cell: cellAtFont, reservedWidth: reservedWidth)
        let slack: CGFloat = 0.5
        let overflowsWidth = content.width > avail.width + slack
        let overflowsHeight = content.height > avail.height + slack
        let originY = overflowsHeight ? (avail.height - content.height).rounded(.down) : 0

        return Layout(
            fontSize: font,
            contentSize: content,
            origin: CGPoint(x: 0, y: originY),
            needsHorizontalScroll: overflowsWidth,
            showsRightHairline: avail.width - content.width >= cellAtFont.width,
            showsBottomHairline: avail.height - content.height >= cellAtFont.height
        )
    }

    public static func contentSize(
        grid: TerminalGrid,
        cell: CGSize,
        reservedWidth: CGFloat = 0
    ) -> CGSize {
        CGSize(
            width: ceil(cell.width * CGFloat(grid.cols) + reservedWidth),
            height: ceil(cell.height * CGFloat(grid.rows))
        )
    }

    // MARK: - Private

    private static func metricsProvider(
        cell: CGSize,
        baseFont: CGFloat,
        cellForFont: ((CGFloat) -> CGSize)?
    ) -> (CGFloat) -> CGSize {
        if let cellForFont {
            return cellForFont
        }
        return { font in
            let ratio = baseFont > 0 ? font / baseFont : 1
            return CGSize(width: cell.width * ratio, height: cell.height * ratio)
        }
    }

    private static func solveFont(
        avail: CGSize,
        grid: TerminalGrid,
        cell: CGSize,
        baseFont: CGFloat,
        backingScaleFactor: CGFloat,
        reservedWidth: CGFloat,
        metrics: (CGFloat) -> CGSize
    ) -> CGFloat {
        guard avail.width > 0, avail.height > 0, grid.cols > 0, grid.rows > 0 else {
            return baseFont
        }
        guard cell.width > 0, cell.height > 0 else {
            return baseFont
        }

        func fits(_ font: CGFloat) -> Bool {
            let size = contentSize(grid: grid, cell: metrics(font), reservedWidth: reservedWidth)
            return size.width <= avail.width + 0.5 && size.height <= avail.height + 0.5
        }
        if fits(baseFont) {
            return baseFont
        }

        let floorFont = min(baseFont, minFontSize)
        let fitW = max(0, avail.width - reservedWidth) / (cell.width * CGFloat(grid.cols))
        let fitH = avail.height / (cell.height * CGFloat(grid.rows))
        let raw = baseFont * min(1, fitW, fitH)
        var font = max(floorFont, quantize(raw, backingScaleFactor: backingScaleFactor))

        // Pixel snapping makes cell size step non-linearly; walk down until it truly fits.
        let step = quantum(backingScaleFactor: backingScaleFactor)
        while font > floorFont, !fits(font) {
            font = max(floorFont, font - step)
        }
        return font
    }
}
