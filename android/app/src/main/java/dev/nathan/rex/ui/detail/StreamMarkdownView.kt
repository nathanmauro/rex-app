package dev.nathan.rex.ui.detail

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.nathan.rex.state.MdBlock
import dev.nathan.rex.state.MdListItem
import dev.nathan.rex.state.StreamMarkdown
import dev.nathan.rex.theme.RexChatType
import dev.nathan.rex.theme.RexColors
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.ui.components.RexIcons

/** A chat turn's Markdown, laid out as blocks a comfortable gap apart. */
@Composable
internal fun MarkdownBody(
    text: String,
    onCopiedToast: (String) -> Unit,
    modifier: Modifier = Modifier,
    style: TextStyle = RexChatType.body,
    textColor: Color = RexThemeTokens.colors.text,
) {
    val blocks = remember(text) { StreamMarkdown.parseBlocks(text) }

    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(RexChatType.blockGap),
    ) {
        for (block in blocks) {
            when (block) {
                is MdBlock.Paragraph -> InlineText(block.text, style, textColor)

                is MdBlock.Heading -> InlineText(block.text, headingStyle(block.level), textColor)

                is MdBlock.ItemList -> ItemList(block.items, style, textColor)

                is MdBlock.CodeFence -> CodeCard(block.lang, block.code, onCopiedToast)

                is MdBlock.Quote -> QuoteBlock(block.text, style)

                is MdBlock.Table -> TableCard(block)

                MdBlock.Rule -> RuleLine()
            }
        }
    }
}

@Composable
private fun headingStyle(level: Int): TextStyle =
    when (level) {
        1 -> RexChatType.h1
        2 -> RexChatType.h2
        else -> RexChatType.h3
    }

@Composable
private fun ItemList(items: List<MdListItem>, style: TextStyle, textColor: Color) {
    val lineHeight = RexChatType.lineHeightOf(style, LocalDensity.current)
    val longestNumber = items.maxOf { it.number?.length ?: 0 }
    val numberWidth = maxOf(NUMBER_MIN_WIDTH, NUMBER_CHAR_WIDTH * longestNumber + NUMBER_GAP)

    Column(verticalArrangement = Arrangement.spacedBy(RexChatType.listItemGap)) {
        for (item in items) {
            Row(modifier = Modifier.fillMaxWidth()) {
                Spacer(Modifier.width(RexChatType.listIndent * item.depth))

                if (item.number == null) {
                    BulletMark(item.depth, lineHeight, textColor)
                } else {
                    Text(
                        text = item.number,
                        style = style,
                        color = textColor,
                        textAlign = TextAlign.End,
                        softWrap = false,
                        modifier = Modifier.width(numberWidth).padding(end = NUMBER_GAP),
                    )
                }

                InlineText(item.text, style, textColor, modifier = Modifier.weight(1f))
            }
        }
    }
}

/** A dot centred on the item's first line; a ring below the top level. */
@Composable
private fun BulletMark(depth: Int, lineHeight: Dp, color: Color) {
    Box(
        modifier = Modifier.width(RexChatType.listIndent).height(lineHeight),
        contentAlignment = Alignment.CenterStart,
    ) {
        val dot = Modifier.padding(start = BULLET_INSET).size(RexChatType.bulletSize)

        if (depth == 0) {
            Box(dot.clip(CircleShape).background(color))
        } else {
            Box(dot.padding(1.dp).border(1.5.dp, color, CircleShape))
        }
    }
}

@Composable
private fun QuoteBlock(text: String, style: TextStyle) {
    val colors = RexThemeTokens.colors

    Row(modifier = Modifier.fillMaxWidth().height(IntrinsicSize.Min)) {
        Box(
            Modifier.width(3.dp)
                .fillMaxHeight()
                .clip(RoundedCornerShape(2.dp))
                .background(colors.border),
        )

        InlineText(text, style, colors.textDim, modifier = Modifier.padding(start = 13.dp))
    }
}

@Composable
private fun RuleLine() {
    Box(
        Modifier.fillMaxWidth().height(RexSizes.hairline).background(RexThemeTokens.colors.border),
    )
}

/**
 * Inline Markdown as one text block. Code is drawn as a rounded chip behind its characters, which a
 * plain background span cannot do: that one is square and hugs the glyphs.
 */
@Composable
internal fun InlineText(
    text: String,
    style: TextStyle,
    color: Color,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val annotated = remember(text, colors.themeId) { inlineAnnotated(text, colors) }
    var layout by remember { mutableStateOf<TextLayoutResult?>(null) }

    Text(
        text = annotated,
        style = style,
        color = color,
        onTextLayout = { layout = it },
        modifier =
            modifier.drawBehind {
                val measured = layout ?: return@drawBehind

                // A layout from before the text changed would index past its end.
                if (measured.layoutInput.text.length != annotated.length) {
                    return@drawBehind
                }

                for (chip in annotated.getStringAnnotations(CHIP_TAG, 0, annotated.length)) {
                    drawChip(measured, chip.start, chip.end, colors.bgElevated, colors.border)
                }
            },
    )
}

private fun inlineAnnotated(text: String, colors: RexColors): AnnotatedString {
    val spans = StreamMarkdown.parseInline(text)
    val linkStyle =
        TextLinkStyles(SpanStyle(color = colors.accent, textDecoration = TextDecoration.Underline))

    return buildAnnotatedString {
        for (span in spans) {
            if (span.code) {
                appendChip(span.text, colors.accent)
                continue
            }

            val spanStyle =
                SpanStyle(
                    fontWeight = if (span.bold) FontWeight.Bold else null,
                    fontStyle = if (span.italic) FontStyle.Italic else null,
                    textDecoration = if (span.strike) TextDecoration.LineThrough else null,
                    color = if (span.bold) colors.textStrong else Color.Unspecified,
                )

            pushStyle(spanStyle)

            if (span.link != null) {
                withLink(LinkAnnotation.Url(span.link, linkStyle)) { append(span.text) }
            } else {
                append(span.text)
            }

            pop()
        }
    }
}

/**
 * The chip's padding is real text, a sliver of room each side of the code, so the words around it
 * keep the spacing their author gave them and a chip that starts a line starts at its edge.
 */
private fun AnnotatedString.Builder.appendChip(code: String, codeColor: Color) {
    val start = length
    val room = SpanStyle(fontSize = RexChatType.inlineCodeRoomSize)
    val mono =
        SpanStyle(
            fontFamily = FontFamily.Monospace,
            fontSize = RexChatType.inlineCodeSize,
            color = codeColor,
        )

    withStyle(room) { append(CHIP_ROOM) }
    withStyle(mono) { append(code) }
    withStyle(room) { append(CHIP_ROOM) }

    addStringAnnotation(CHIP_TAG, "", start, length)
}

private fun DrawScope.drawChip(
    layout: TextLayoutResult,
    start: Int,
    end: Int,
    fill: Color,
    outline: Color,
) {
    if (end <= start) {
        return
    }

    val wrapPad = CHIP_WRAP_PAD.toPx()
    val radius = CornerRadius(CHIP_RADIUS.toPx())
    val stroke = Stroke(width = RexSizes.hairline.toPx())

    // Code that wraps gets one chip per line it touches.
    for (line in layout.getLineForOffset(start)..layout.getLineForOffset(end - 1)) {
        val from = maxOf(start, layout.getLineStart(line))
        val to = minOf(end, layout.getLineEnd(line, visibleEnd = true))

        if (to <= from) {
            continue
        }

        val left = layout.getHorizontalPosition(from, usePrimaryDirection = true)

        // At a line's end the next offset belongs to the line below.
        val right =
            if (to >= layout.getLineEnd(line, visibleEnd = true)) {
                layout.getLineRight(line)
            } else {
                layout.getHorizontalPosition(to, usePrimaryDirection = true)
            }

        // Where the code runs on from or onto another line, that edge has no room of its own.
        val padLeft = if (from == start) 0f else wrapPad
        val padRight = if (to == end) 0f else wrapPad

        val top = layout.getLineTop(line)
        val height = layout.getLineBottom(line) - top
        val inset = height * CHIP_LINE_INSET
        val origin = Offset(left - padLeft, top + inset)
        val size = Size(right - left + padLeft + padRight, height - 2 * inset)

        drawRoundRect(color = fill, topLeft = origin, size = size, cornerRadius = radius)
        drawRoundRect(
            color = outline,
            topLeft = origin,
            size = size,
            cornerRadius = radius,
            style = stroke,
        )
    }
}

/** Fenced code: a card with a label row, copy and wrap, and the code scrolling sideways. */
@Composable
private fun CodeCard(lang: String, code: String, onCopiedToast: (String) -> Unit) {
    val colors = RexThemeTokens.colors
    val clipboard = LocalClipboardManager.current
    val shape = RoundedCornerShape(CARD_RADIUS)
    var wrap by remember { mutableStateOf(false) }

    Column(
        modifier =
            Modifier.fillMaxWidth()
                .clip(shape)
                .background(colors.bgPanel)
                .border(RexSizes.hairline, colors.border, shape),
    ) {
        Row(
            modifier =
                Modifier.fillMaxWidth().height(CARD_HEADER).padding(start = 16.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = lang.ifBlank { "code" }.replaceFirstChar(Char::uppercaseChar),
                style = RexChatType.codeLabel,
                color = colors.textDim,
            )

            Spacer(Modifier.weight(1f))

            CardIcon(RexIcons.ContentCopy, "Copy code", colors.textDim) {
                clipboard.setText(AnnotatedString(code))
                onCopiedToast("Copied code block")
            }

            CardIcon(
                icon = RexIcons.WrapText,
                label = if (wrap) "Scroll long lines" else "Wrap long lines",
                tint = if (wrap) colors.accent else colors.textDim,
            ) {
                wrap = !wrap
            }
        }

        RuleLine()

        val scroll = if (wrap) Modifier else Modifier.horizontalScroll(rememberScrollState())

        Box(modifier = Modifier.fillMaxWidth().then(scroll).padding(16.dp)) {
            Text(text = code, style = RexChatType.code, color = colors.termFg, softWrap = wrap)
        }
    }
}

@Composable
private fun CardIcon(icon: ImageVector, label: String, tint: Color, onClick: () -> Unit) {
    Box(
        modifier = Modifier.size(CARD_HEADER).clip(CircleShape).clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = label,
            tint = tint,
            modifier = Modifier.size(18.dp),
        )
    }
}

/** A pipe table. Columns are as wide as their widest cell, up to a limit, and it scrolls. */
@Composable
private fun TableCard(table: MdBlock.Table) {
    val colors = RexThemeTokens.colors
    val shape = RoundedCornerShape(CARD_RADIUS)
    val rows = listOf(table.header) + table.rows
    val columns = rows.maxOf { it.size }

    val bodyStyle = RexChatType.small
    val headerStyle = bodyStyle.copy(fontWeight = FontWeight.Bold)
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current

    val widths =
        remember(table, colors.themeId, bodyStyle, density) {
            List(columns) { column ->
                val widest =
                    rows.indices.maxOf { row ->
                        val cell = inlineAnnotated(rows[row].getOrNull(column).orEmpty(), colors)
                        val style = if (row == 0) headerStyle else bodyStyle

                        measurer.measure(cell, style, softWrap = false).size.width
                    }

                // A dp of slack, so rounding never wraps a cell that fits.
                val fitted = with(density) { widest.toDp() } + CELL_PAD_X * 2 + 1.dp

                fitted.coerceIn(CELL_MIN_WIDTH, CELL_MAX_WIDTH)
            }
        }

    Column(
        modifier =
            Modifier.clip(shape)
                .border(RexSizes.hairline, colors.border, shape)
                .horizontalScroll(rememberScrollState()),
    ) {
        rows.forEachIndexed { index, row ->
            val isHeader = index == 0
            val style = if (isHeader) headerStyle else bodyStyle

            if (index > 0) {
                Box(
                    Modifier.width(widths.fold(0.dp) { sum, width -> sum + width })
                        .height(RexSizes.hairline)
                        .background(colors.border),
                )
            }

            Row(
                modifier = Modifier.background(if (isHeader) colors.bgPanel else Color.Transparent),
            ) {
                for (column in 0 until columns) {
                    InlineText(
                        text = row.getOrNull(column).orEmpty(),
                        style = style,
                        color = if (isHeader) colors.textStrong else colors.text,
                        modifier =
                            Modifier.width(widths[column])
                                .padding(horizontal = CELL_PAD_X, vertical = 8.dp),
                    )
                }
            }
        }
    }
}

private const val CHIP_TAG = "chip"

/** A narrow no-break space: room for the chip's edge that never becomes a line break. */
private const val CHIP_ROOM = " "

/** How much of the line's height the chip leaves clear above and below itself. */
private const val CHIP_LINE_INSET = 0.07f

private val CHIP_WRAP_PAD = 3.dp
private val CHIP_RADIUS = 6.dp
private val CARD_RADIUS = 10.dp
private val CARD_HEADER = 40.dp
private val BULLET_INSET = 10.dp
private val NUMBER_MIN_WIDTH = 30.dp
private val NUMBER_CHAR_WIDTH = 11.dp
private val NUMBER_GAP = 6.dp
private val CELL_PAD_X = 12.dp
private val CELL_MIN_WIDTH = 64.dp
private val CELL_MAX_WIDTH = 240.dp
