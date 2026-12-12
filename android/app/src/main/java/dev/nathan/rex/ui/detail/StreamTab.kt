package dev.nathan.rex.ui.detail

import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.BlockActivity
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.TranscriptToolCall
import dev.nathan.rex.model.TranscriptTurn
import dev.nathan.rex.state.StreamStatus
import dev.nathan.rex.theme.RexChatType
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.RexIcons
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * The session read as a chat: the agent's text set large and plain on the page, the user's turns in
 * a bubble, thinking and tool calls folded to a line each, and while the agent works, the line it
 * shows in its own terminal ("Pontificating… 2m 13s") under the newest text.
 *
 * The list stays on the newest text until the reader scrolls away, then leaves them where they are
 * and offers a way back down.
 */
@Composable
internal fun StreamTab(
    block: BlockSummary,
    turns: List<TranscriptTurn>,
    supportsTranscripts: Boolean,
    extraBottomPaddingDp: Int,
    jumpBottomPaddingDp: Int,
    onSwitchTerminal: () -> Unit,
    onCopiedToast: (String) -> Unit,
) {
    if (!supportsTranscripts || (!block.hasTranscript && turns.isEmpty())) {
        NoTranscript(supportsTranscripts, onSwitchTerminal)
        return
    }

    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val expanded = remember(block.blockId) { mutableStateMapOf<String, Boolean>() }
    val working = block.state == BlockState.WORKING

    // One past the last row: a mark at the very end, so "go to it" always means the bottom.
    val endIndex = turns.size + if (working) 1 else 0

    var following by remember(block.blockId) { mutableStateOf(true) }

    // Only the reader's own scrolling decides whether the list follows; new text arriving under a
    // list that is following must not look like the reader left.
    LaunchedEffect(listState) {
        var wasScrolling = false

        snapshotFlow { listState.isScrollInProgress }
            .collect { scrolling ->
                if (wasScrolling && !scrolling) {
                    following = !listState.canScrollForward
                }

                wasScrolling = scrolling
            }
    }

    val newest = turns.lastOrNull()
    val growth = StreamStatus.growthKey(turns.size, newest, working, block.activity?.verb)

    LaunchedEffect(block.blockId, growth, extraBottomPaddingDp) {
        if (following && turns.isNotEmpty()) {
            listState.scrollToItem(endIndex)
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize(),
            contentPadding =
                PaddingValues(
                    start = RexChatType.sideMargin,
                    end = RexChatType.sideMargin,
                    top = RexChatType.blockGap,
                    bottom = extraBottomPaddingDp.dp,
                ),
            verticalArrangement = Arrangement.spacedBy(RexChatType.blockGap),
        ) {
            itemsIndexed(items = turns, key = { _, turn -> turn.turnId }) { index, turn ->
                if (turn.role == "user") {
                    UserTurn(turn, expanded)
                } else {
                    AgentTurn(
                        turn = turn,
                        endsReply = StreamStatus.endsReply(turns, index, working),
                        expanded = expanded,
                        onCopiedToast = onCopiedToast,
                    )
                }
            }

            if (working) {
                item(key = "activity") { ActivityLine(block.activity) }
            }

            item(key = "end") { Spacer(Modifier.height(1.dp)) }
        }

        if (!following && listState.canScrollForward) {
            JumpToLatest(
                modifier =
                    Modifier.align(Alignment.BottomCenter).padding(bottom = jumpBottomPaddingDp.dp),
                onClick = {
                    following = true
                    scope.launch { listState.animateScrollToItem(endIndex) }
                },
            )
        }
    }
}

@Composable
private fun NoTranscript(supportsTranscripts: Boolean, onSwitchTerminal: () -> Unit) {
    val colors = RexThemeTokens.colors

    Column(
        modifier = Modifier.fillMaxSize().padding(28.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            text =
                if (!supportsTranscripts) {
                    "Stream transcript requires Bridge mode"
                } else {
                    "Shell pane — no chat transcript"
                },
            style = RexType.fsMdMedium,
            color = colors.textStrong,
        )

        Spacer(Modifier.height(6.dp))

        Text(
            text = "Live ANSI output is available in Terminal (Watch mode, zero Mac resize).",
            style = RexType.fsSm,
            color = colors.textDim,
        )

        Spacer(Modifier.height(14.dp))

        Surface(
            onClick = onSwitchTerminal,
            shape = RoundedCornerShape(RexRadii.md),
            color = colors.accentTint,
            border = BorderStroke(RexSizes.hairline, colors.accent.copy(alpha = 0.5f)),
            modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
        ) {
            Box(
                modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text("Open Terminal", style = RexType.fsSmMedium, color = colors.accent)
            }
        }
    }
}

/** What the user sent: a bubble on the right, folded when it is a wall of pasted text. */
@Composable
private fun UserTurn(turn: TranscriptTurn, expanded: MutableMap<String, Boolean>) {
    val colors = RexThemeTokens.colors
    val key = "user:" + turn.turnId
    val open = expanded[key] == true
    var overflows by remember(turn.turnId) { mutableStateOf(false) }
    val sent = remember(turn.text) { StreamStatus.sent(turn.text) }

    Box(modifier = Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
        Column(
            modifier =
                Modifier.widthIn(max = USER_BUBBLE_MAX_WIDTH)
                    .clip(RoundedCornerShape(USER_BUBBLE_RADIUS))
                    .background(colors.bgElevated)
                    .clickable(enabled = overflows || open) { expanded[key] = !open }
                    .padding(horizontal = 16.dp, vertical = 10.dp),
        ) {
            if (sent.from != null) {
                Text(
                    text = "from " + sent.from,
                    style = RexChatType.meta,
                    color = colors.textDim,
                    modifier = Modifier.padding(bottom = 2.dp),
                )
            }

            SelectionContainer {
                Text(
                    text = sent.text,
                    style = RexChatType.body,
                    color = colors.textStrong,
                    maxLines = if (open) Int.MAX_VALUE else USER_FOLDED_LINES,
                    overflow = TextOverflow.Ellipsis,
                    onTextLayout = { overflows = it.hasVisualOverflow },
                )
            }

            if (overflows || open) {
                Text(
                    text = if (open) "Show less" else "Show more",
                    style = RexChatType.meta.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.accent,
                    modifier = Modifier.padding(top = 6.dp),
                )
            }
        }
    }
}

/** One message from the agent: its thinking, then what it said, then the tools it called. */
@Composable
private fun AgentTurn(
    turn: TranscriptTurn,
    endsReply: Boolean,
    expanded: MutableMap<String, Boolean>,
    onCopiedToast: (String) -> Unit,
) {
    val colors = RexThemeTokens.colors
    val clipboard = LocalClipboardManager.current

    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(TURN_PART_GAP),
    ) {
        if (turn.hasThinking) {
            val key = "thinking:" + turn.turnId
            val open = expanded[key] == true

            ThinkingLine(
                turn = turn,
                open = open,
                onToggle = { expanded[key] = !open },
            )
        }

        if (turn.text.isNotBlank()) {
            SelectionContainer {
                MarkdownBody(text = turn.text, onCopiedToast = onCopiedToast)
            }
        }

        if (turn.tools.isNotEmpty()) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                for (tool in turn.tools) {
                    val open = expanded[tool.toolId] == true

                    ToolLine(
                        tool = tool,
                        open = open,
                        onToggle = { expanded[tool.toolId] = !open },
                    )
                }
            }
        }

        if (endsReply && turn.text.isNotBlank()) {
            Box(
                modifier =
                    Modifier.size(REPLY_ACTION_SIZE).clip(CircleShape).clickable {
                        clipboard.setText(AnnotatedString(turn.text))
                        onCopiedToast("Copied reply")
                    },
                contentAlignment = Alignment.CenterStart,
            ) {
                Icon(
                    imageVector = RexIcons.ContentCopy,
                    contentDescription = "Copy reply",
                    tint = colors.textDim,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
    }
}

/**
 * The model's thinking, folded to "Thought for 4s". It opens when the transcript kept the text;
 * often it keeps only how long the thinking took.
 */
@Composable
private fun ThinkingLine(turn: TranscriptTurn, open: Boolean, onToggle: () -> Unit) {
    val colors = RexThemeTokens.colors
    val text = turn.thinking.orEmpty().trim()
    val live = StreamStatus.isThinkingNow(turn)

    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(
            modifier =
                Modifier.clip(RoundedCornerShape(RexRadii.sm))
                    .clickable(enabled = text.isNotEmpty(), onClick = onToggle),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                text = StreamStatus.thinkingLabel(turn),
                style = RexChatType.small.copy(fontWeight = FontWeight.Medium),
                color = colors.textDim,
                modifier = if (live) Modifier.alpha(pulse()) else Modifier,
            )

            if (text.isNotEmpty()) {
                Icon(
                    imageVector = if (open) RexIcons.ExpandLess else RexIcons.ExpandMore,
                    contentDescription = if (open) "Hide thinking" else "Show thinking",
                    tint = colors.textDim,
                    modifier = Modifier.size(18.dp),
                )
            }
        }

        if (open && text.isNotEmpty()) {
            val rule = colors.border

            SelectionContainer {
                MarkdownBody(
                    text = text,
                    onCopiedToast = {},
                    style = RexChatType.small,
                    textColor = colors.textDim,
                    modifier =
                        Modifier.drawBehind {
                                drawLine(
                                    color = rule,
                                    start = Offset(1.dp.toPx(), 0f),
                                    end = Offset(1.dp.toPx(), size.height),
                                    strokeWidth = 2.dp.toPx(),
                                    cap = StrokeCap.Round,
                                )
                            }
                            .padding(start = 14.dp),
                )
            }
        }
    }
}

/** A tool call, one line: how it went, what it was, and its output on a tap. */
@Composable
private fun ToolLine(tool: TranscriptToolCall, open: Boolean, onToggle: () -> Unit) {
    val colors = RexThemeTokens.colors
    val output = tool.outputPreview.orEmpty()
    val dot =
        when (tool.status) {
            "running" -> colors.statusWorking
            "error" -> colors.statusError
            "blocked" -> colors.statusBlocked
            else -> colors.statusDone
        }

    Column(
        modifier =
            Modifier.fillMaxWidth()
                .clip(RoundedCornerShape(TOOL_RADIUS))
                .background(colors.bgPanel)
                .clickable(enabled = output.isNotBlank(), onClick = onToggle)
                .padding(horizontal = 12.dp, vertical = 9.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(Modifier.size(7.dp).clip(CircleShape).background(dot))

            Text(
                text = tool.name,
                style = RexType.fsSmMono.copy(fontWeight = FontWeight.SemiBold),
                color = colors.textStrong,
            )

            Text(
                text = tool.summary,
                style = RexType.fsSmMono,
                color = colors.textDim,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )

            if (output.isNotBlank()) {
                Icon(
                    imageVector = if (open) RexIcons.ExpandLess else RexIcons.ExpandMore,
                    contentDescription = if (open) "Hide output" else "Show output",
                    tint = colors.textDim,
                    modifier = Modifier.size(16.dp),
                )
            }
        }

        if (open && output.isNotBlank()) {
            SelectionContainer {
                Text(text = output, style = RexType.fsSmMono, color = colors.text)
            }
        }
    }
}

/**
 * What the agent is doing right now, in its own words when the bridge can read them. The clock runs
 * here, from the moment the work began, so it ticks every second without a message each.
 */
@Composable
private fun ActivityLine(activity: BlockActivity?) {
    val colors = RexThemeTokens.colors
    val since = activity?.sinceMs

    val now by
        produceState(System.currentTimeMillis(), since) {
            while (since != null) {
                value = System.currentTimeMillis()
                delay(1_000)
            }
        }

    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        WorkingSpark(colors.statusWorking)

        Text(
            text = StreamStatus.activityVerb(activity),
            style = RexChatType.body.copy(fontWeight = FontWeight.Medium),
            color = colors.statusWorking,
            modifier = Modifier.alpha(pulse()),
        )

        val detail = StreamStatus.activityDetail(activity, now)

        if (detail.isNotEmpty()) {
            Text(
                text = detail,
                style = RexChatType.meta,
                color = colors.textDim,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

/** The agent's spinner: a six-armed spark, turning. Drawn, so no font has to carry the glyph. */
@Composable
private fun WorkingSpark(color: Color) {
    val turn by
        rememberInfiniteTransition(label = "spark")
            .animateFloat(
                initialValue = 0f,
                targetValue = 60f,
                animationSpec = infiniteRepeatable(tween(900, easing = LinearEasing)),
                label = "spark-turn",
            )

    Canvas(modifier = Modifier.size(18.dp)) {
        val arm = size.minDimension / 2
        val stroke = 2.2.dp.toPx()

        rotate(turn) {
            for (spoke in 0 until 3) {
                rotate(spoke * 60f) {
                    drawLine(
                        color = color,
                        start = Offset(center.x, center.y - arm),
                        end = Offset(center.x, center.y + arm),
                        strokeWidth = stroke,
                        cap = StrokeCap.Round,
                    )
                }
            }
        }
    }
}

/** A slow breath for text that stands for work still going on. */
@Composable
private fun pulse(): Float {
    val alpha by
        rememberInfiniteTransition(label = "pulse")
            .animateFloat(
                initialValue = 1f,
                targetValue = 0.55f,
                animationSpec = infiniteRepeatable(tween(1_100), RepeatMode.Reverse),
                label = "pulse-alpha",
            )

    return alpha
}

@Composable
private fun JumpToLatest(modifier: Modifier, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors

    Surface(
        onClick = onClick,
        shape = CircleShape,
        color = colors.bgElevated,
        border = BorderStroke(RexSizes.hairline, colors.border),
        shadowElevation = 6.dp,
        modifier = modifier.size(RexSizes.touchTargetMin),
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = RexIcons.ArrowDownward,
                contentDescription = "Jump to the latest",
                tint = colors.textStrong,
                modifier = Modifier.size(20.dp),
            )
        }
    }
}

private const val USER_FOLDED_LINES = 8

private val USER_BUBBLE_MAX_WIDTH = 340.dp
private val USER_BUBBLE_RADIUS = 20.dp
private val TURN_PART_GAP = 12.dp
private val TOOL_RADIUS = 10.dp
private val REPLY_ACTION_SIZE = 36.dp
