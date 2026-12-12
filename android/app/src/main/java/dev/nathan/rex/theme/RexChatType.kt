package dev.nathan.rex.theme

import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import dev.nathan.rex.R
import kotlin.math.roundToInt

/**
 * Type for the Stream: a chat read at arm's length, so it is larger and airier than the rest of the
 * app, which is dense on purpose. The sizes are measured from the Claude app's chat.
 *
 * The face is Figtree (SIL Open Font License, `android/licenses/Figtree-OFL.txt`). It is one
 * variable file; every weight is listed so the system's bold-text setting, which asks for a heavier
 * weight than the style names, finds one.
 */
object RexChatType {
    private val weights = listOf(300, 400, 500, 600, 700, 800, 900)

    val family = FontFamily(weights.map(::figtree))

    /** The file's own default is its lightest weight, so each entry sets the axis itself. */
    @OptIn(ExperimentalTextApi::class)
    private fun figtree(weight: Int): Font =
        Font(
            resId = R.font.figtree,
            weight = FontWeight(weight),
            variationSettings = FontVariation.Settings(FontVariation.weight(weight)),
        )

    val body: TextStyle
        @Composable @ReadOnlyComposable get() = chat(size = 18.sp, lineHeight = 28.8.sp)

    val h1: TextStyle
        @Composable
        @ReadOnlyComposable
        get() = chat(size = 24.sp, lineHeight = 33.sp, weight = FontWeight.Bold)

    val h2: TextStyle
        @Composable
        @ReadOnlyComposable
        get() = chat(size = 21.sp, lineHeight = 30.sp, weight = FontWeight.Bold)

    val h3: TextStyle
        @Composable
        @ReadOnlyComposable
        get() = chat(size = 18.sp, lineHeight = 28.8.sp, weight = FontWeight.Bold)

    /** Table cells and thinking: the same face, a step down. */
    val small: TextStyle
        @Composable @ReadOnlyComposable get() = chat(size = 15.5.sp, lineHeight = 24.sp)

    /** The line under the newest text: what the agent is doing, and for how long. */
    val meta: TextStyle
        @Composable @ReadOnlyComposable get() = chat(size = 14.sp, lineHeight = 20.sp)

    val code: TextStyle
        @Composable
        @ReadOnlyComposable
        get() = chat(size = 14.sp, lineHeight = 20.sp, fontFamily = FontFamily.Monospace)

    val codeLabel: TextStyle
        @Composable
        @ReadOnlyComposable
        get() =
            chat(
                size = 13.sp,
                lineHeight = 20.sp,
                weight = FontWeight.SemiBold,
                fontFamily = FontFamily.Monospace,
            )

    /** Inline code, relative to the text it sits in so it scales inside a heading. */
    val inlineCodeSize = 0.9.em

    /** The room inside each end of an inline code chip: a narrow space, set smaller still. */
    val inlineCodeRoomSize = 0.7.em

    val blockGap = 16.dp
    val listItemGap = 4.dp
    val listIndent = 24.dp
    val bulletSize = 8.dp
    val sideMargin = 16.dp

    /** The height of one line of a chat [style], whose line height is a ratio of its size. */
    fun lineHeightOf(style: TextStyle, density: Density): Dp =
        with(density) { style.fontSize.toDp() * style.lineHeight.value }

    /**
     * At a system font scale of 1.15 Claude's body is 19.8dp on 29dp lines: 18sp and 28.8sp, each
     * converted on its own. Compose instead keeps a line height in step with its font, which sets
     * those lines 77px apart where Claude's are 70px. So the line height is converted here and
     * handed over as a ratio, with a floor for font scales large enough to close the lines up.
     *
     * The everyday weight is Medium: with his bold-text setting on top it lands where Claude's body
     * does.
     *
     * Lines keep their full height above the first and below the last, as on a web page, so the gap
     * between two blocks is the same whatever they are.
     */
    @Composable
    @ReadOnlyComposable
    private fun chat(
        size: TextUnit,
        lineHeight: TextUnit,
        weight: FontWeight = FontWeight.Medium,
        fontFamily: FontFamily = family,
    ): TextStyle {
        val ratio =
            with(LocalDensity.current) {
                // Compose rounds a line up to whole pixels, so aim a hair under the pixel wanted.
                val linePx = lineHeight.toPx().roundToInt() - 0.01f

                linePx / size.toPx()
            }

        return TextStyle(
            fontFamily = fontFamily,
            fontSize = size,
            fontWeight = weight,
            letterSpacing = if (fontFamily == family) FIGTREE_TRACKING else TextUnit.Unspecified,
            lineHeight = ratio.coerceAtLeast(MIN_LINE_RATIO).em,
            lineHeightStyle = FULL_LINES,
        )
    }

    private const val MIN_LINE_RATIO = 1.3f

    /**
     * Figtree sets about 2% narrower than Claude's face at the same height. This makes up the
     * difference, so a line breaks where Claude's does.
     */
    private val FIGTREE_TRACKING = 0.015.em

    private val FULL_LINES =
        LineHeightStyle(
            alignment = LineHeightStyle.Alignment.Center,
            trim = LineHeightStyle.Trim.None,
        )
}
