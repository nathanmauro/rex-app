package dev.nathan.rex.ui.detail

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.Density
import dev.nathan.rex.theme.RexColors
import dev.nathan.rex.vt.VtLine
import dev.nathan.rex.vt.VtPalette
import dev.nathan.rex.vt.VtStyleBits
import kotlin.math.max

/** Cell geometry for one (font size, density, typeface); measured once, never per draw. */
@Immutable
data class VtCellMetrics(
    val fontPx: Float,
    val cellWidthPx: Float,
    val lineHeightPx: Float,
    val baselinePx: Float,
) {
    /** Visual rows a logical line occupies when wrapped at [visibleCols] (no text layout). */
    fun visualRows(line: VtLine, visibleCols: Int, wrap: Boolean, cursorCol: Int): Int {
        if (!wrap || visibleCols <= 0) {
            return 1
        }
        val cells = max(line.cellCount, if (cursorCol >= 0) cursorCol + 1 else 0)
        return max(1, (cells + visibleCols - 1) / visibleCols)
    }
}

/**
 * Draws [VtLine]s straight onto the native canvas: contiguous same-style ASCII runs go out as one
 * batched `drawText(char[], …)`, everything else per cell (wide glyphs span two cells) so
 * fallback-font advances can never drift the grid. Paints and the scratch buffer are allocated once
 * per renderer, so a draw pass allocates nothing.
 *
 * Main-thread only (Compose draw phase); one instance per terminal view.
 */
@Stable
class VtRowRenderer(
    typeface: Typeface,
    val metrics: VtCellMetrics,
    colors: RexColors,
) {
    private val regular = typeface
    private val bold = Typeface.create(typeface, Typeface.BOLD)

    private val textPaint =
        Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            this.typeface = regular
            textSize = metrics.fontPx
        }
    private val fillPaint = Paint().apply { style = Paint.Style.FILL }
    private val linePaint =
        Paint(Paint.ANTI_ALIAS_FLAG).apply {
            strokeWidth = (metrics.fontPx / 14f).coerceAtLeast(1f)
        }

    private val scratch = CharArray(SCRATCH_SIZE)
    private val fgArgb = colors.termFg.toArgb()
    private val bgArgb = colors.termBg.toArgb()
    private val cursorArgb = colors.termCursor.toArgb()
    private val ansi = IntArray(16) { colors.ansi16[it].toArgb() }
    private val theme = colors

    /**
     * Paints [line] with its first cell at ([originX], [originY]); wraps every [visibleCols] cells
     * when [wrap]. [cursorCol] >= 0 draws a block cursor on this line.
     */
    fun draw(
        canvas: Canvas,
        line: VtLine,
        originX: Float,
        originY: Float,
        visibleCols: Int,
        wrap: Boolean,
        cursorCol: Int,
    ) {
        val cellW = metrics.cellWidthPx
        val lineH = metrics.lineHeightPx
        val cols = if (wrap && visibleCols > 0) visibleCols else Int.MAX_VALUE

        if (cursorCol >= 0) {
            val vr = cursorCol / cols
            val vc = cursorCol % cols
            fillPaint.color = cursorArgb
            fillPaint.alpha = CURSOR_ALPHA
            canvas.drawRect(
                originX + vc * cellW,
                originY + vr * lineH,
                originX + (vc + 1) * cellW,
                originY + (vr + 1) * lineH,
                fillPaint,
            )
        }

        for (run in 0 until line.runCount) {
            val start = line.runStart(run)
            val end = line.runEnd(run)
            val bits = line.runStyle(run)
            resolveColors(bits)
            var segStart = start
            // Split the run at wrap boundaries; each segment lies on one visual row.
            while (segStart < end) {
                val vr = segStart / cols
                val rowEnd = if (cols == Int.MAX_VALUE) end else minOf(end, (vr + 1) * cols)
                val x = originX + (segStart - vr.toLong() * cols).toFloat() * cellW
                val y = originY + vr * lineH
                drawSegment(canvas, line, segStart, rowEnd, x, y, bits)
                segStart = rowEnd
            }
        }
    }

    private var runFg = 0
    private var runBg = 0
    private var runHasBg = false

    private fun resolveColors(bits: Long) {
        val fgMode = VtStyleBits.fgMode(bits)
        val fgValue = VtStyleBits.fgValue(bits)
        val boldBright =
            VtStyleBits.has(bits, VtStyleBits.BOLD) &&
                fgMode == VtStyleBits.MODE_INDEXED &&
                fgValue in 0..7
        val baseFg =
            when {
                boldBright -> ansi[fgValue + 8]
                fgMode == VtStyleBits.MODE_INDEXED && fgValue < 16 -> ansi[fgValue]
                else -> VtPalette.resolveArgb(fgMode, fgValue, theme, fgArgb)
            }
        val bgMode = VtStyleBits.bgMode(bits)
        val bgValue = VtStyleBits.bgValue(bits)
        val hasBg = bgMode != VtStyleBits.MODE_DEFAULT
        val baseBg =
            when {
                !hasBg -> bgArgb
                bgMode == VtStyleBits.MODE_INDEXED && bgValue < 16 -> ansi[bgValue]
                else -> VtPalette.resolveArgb(bgMode, bgValue, theme, bgArgb)
            }
        if (VtStyleBits.has(bits, VtStyleBits.INVERSE)) {
            runFg = baseBg
            runBg = baseFg
            runHasBg = true
        } else {
            runFg = baseFg
            runBg = baseBg
            runHasBg = hasBg
        }
        if (VtStyleBits.has(bits, VtStyleBits.DIM)) {
            runFg = (runFg and 0x00FFFFFF) or (DIM_ALPHA shl 24)
        }
    }

    private fun drawSegment(
        canvas: Canvas,
        line: VtLine,
        from: Int,
        to: Int,
        x0: Float,
        y0: Float,
        bits: Long,
    ) {
        val cellW = metrics.cellWidthPx
        val width = (to - from) * cellW
        if (runHasBg) {
            fillPaint.color = runBg
            canvas.drawRect(x0, y0, x0 + width, y0 + metrics.lineHeightPx, fillPaint)
        }

        val isBold = VtStyleBits.has(bits, VtStyleBits.BOLD)
        textPaint.typeface = if (isBold) bold else regular
        textPaint.textSkewX = if (VtStyleBits.has(bits, VtStyleBits.ITALIC)) -0.22f else 0f
        textPaint.color = runFg
        val baseline = y0 + metrics.baselinePx

        if (line.asciiOnly) {
            drawAsciiRange(canvas, line, from, to, x0, baseline)
        } else {
            var i = from
            while (i < to) {
                val cp = line.codePointAt(i)
                if (cp in 0x21..0x7E && line.combiningAt(i) == null) {
                    // Batch the contiguous ASCII stretch.
                    var j = i + 1
                    while (j < to) {
                        val next = line.codePointAt(j)
                        if (next !in 0x20..0x7E || line.combiningAt(j) != null) {
                            break
                        }
                        j++
                    }
                    drawAsciiRange(canvas, line, i, j, x0 + (i - from) * cellW, baseline)
                    i = j
                } else {
                    if (cp != VtLine.WIDE_TRAIL_CP && cp != ' '.code) {
                        drawCell(canvas, line, i, cp, x0 + (i - from) * cellW, baseline)
                    }
                    i++
                }
            }
        }

        val underline = VtStyleBits.has(bits, VtStyleBits.UNDERLINE)
        val strike = VtStyleBits.has(bits, VtStyleBits.STRIKE)
        if (underline || strike) {
            linePaint.color = runFg
            if (underline) {
                val uy = baseline + linePaint.strokeWidth * 1.5f
                canvas.drawLine(x0, uy, x0 + width, uy, linePaint)
            }
            if (strike) {
                val sy = baseline - metrics.fontPx * 0.3f
                canvas.drawLine(x0, sy, x0 + width, sy, linePaint)
            }
        }
    }

    private fun drawAsciiRange(
        canvas: Canvas,
        line: VtLine,
        from: Int,
        to: Int,
        x: Float,
        baseline: Float,
    ) {
        var start = from
        // Leading/trailing blanks cost nothing to skip.
        var end = to
        while (start < end && line.codePointAt(start) == ' '.code) start++
        while (end > start && line.codePointAt(end - 1) == ' '.code) end--
        var offset = start
        while (offset < end) {
            val count = minOf(SCRATCH_SIZE, end - offset)
            for (k in 0 until count) {
                scratch[k] = line.codePointAt(offset + k).toChar()
            }
            canvas.drawText(
                scratch,
                0,
                count,
                x + (offset - from) * metrics.cellWidthPx,
                baseline,
                textPaint,
            )
            offset += count
        }
    }

    private fun drawCell(
        canvas: Canvas,
        line: VtLine,
        col: Int,
        cp: Int,
        x: Float,
        baseline: Float,
    ) {
        var n = Character.toChars(cp, scratch, 0)
        line.combiningAt(col)?.let { marks ->
            val take = minOf(marks.length, SCRATCH_SIZE - n)
            marks.toCharArray(scratch, n, 0, take)
            n += take
        }
        canvas.drawText(scratch, 0, n, x, baseline, textPaint)
    }

    companion object {
        private const val SCRATCH_SIZE = 512
        private const val DIM_ALPHA = 0x9E
        private const val CURSOR_ALPHA = 0x8C

        fun measure(typeface: Typeface, fontPx: Float, lineHeightPx: Float): VtCellMetrics {
            val paint =
                Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    this.typeface = typeface
                    textSize = fontPx
                }
            val cellW = paint.measureText("M").coerceAtLeast(1f)
            val fm = paint.fontMetrics
            val glyphH = fm.descent - fm.ascent
            val baseline = (lineHeightPx - glyphH) / 2f - fm.ascent
            return VtCellMetrics(fontPx, cellW, lineHeightPx, baseline)
        }
    }
}

/**
 * One terminal line as a fixed-height, draw-only item: height is arithmetic (`visualRows *
 * lineHeight`), no `Paragraph`, no `AnnotatedString`, no selection registrar.
 */
@Composable
fun VtRow(
    line: VtLine,
    renderer: VtRowRenderer,
    visibleCols: Int,
    wrap: Boolean,
    cursorCol: Int,
    horizontalPaddingPx: Float,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    val metrics = renderer.metrics
    val rows = metrics.visualRows(line, visibleCols, wrap, cursorCol)
    val heightDp = with(density) { (metrics.lineHeightPx * rows).toDp() }
    Spacer(
        modifier =
            modifier
                .fillMaxWidth()
                .height(heightDp)
                .semantics { text = AnnotatedString(line.plainText) }
                .drawBehind {
                    renderer.draw(
                        canvas = drawContext.canvas.nativeCanvas,
                        line = line,
                        originX = horizontalPaddingPx,
                        originY = 0f,
                        visibleCols = visibleCols,
                        wrap = wrap,
                        cursorCol = cursorCol,
                    )
                },
    )
}

/**
 * Strict two-finger pinch: runs in the Initial pass and consumes only while two or more pointers
 * are down, so single-finger scrolling and flinging never contend with zoom.
 */
fun Modifier.twoFingerPinch(onZoom: (Float) -> Unit): Modifier =
    pointerInput(Unit) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            while (true) {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                val pressed = event.changes.count { it.pressed }
                if (pressed == 0) {
                    break
                }
                if (pressed >= 2) {
                    val zoom = event.calculateZoom()
                    if (zoom != 1f) {
                        onZoom(zoom)
                    }
                    event.changes.forEach { it.consume() }
                }
            }
        }
    }

/** Density-independent helper so callers can build metrics outside composition. */
fun Density.vtMetrics(typeface: Typeface, fontSp: Float): VtCellMetrics {
    val fontPx = fontSp * fontScale * density
    val lineH = (fontSp * 1.32f) * fontScale * density
    return VtRowRenderer.measure(typeface, fontPx, lineH)
}
