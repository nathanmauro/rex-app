package dev.nathan.rex.ui.detail

import android.os.SystemClock
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import dev.nathan.rex.state.BarKey
import dev.nathan.rex.state.KEY_BAR_PAGES
import dev.nathan.rex.state.ModifierHold
import dev.nathan.rex.state.dpadDirection
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import kotlin.math.abs
import kotlin.math.max
import kotlinx.coroutines.delay

// A held direction sends once, waits, then repeats steadily: the official Herdr bar's timing.
private const val DPAD_REPEAT_DELAY_MS = 380L
private const val DPAD_REPEAT_INTERVAL_MS = 70L

// The tap that dismisses the arrow popup also lands on the d-pad; it must not reopen it.
private const val DPAD_REOPEN_GUARD_MS = 300L

private val KEY_HEIGHT = 36.dp
private val KEY_GAP = 6.dp
private val ENTER_WIDTH = 52.dp
private val DPAD_SEND_DISTANCE = 10.dp
private val PAGE_DOT = 3.5.dp

/**
 * Paged key bar above the composer on the Stream and Terminal tabs: three pages of six keys, a
 * joystick d-pad for the arrows, sticky Ctrl and Alt, and Enter always in reach on the right.
 *
 * [onKey] gets every tap, Ctrl and Alt included, and each arrow the d-pad sends. [onLockModifier]
 * gets a long press on Ctrl or Alt.
 */
@Composable
internal fun TerminalKeyBar(
    ctrl: ModifierHold,
    alt: ModifierHold,
    onKey: (BarKey) -> Unit,
    onLockModifier: (BarKey) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val pagerState = rememberPagerState { KEY_BAR_PAGES.size }

    Column(modifier = modifier.fillMaxWidth().background(colors.bgPanel)) {
        Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

        Row(
            modifier =
                Modifier.fillMaxWidth().padding(horizontal = RexSpacing.s2).padding(top = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            HorizontalPager(
                state = pagerState,
                modifier = Modifier.weight(1f),
                pageSpacing = KEY_GAP,
                beyondViewportPageCount = 1,
            ) { page ->
                Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP)) {
                    for (key in KEY_BAR_PAGES[page]) {
                        BarKeyCell(
                            key = key,
                            ctrl = ctrl,
                            alt = alt,
                            onKey = onKey,
                            onLockModifier = onLockModifier,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }
            }

            Spacer(Modifier.width(KEY_GAP))

            PlainKey(
                label = BarKey.ENTER.label,
                spoken = BarKey.ENTER.spoken,
                textColor = colors.accent,
                onClick = { onKey(BarKey.ENTER) },
                modifier = Modifier.width(ENTER_WIDTH),
                face = { ReturnGlyph(colors.accent) },
            )
        }

        PageDots(
            count = KEY_BAR_PAGES.size,
            current = pagerState.currentPage,
            modifier = Modifier.align(Alignment.CenterHorizontally).padding(vertical = 3.dp),
        )
    }
}

@Composable
private fun BarKeyCell(
    key: BarKey,
    ctrl: ModifierHold,
    alt: ModifierHold,
    onKey: (BarKey) -> Unit,
    onLockModifier: (BarKey) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors

    when (key) {
        BarKey.CTRL ->
            ModifierKey(
                key = key,
                hold = ctrl,
                onTap = { onKey(key) },
                onLock = { onLockModifier(key) },
                modifier = modifier,
            )

        BarKey.ALT ->
            ModifierKey(
                key = key,
                hold = alt,
                onTap = { onKey(key) },
                onLock = { onLockModifier(key) },
                modifier = modifier,
            )

        BarKey.DPAD -> DpadKey(onArrow = onKey, modifier = modifier)

        else ->
            PlainKey(
                label = key.label,
                spoken = key.spoken,
                textColor = if (key == BarKey.CTRL_C) colors.statusBlocked else colors.textStrong,
                onClick = { onKey(key) },
                modifier = modifier,
            )
    }
}

@Composable
private fun PlainKey(
    label: String,
    spoken: String,
    textColor: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    face: (@Composable () -> Unit)? = null,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current

    Surface(
        onClick = {
            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            onClick()
        },
        shape = RoundedCornerShape(RexRadii.sm),
        color = colors.bgElevated,
        border = BorderStroke(RexSizes.hairline, colors.borderStrong),
        modifier = modifier.height(KEY_HEIGHT).semantics { contentDescription = spoken },
    ) {
        Box(contentAlignment = Alignment.Center) {
            if (face != null) {
                face()
            } else {
                KeyLabel(label, textColor)
            }
        }
    }
}

/** The return arrow, drawn so it does not depend on the monospace font carrying the glyph. */
@Composable
private fun ReturnGlyph(color: Color, size: Dp = 18.dp) {
    Canvas(Modifier.size(size)) {
        val unit = this.size.width / 18f
        val stroke = 1.8f * unit
        val right = 14.5f * unit
        val left = 3.5f * unit
        val top = 4f * unit
        val bottom = 11.5f * unit
        val head = 3.5f * unit

        drawLine(color, Offset(right, top), Offset(right, bottom), stroke, StrokeCap.Round)
        drawLine(color, Offset(right, bottom), Offset(left, bottom), stroke, StrokeCap.Round)
        drawLine(
            color,
            Offset(left, bottom),
            Offset(left + head, bottom - head),
            stroke,
            StrokeCap.Round,
        )
        drawLine(
            color,
            Offset(left, bottom),
            Offset(left + head, bottom + head),
            stroke,
            StrokeCap.Round,
        )
    }
}

@Composable
private fun KeyLabel(label: String, color: Color) {
    Text(
        text = label,
        style = RexType.fsXsMono.copy(fontWeight = FontWeight.Medium),
        color = color,
        maxLines = 1,
        softWrap = false,
    )
}

/** Tap arms the modifier for one key, long press locks it, tap again releases it. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ModifierKey(
    key: BarKey,
    hold: ModifierHold,
    onTap: () -> Unit,
    onLock: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current
    val shape = RoundedCornerShape(RexRadii.sm)

    val fill =
        when (hold) {
            ModifierHold.OFF -> colors.bgElevated
            ModifierHold.ONCE -> colors.accent.copy(alpha = 0.22f)
            ModifierHold.LOCKED -> colors.accent
        }
    val stroke = if (hold.active) colors.accent else colors.borderStrong
    val textColor =
        when (hold) {
            ModifierHold.OFF -> colors.textStrong
            ModifierHold.ONCE -> colors.accent
            ModifierHold.LOCKED -> colors.primaryText
        }
    val heldAs =
        when (hold) {
            ModifierHold.OFF -> "Off"
            ModifierHold.ONCE -> "On for the next key"
            ModifierHold.LOCKED -> "Locked"
        }

    Surface(
        shape = shape,
        color = fill,
        border = BorderStroke(RexSizes.hairline, stroke),
        modifier =
            modifier
                .height(KEY_HEIGHT)
                .clip(shape)
                .combinedClickable(
                    onClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        onTap()
                    },
                    onLongClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        onLock()
                    },
                )
                .semantics {
                    role = Role.Switch
                    contentDescription = key.spoken
                    stateDescription = heldAs
                },
    ) {
        Box(contentAlignment = Alignment.Center) {
            KeyLabel(key.label, textColor)
        }
    }
}

/**
 * The arrows as one key. Drag from where the thumb lands to hold a direction, which repeats until
 * the thumb lifts or returns to the middle; tap for a small pad of four arrow buttons.
 */
@Composable
private fun DpadKey(onArrow: (BarKey) -> Unit, modifier: Modifier = Modifier) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current
    val sendArrow by rememberUpdatedState(onArrow)
    val sendDistancePx = with(LocalDensity.current) { DPAD_SEND_DISTANCE.toPx() }
    val popupGapPx = with(LocalDensity.current) { 8.dp.roundToPx() }

    var held by remember { mutableStateOf<BarKey?>(null) }
    var popupOpen by remember { mutableStateOf(false) }
    var popupClosedAt by remember { mutableLongStateOf(0L) }

    LaunchedEffect(held) {
        val direction = held ?: return@LaunchedEffect

        popupOpen = false
        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        sendArrow(direction)
        delay(DPAD_REPEAT_DELAY_MS)

        while (true) {
            sendArrow(direction)
            delay(DPAD_REPEAT_INTERVAL_MS)
        }
    }

    Surface(
        shape = RoundedCornerShape(RexRadii.sm),
        color =
            if (held != null || popupOpen) colors.accent.copy(alpha = 0.22f) else colors.bgElevated,
        border =
            BorderStroke(
                RexSizes.hairline,
                if (held != null || popupOpen) colors.accent else colors.borderStrong,
            ),
        modifier =
            modifier
                .height(KEY_HEIGHT)
                .semantics { contentDescription = BarKey.DPAD.spoken }
                .pointerInput(sendDistancePx) {
                    awaitEachGesture {
                        trackDpadGesture(
                            sendDistancePx = sendDistancePx,
                            onDirection = { held = it },
                            onTap = {
                                val sinceClose = SystemClock.uptimeMillis() - popupClosedAt

                                if (sinceClose > DPAD_REOPEN_GUARD_MS) {
                                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    popupOpen = true
                                }
                            },
                        )
                    }
                },
    ) {
        Box(contentAlignment = Alignment.Center) {
            FourArrowGlyph(color = if (held != null) colors.accent else colors.textStrong)
        }

        if (popupOpen) {
            Popup(
                popupPositionProvider = remember(popupGapPx) { AboveAnchor(popupGapPx) },
                onDismissRequest = {
                    popupOpen = false
                    popupClosedAt = SystemClock.uptimeMillis()
                },
                properties = PopupProperties(focusable = false),
            ) {
                ArrowPad(onArrow = onArrow)
            }
        }
    }
}

/**
 * Follows one finger on the d-pad. The d-pad owns every move that starts on it, so left and right
 * are arrows at once and never a page swipe; the other keys turn the page. Reports the direction as
 * it changes, null on release, and a tap if the finger never left the touch slop.
 */
private suspend fun AwaitPointerEventScope.trackDpadGesture(
    sendDistancePx: Float,
    onDirection: (BarKey?) -> Unit,
    onTap: () -> Unit,
) {
    val down = awaitFirstDown(requireUnconsumed = false)
    val slop = viewConfiguration.touchSlop
    val deadZone = max(slop, sendDistancePx)

    var strayed = false

    while (true) {
        val event = awaitPointerEvent()
        val change = event.changes.firstOrNull { it.id == down.id } ?: break

        if (!change.pressed) {
            break
        }

        val drag: Offset = change.position - down.position

        if (abs(drag.x) > slop || abs(drag.y) > slop) {
            strayed = true
        }

        change.consume()
        onDirection(dpadDirection(drag.x, drag.y, deadZone))
    }

    onDirection(null)

    if (!strayed) {
        onTap()
    }
}

/** Four buttons for single, exact arrow presses: up on top, left-down-right beneath. */
@Composable
private fun ArrowPad(onArrow: (BarKey) -> Unit) {
    val colors = RexThemeTokens.colors

    Surface(
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.borderStrong),
        shadowElevation = 8.dp,
    ) {
        Column(
            modifier = Modifier.padding(KEY_GAP),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(KEY_GAP),
        ) {
            ArrowPadButton(BarKey.UP, onArrow)

            Row(horizontalArrangement = Arrangement.spacedBy(KEY_GAP)) {
                ArrowPadButton(BarKey.LEFT, onArrow)
                ArrowPadButton(BarKey.DOWN, onArrow)
                ArrowPadButton(BarKey.RIGHT, onArrow)
            }
        }
    }
}

@Composable
private fun ArrowPadButton(key: BarKey, onArrow: (BarKey) -> Unit) {
    val colors = RexThemeTokens.colors

    PlainKey(
        label = key.label,
        spoken = key.spoken,
        textColor = colors.textStrong,
        onClick = { onArrow(key) },
        modifier = Modifier.size(width = 48.dp, height = 42.dp),
        face = {
            Text(
                text = key.label,
                style = RexType.fsXsMono.copy(fontSize = 20.sp, fontWeight = FontWeight.Medium),
                color = colors.textStrong,
            )
        },
    )
}

/** Sits the popup centred above its anchor, kept inside the window. */
private class AboveAnchor(private val gapPx: Int) : PopupPositionProvider {
    override fun calculatePosition(
        anchorBounds: IntRect,
        windowSize: IntSize,
        layoutDirection: LayoutDirection,
        popupContentSize: IntSize,
    ): IntOffset {
        val centred = anchorBounds.left + (anchorBounds.width - popupContentSize.width) / 2
        val maxX = max(0, windowSize.width - popupContentSize.width)
        val x = centred.coerceIn(0, maxX)
        val y = max(0, anchorBounds.top - popupContentSize.height - gapPx)

        return IntOffset(x, y)
    }
}

/** Four small triangles pointing outward: the d-pad's face. */
@Composable
private fun FourArrowGlyph(color: Color, size: Dp = 18.dp) {
    Canvas(Modifier.size(size)) {
        val centre = this.size.width / 2f
        val reach = this.size.width / 2f
        val inner = reach * 0.42f
        val halfBase = reach * 0.34f

        // One triangle per direction: tip at the edge, base toward the middle.
        val directions = listOf(Offset(0f, -1f), Offset(0f, 1f), Offset(-1f, 0f), Offset(1f, 0f))

        for (direction in directions) {
            val tip = Offset(centre + direction.x * reach, centre + direction.y * reach)
            val baseMid = Offset(centre + direction.x * inner, centre + direction.y * inner)
            val across = Offset(-direction.y, direction.x)

            val path =
                Path().apply {
                    moveTo(tip.x, tip.y)
                    lineTo(baseMid.x + across.x * halfBase, baseMid.y + across.y * halfBase)
                    lineTo(baseMid.x - across.x * halfBase, baseMid.y - across.y * halfBase)
                    close()
                }

            drawPath(path, color)
        }
    }
}

@Composable
private fun PageDots(count: Int, current: Int, modifier: Modifier = Modifier) {
    val colors = RexThemeTokens.colors

    Row(modifier = modifier, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        repeat(count) { index ->
            val tint =
                if (index == current) colors.textStrong else colors.textStrong.copy(alpha = 0.3f)

            Box(Modifier.size(PAGE_DOT).background(tint, CircleShape))
        }
    }
}
