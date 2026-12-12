package dev.nathan.rex.vt

import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import dev.nathan.rex.theme.RexColors

@Immutable
sealed interface VtColor {
    data object Default : VtColor

    @Immutable data class Indexed(val index: Int) : VtColor

    @Immutable data class TrueColor(val r: Int, val g: Int, val b: Int) : VtColor
}

@Immutable
data class VtStyle(
    val fg: VtColor = VtColor.Default,
    val bg: VtColor = VtColor.Default,
    val bold: Boolean = false,
    val dim: Boolean = false,
    val italic: Boolean = false,
    val underline: Boolean = false,
    val inverse: Boolean = false,
    val strikethrough: Boolean = false,
) {
    companion object {
        val DEFAULT = VtStyle()
    }
}

@Immutable
data class VtSpan(
    val text: String,
    val style: VtStyle,
)

/**
 * Packed cell style: one `Long` per cell instead of a boxed style object.
 *
 * Layout (LSB first): fg value (24) | fg mode (2) | bg value (24) | bg mode (2) | flags (8). Color
 * mode 0 is the terminal default, 1 an xterm index (0..255), 2 a 24-bit `0xRRGGBB` value.
 */
object VtStyleBits {
    const val DEFAULT: Long = 0L

    const val MODE_DEFAULT = 0
    const val MODE_INDEXED = 1
    const val MODE_TRUE = 2

    private const val VALUE_MASK = 0xFFFFFFL
    private const val MODE_MASK = 0x3L
    private const val FG_MODE_SHIFT = 24
    private const val BG_VALUE_SHIFT = 26
    private const val BG_MODE_SHIFT = 50

    const val BOLD: Long = 1L shl 52
    const val DIM: Long = 1L shl 53
    const val ITALIC: Long = 1L shl 54
    const val UNDERLINE: Long = 1L shl 55
    const val INVERSE: Long = 1L shl 56
    const val STRIKE: Long = 1L shl 57
    const val WIDE_LEAD: Long = 1L shl 58
    const val WIDE_TRAIL: Long = 1L shl 59

    /** Everything that affects how a glyph is painted (wide flags are layout, not style). */
    const val STYLE_MASK: Long = (1L shl 58) - 1

    private const val FG_CLEAR: Long = ((VALUE_MASK or (MODE_MASK shl FG_MODE_SHIFT))).inv()
    private const val BG_CLEAR: Long =
        ((VALUE_MASK shl BG_VALUE_SHIFT) or (MODE_MASK shl BG_MODE_SHIFT)).inv()

    fun fgMode(bits: Long): Int = ((bits ushr FG_MODE_SHIFT) and MODE_MASK).toInt()

    fun fgValue(bits: Long): Int = (bits and VALUE_MASK).toInt()

    fun bgMode(bits: Long): Int = ((bits ushr BG_MODE_SHIFT) and MODE_MASK).toInt()

    fun bgValue(bits: Long): Int = ((bits ushr BG_VALUE_SHIFT) and VALUE_MASK).toInt()

    fun withFg(bits: Long, mode: Int, value: Int): Long =
        (bits and FG_CLEAR) or
            (value.toLong() and VALUE_MASK) or
            ((mode.toLong() and MODE_MASK) shl FG_MODE_SHIFT)

    fun withBg(bits: Long, mode: Int, value: Int): Long =
        (bits and BG_CLEAR) or
            ((value.toLong() and VALUE_MASK) shl BG_VALUE_SHIFT) or
            ((mode.toLong() and MODE_MASK) shl BG_MODE_SHIFT)

    fun rgb(r: Int, g: Int, b: Int): Int =
        (r.coerceIn(0, 255) shl 16) or (g.coerceIn(0, 255) shl 8) or b.coerceIn(0, 255)

    fun has(bits: Long, flag: Long): Boolean = (bits and flag) != 0L

    fun toStyle(bits: Long): VtStyle {
        val masked = bits and STYLE_MASK
        if (masked == DEFAULT) {
            return VtStyle.DEFAULT
        }
        return VtStyle(
            fg = decodeColor(fgMode(masked), fgValue(masked)),
            bg = decodeColor(bgMode(masked), bgValue(masked)),
            bold = has(masked, BOLD),
            dim = has(masked, DIM),
            italic = has(masked, ITALIC),
            underline = has(masked, UNDERLINE),
            inverse = has(masked, INVERSE),
            strikethrough = has(masked, STRIKE),
        )
    }

    fun fromStyle(style: VtStyle): Long {
        var bits = DEFAULT
        bits = encodeColor(style.fg) { mode, value -> withFg(bits, mode, value) }
        bits = encodeColor(style.bg) { mode, value -> withBg(bits, mode, value) }
        if (style.bold) bits = bits or BOLD
        if (style.dim) bits = bits or DIM
        if (style.italic) bits = bits or ITALIC
        if (style.underline) bits = bits or UNDERLINE
        if (style.inverse) bits = bits or INVERSE
        if (style.strikethrough) bits = bits or STRIKE
        return bits
    }

    private fun decodeColor(mode: Int, value: Int): VtColor =
        when (mode) {
            MODE_INDEXED -> VtColor.Indexed(value)
            MODE_TRUE ->
                VtColor.TrueColor((value shr 16) and 0xFF, (value shr 8) and 0xFF, value and 0xFF)
            else -> VtColor.Default
        }

    private inline fun encodeColor(color: VtColor, apply: (Int, Int) -> Long): Long =
        when (color) {
            VtColor.Default -> apply(MODE_DEFAULT, 0)
            is VtColor.Indexed -> apply(MODE_INDEXED, color.index.coerceIn(0, 255))
            is VtColor.TrueColor -> apply(MODE_TRUE, rgb(color.r, color.g, color.b))
        }
}

/**
 * One frozen, immutable logical terminal line.
 *
 * Cells are stored as primitive code points (`0` marks the trailing half of a wide glyph) plus
 * run-length style runs, so a 4,000-line ring costs ~4 bytes per cell and zero objects per cell.
 * Identity (not structural) equality on purpose: a line is only rebuilt when its row was mutated,
 * so `remember(line)` and `LazyColumn` diffing stay O(1).
 */
@Immutable
class VtLine
internal constructor(
    val id: Long,
    internal val cps: IntArray,
    val cellCount: Int,
    internal val runStarts: IntArray,
    internal val runStyles: LongArray,
    internal val combining: Map<Int, String>?,
    val isSoftWrapped: Boolean = false,
    /** True when every cell is a printable ASCII code point and nothing combines. */
    val asciiOnly: Boolean,
) {
    val runCount: Int
        get() = runStarts.size

    fun codePointAt(col: Int): Int = if (col in 0 until cellCount) cps[col] else ' '.code

    fun runStart(run: Int): Int = runStarts[run]

    fun runEnd(run: Int): Int = if (run + 1 < runStarts.size) runStarts[run + 1] else cellCount

    fun runStyle(run: Int): Long = runStyles[run]

    fun combiningAt(col: Int): String? = combining?.get(col)

    val plainText: String by lazy(LazyThreadSafetyMode.PUBLICATION) { buildText(0, cellCount) }

    /** Style runs as spans for selection, accessibility and the legacy test surface. */
    val spans: List<VtSpan> by
        lazy(LazyThreadSafetyMode.PUBLICATION) {
            if (cellCount == 0) {
                emptyList()
            } else {
                List(runStarts.size) { run ->
                    VtSpan(
                        buildText(runStart(run), runEnd(run)),
                        VtStyleBits.toStyle(runStyles[run]),
                    )
                }
            }
        }

    private fun buildText(from: Int, to: Int): String {
        if (asciiOnly) {
            val chars = CharArray(to - from)
            for (i in from until to) {
                chars[i - from] = cps[i].toChar()
            }
            return String(chars)
        }
        val sb = StringBuilder(to - from)
        for (i in from until to) {
            val cp = cps[i]
            if (cp == WIDE_TRAIL_CP) {
                continue
            }
            sb.appendCodePoint(cp)
            combining?.get(i)?.let { sb.append(it) }
        }
        return sb.toString()
    }

    override fun toString(): String = "VtLine(id=$id, text=$plainText)"

    companion object {
        const val WIDE_TRAIL_CP = 0

        private val EMPTY_INTS = IntArray(0)
        private val EMPTY_LONGS = LongArray(0)

        fun empty(id: Long, isSoftWrapped: Boolean = false): VtLine =
            VtLine(
                id,
                EMPTY_INTS,
                0,
                EMPTY_INTS,
                EMPTY_LONGS,
                null,
                isSoftWrapped,
                asciiOnly = true,
            )

        /** Builds a line from plain text with one style; test and demo helper. */
        fun of(id: Long, text: String, style: VtStyle = VtStyle.DEFAULT): VtLine {
            val cps = text.codePoints().toArray()
            if (cps.isEmpty()) {
                return empty(id)
            }
            val ascii = cps.all { it in 0x20..0x7E }
            return VtLine(
                id = id,
                cps = cps,
                cellCount = cps.size,
                runStarts = intArrayOf(0),
                runStyles = longArrayOf(VtStyleBits.fromStyle(style)),
                combining = null,
                asciiOnly = ascii,
            )
        }
    }
}

/**
 * Immutable windowed view of the terminal published by the `rex-vt` worker.
 *
 * [lines] holds at most the trailing window (200 by default) of the engine's ring; [totalLines] and
 * [windowStart] let the UI ask for a wider window when the user scrolls up.
 */
@Immutable
data class VtSnapshot(
    val lines: List<VtLine> = emptyList(),
    val cols: Int = 120,
    val rows: Int = 40,
    val cursorX: Int = 0,
    /** Cursor row relative to [lines]; `-1` when the cursor sits outside the window. */
    val cursorY: Int = 0,
    val cursorVisible: Boolean = true,
    val altScreen: Boolean = false,
    val mode2004: Boolean = true,
    val resetToken: Long = 0,
    val version: Long = 0,
    val totalLines: Int = lines.size,
    val windowStart: Int = 0,
    val historyLines: Int? = null,
    val hasMoreHistory: Boolean = false,
) {
    val hasMoreLocal: Boolean
        get() = windowStart > 0
}

/**
 * Resolves 16-color theme palette, xterm 256-color palette (6x6x6 cube + grayscale ramp), and
 * 24-bit truecolor into Compose [Color] values.
 */
object VtPalette {
    private val CUBE_LEVELS = intArrayOf(0, 95, 135, 175, 215, 255)

    fun resolve(color: VtColor, colors: RexColors, defaultColor: Color): Color =
        when (color) {
            VtColor.Default -> defaultColor
            is VtColor.Indexed -> resolveIndexed(color.index, colors, defaultColor)
            is VtColor.TrueColor ->
                Color(
                    red = color.r.coerceIn(0, 255),
                    green = color.g.coerceIn(0, 255),
                    blue = color.b.coerceIn(0, 255),
                )
        }

    fun resolveIndexed(index: Int, colors: RexColors, defaultColor: Color): Color {
        if (index < 0 || index > 255) {
            return defaultColor
        }
        if (index < 16) {
            return colors.ansi16[index]
        }
        if (index < 232) {
            val offset = index - 16
            val r = CUBE_LEVELS[offset / 36]
            val g = CUBE_LEVELS[(offset % 36) / 6]
            val b = CUBE_LEVELS[offset % 6]
            return Color(red = r, green = g, blue = b)
        }
        val gray = 8 + (index - 232) * 10
        return Color(red = gray, green = gray, blue = gray)
    }

    /** Packed-bits variant used by the canvas renderer: returns an ARGB int, no allocation. */
    fun resolveArgb(mode: Int, value: Int, colors: RexColors, defaultArgb: Int): Int =
        when (mode) {
            VtStyleBits.MODE_INDEXED -> indexedArgb(value, colors)
            VtStyleBits.MODE_TRUE -> (0xFF shl 24) or (value and 0xFFFFFF)
            else -> defaultArgb
        }

    private fun indexedArgb(index: Int, colors: RexColors): Int {
        if (index < 16) {
            return colors.ansi16[index].toArgb()
        }
        if (index < 232) {
            val offset = index - 16
            val r = CUBE_LEVELS[offset / 36]
            val g = CUBE_LEVELS[(offset % 36) / 6]
            val b = CUBE_LEVELS[offset % 6]
            return (0xFF shl 24) or (r shl 16) or (g shl 8) or b
        }
        val gray = 8 + (index - 232) * 10
        return (0xFF shl 24) or (gray shl 16) or (gray shl 8) or gray
    }

    fun toAnnotatedString(line: VtLine, colors: RexColors): AnnotatedString {
        if (line.cellCount == 0) {
            return AnnotatedString("")
        }
        return buildAnnotatedString {
            for (span in line.spans) {
                val style = span.style
                val baseFg =
                    if (style.bold && style.fg is VtColor.Indexed && style.fg.index in 0..7) {
                        resolveIndexed(style.fg.index + 8, colors, colors.termFg)
                    } else {
                        resolve(style.fg, colors, colors.termFg)
                    }
                val baseBg =
                    if (style.bg == VtColor.Default) {
                        Color.Unspecified
                    } else {
                        resolve(style.bg, colors, colors.termBg)
                    }

                val effectiveFg =
                    if (style.inverse) {
                        if (baseBg == Color.Unspecified) colors.termBg else baseBg
                    } else {
                        baseFg
                    }
                val effectiveBg = if (style.inverse) baseFg else baseBg
                val finalFg = if (style.dim) effectiveFg.copy(alpha = 0.62f) else effectiveFg

                val decoration =
                    when {
                        style.underline && style.strikethrough ->
                            TextDecoration.combine(
                                listOf(TextDecoration.Underline, TextDecoration.LineThrough),
                            )
                        style.underline -> TextDecoration.Underline
                        style.strikethrough -> TextDecoration.LineThrough
                        else -> null
                    }

                val isPlain =
                    finalFg == colors.termFg &&
                        effectiveBg == Color.Unspecified &&
                        !style.bold &&
                        !style.italic &&
                        decoration == null

                if (isPlain) {
                    append(span.text)
                } else {
                    pushStyle(
                        SpanStyle(
                            color = finalFg,
                            background = effectiveBg,
                            fontWeight = if (style.bold) FontWeight.SemiBold else null,
                            fontStyle = if (style.italic) FontStyle.Italic else null,
                            textDecoration = decoration,
                        ),
                    )
                    append(span.text)
                    pop()
                }
            }
        }
    }
}
