package dev.nathan.rex.ui.components

import android.os.SystemClock
import android.provider.Settings
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.DialogWindowProvider
import androidx.core.view.WindowCompat
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PromptOptionStyle
import dev.nathan.rex.state.PromptConfirmState
import dev.nathan.rex.state.canDismiss
import dev.nathan.rex.state.takesComposerReply
import dev.nathan.rex.theme.RexMotion
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.transport.ConnectionBanner
import dev.nathan.rex.transport.ConnectionPhase
import dev.nathan.rex.transport.ConnectionStatus
import kotlinx.coroutines.delay

/** Keeps ModalBottomSheet dialog status/nav bar icon polarity matched to the active Rex theme. */
@Composable
fun SyncDialogSystemBarPolarity(isDarkTheme: Boolean) {
    val view = LocalView.current
    SideEffect {
        var parent = view.parent
        var dialogWindow: android.view.Window? = null
        while (parent != null) {
            if (parent is DialogWindowProvider) {
                dialogWindow = parent.window
                break
            }
            parent = parent.parent
        }
        val window = dialogWindow ?: return@SideEffect
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        controller.isAppearanceLightStatusBars = !isDarkTheme
        controller.isAppearanceLightNavigationBars = !isDarkTheme
    }
}

@Composable
fun rememberReducedMotion(): Boolean {
    val context = LocalContext.current
    return remember(context) {
        val scale = runCatching {
            Settings.Global.getFloat(
                context.contentResolver,
                Settings.Global.ANIMATOR_DURATION_SCALE,
                1f,
            )
        }
            .getOrDefault(1f)
        scale == 0f
    }
}

@Composable
fun AgentMarkBadge(
    agent: AgentKind,
    modifier: Modifier = Modifier,
    size: Dp = RexSizes.agentMarkSize,
) {
    val colors = RexThemeTokens.colors
    val fg = colors.agentColor(agent)
    val bg = colors.agentTint(agent)
    Box(
        modifier =
            modifier
                .size(size)
                .clip(RoundedCornerShape(RexRadii.md))
                .background(bg)
                .border(0.75.dp, fg.copy(alpha = 0.28f), RoundedCornerShape(RexRadii.md))
                .semantics { contentDescription = agent.displayName },
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = agent.monogram,
            style =
                RexType.fsXs.copy(
                    fontFamily =
                        if (agent == AgentKind.SHELL) FontFamily.Monospace
                        else FontFamily.SansSerif,
                    fontWeight = FontWeight.SemiBold,
                    fontSize = if (agent == AgentKind.SHELL) 11.sp else 12.sp,
                ),
            color = fg,
            maxLines = 1,
        )
    }
}

/**
 * One shared breathing pulse for every working status dot. Dots read it inside `graphicsLayer`, so
 * N working agents cost zero recompositions per frame (draw phase only), and the transition only
 * ticks while something is actually working.
 */
val LocalStatusPulse = staticCompositionLocalOf<State<Float>?> { null }

@Composable
fun ProvideStatusPulse(active: Boolean, content: @Composable () -> Unit) {
    val reducedMotion = rememberReducedMotion()
    if (!active || reducedMotion) {
        CompositionLocalProvider(LocalStatusPulse provides null, content = content)
        return
    }
    val transition = rememberInfiniteTransition(label = "status_breathe")
    val pulse =
        transition.animateFloat(
            initialValue = 0.42f,
            targetValue = 1f,
            animationSpec =
                infiniteRepeatable(
                    animation = tween(durationMillis = RexMotion.DUR_BREATHE_MS / 2),
                    repeatMode = RepeatMode.Reverse,
                ),
            label = "dot_alpha",
        )
    CompositionLocalProvider(LocalStatusPulse provides pulse, content = content)
}

@Composable
fun StatusDot(
    state: BlockState,
    modifier: Modifier = Modifier,
    size: Dp = RexSizes.statusDotSize,
) {
    val colors = RexThemeTokens.colors
    val color = colors.statusColor(state)
    val pulse = if (state == BlockState.WORKING) LocalStatusPulse.current else null
    val breathe =
        if (pulse != null) {
            Modifier.graphicsLayer { alpha = pulse.value }
        } else {
            Modifier
        }
    Box(modifier = modifier.size(size).then(breathe).clip(CircleShape).background(color))
}

/**
 * Subtle source pill: `REX`, `HRD`, or `m2·HRD` for a remote Herdr machine. Callers show it only
 * when Herdr is in play so a Rex-only roster stays clutter-free.
 */
@Composable
fun SourceBadge(
    label: String,
    isHerdr: Boolean,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val fg = if (isHerdr) colors.accent else colors.textDim
    Box(
        modifier =
            modifier
                .clip(RoundedCornerShape(4.dp))
                .border(0.75.dp, fg.copy(alpha = 0.45f), RoundedCornerShape(4.dp))
                .padding(horizontal = 4.dp, vertical = 0.5.dp)
                .semantics {
                    contentDescription = if (isHerdr) "Herdr pane $label" else "Rex pane"
                },
    ) {
        Text(
            text = label,
            style = RexType.fs2xsMono.copy(fontSize = 9.sp, fontWeight = FontWeight.SemiBold),
            color = fg,
            maxLines = 1,
        )
    }
}

@Composable
fun SourceBadge(block: BlockSummary, modifier: Modifier = Modifier) {
    SourceBadge(label = block.sourceBadge, isHerdr = block.isHerdr, modifier = modifier)
}

@Composable
fun ConnectionPill(
    status: ConnectionStatus,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val dotColor =
        when (status.phase) {
            ConnectionPhase.CONNECTED ->
                if (status.isDemo) colors.statusWorking else colors.statusDone
            ConnectionPhase.CONNECTING,
            ConnectionPhase.RECONNECTING -> colors.statusWorking
            ConnectionPhase.AUTH_ERROR,
            ConnectionPhase.UNREACHABLE -> colors.statusError
            ConnectionPhase.DISCONNECTED -> colors.statusIdle
        }
    val modeLabel =
        when {
            status.mode == dev.nathan.rex.model.TransportMode.DEMO -> "Demo"
            status.isDemo -> "Demo · ${status.mode.shortLabel}"
            else -> status.mode.shortLabel
        }
    val rttText =
        if (status.phase == ConnectionPhase.CONNECTED && status.rttMs != null) {
            "${status.rttMs}ms"
        } else {
            null
        }

    Surface(
        modifier =
            modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin).semantics {
                contentDescription = "Host ${status.hostName}, $modeLabel"
            },
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.pill),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.border),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Box(
                modifier = Modifier.size(7.dp).clip(CircleShape).background(dotColor),
            )
            Text(
                text =
                    if (status.mode == dev.nathan.rex.model.TransportMode.DEMO) "Demo"
                    else status.hostName,
                style = RexType.fsSmMedium,
                color = colors.textStrong,
                maxLines = 1,
                softWrap = false,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false),
            )
            if (rttText != null) {
                Text(
                    text = rttText,
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                    maxLines = 1,
                    softWrap = false,
                )
            }
            Box(
                modifier =
                    Modifier.clip(RoundedCornerShape(RexRadii.pill))
                        .background(colors.bgElevated)
                        .padding(horizontal = 6.dp, vertical = 1.dp),
            ) {
                Text(
                    text = modeLabel,
                    style = RexType.fs2xs,
                    color = colors.textDim,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

@Composable
fun AttentionJumpChip(
    attentionCount: Int,
    errorCount: Int,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val hasBlocked = attentionCount > 0
    val hasErrorOnly = !hasBlocked && errorCount > 0
    val count = if (hasBlocked) attentionCount else errorCount
    val bg =
        when {
            hasBlocked -> colors.statusBlockedTint
            hasErrorOnly -> colors.statusErrorTint
            else -> colors.bgElevated
        }
    val fg =
        when {
            hasBlocked -> colors.statusBlocked
            hasErrorOnly -> colors.statusError
            else -> colors.textDim
        }
    val border =
        when {
            hasBlocked -> colors.statusBlocked.copy(alpha = 0.50f)
            hasErrorOnly -> colors.statusError.copy(alpha = 0.45f)
            else -> colors.border
        }

    Surface(
        modifier =
            modifier
                .defaultMinSize(
                    minWidth = RexSizes.touchTargetMin,
                    minHeight = RexSizes.touchTargetMin,
                )
                .semantics {
                    contentDescription =
                        if (hasBlocked) {
                            "Jump to waiting pane, $attentionCount needing attention"
                        } else if (hasErrorOnly) {
                            "Jump to error pane, $errorCount errors"
                        } else {
                            "No panes waiting"
                        }
                },
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.pill),
        color = bg,
        border = BorderStroke(RexSizes.hairline, border),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 11.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(
                text = if (hasErrorOnly) "!" else "?",
                style = RexType.fsSmMedium.copy(fontWeight = FontWeight.Bold),
                color = fg,
            )
            Text(
                text = count.toString(),
                style = RexType.fsSmMono.copy(fontWeight = FontWeight.SemiBold),
                color = fg,
            )
        }
    }
}

@Composable
fun <T> SegmentedPill(
    items: List<Pair<T, String>>,
    selected: T,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier,
    compact: Boolean = false,
) {
    val colors = RexThemeTokens.colors
    Row(
        modifier =
            modifier
                .clip(RoundedCornerShape(RexRadii.pill))
                .background(colors.bgElevated)
                .border(RexSizes.hairline, colors.border, RoundedCornerShape(RexRadii.pill))
                .padding(2.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        for ((value, label) in items) {
            val isSelected = value == selected
            val bg by
                animateColorAsState(
                    targetValue = if (isSelected) colors.bgPanel else Color.Transparent,
                    animationSpec = tween(RexMotion.DUR_BASE_MS),
                    label = "seg_bg",
                )
            val fg by
                animateColorAsState(
                    targetValue = if (isSelected) colors.textStrong else colors.textDim,
                    animationSpec = tween(RexMotion.DUR_BASE_MS),
                    label = "seg_fg",
                )
            Box(
                modifier =
                    Modifier.weight(1f)
                        .defaultMinSize(minHeight = if (compact) 34.dp else 38.dp)
                        .clip(RoundedCornerShape(RexRadii.pill))
                        .background(bg)
                        .then(
                            if (isSelected) {
                                Modifier.border(
                                    0.75.dp,
                                    colors.borderStrong.copy(alpha = 0.7f),
                                    RoundedCornerShape(RexRadii.pill),
                                )
                            } else {
                                Modifier
                            },
                        )
                        .clickable(role = Role.Tab) { onSelect(value) }
                        .padding(horizontal = if (compact) 8.dp else 12.dp, vertical = 6.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    style = if (compact) RexType.fsXs else RexType.fsSmMedium,
                    color = fg,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
fun ConnectionIssueBanner(
    status: ConnectionStatus,
    onOpenTailscale: () -> Unit,
    onSwitchDirect: () -> Unit,
    onSwitchDemo: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (status.banner == ConnectionBanner.NONE) return
    val colors = RexThemeTokens.colors
    val isAuth = status.banner == ConnectionBanner.AUTH_DENIED
    val isReconnecting = status.banner == ConnectionBanner.RECONNECTING
    val tint = if (isReconnecting) colors.statusWorkingTint else colors.statusErrorTint
    val stroke = if (isReconnecting) colors.statusWorking else colors.statusError
    val title =
        when (status.banner) {
            ConnectionBanner.AUTH_DENIED -> "Tailscale authentication rejected (403)"
            ConnectionBanner.UNREACHABLE -> "Cannot reach ${status.hostName}"
            ConnectionBanner.RECONNECTING ->
                "Reconnecting to ${status.hostName} (attempt ${status.consecutiveFailures})…"
            ConnectionBanner.NONE -> ""
        }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(RexRadii.lg),
        color = tint,
        border = BorderStroke(RexSizes.hairline, stroke.copy(alpha = 0.45f)),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                Icon(
                    imageVector = RexIcons.WarningAmber,
                    contentDescription = null,
                    tint = stroke,
                    modifier = Modifier.size(18.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(text = title, style = RexType.fsSmMedium, color = colors.textStrong)
                    status.detail
                        ?.takeIf { it.isNotBlank() }
                        ?.let { detail ->
                            Text(
                                text = detail,
                                style = RexType.fsXs,
                                color = colors.textDim,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                }
            }
            if (!isReconnecting) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    SmallBannerButton("Tailscale", onClick = onOpenTailscale)
                    if (!isAuth && status.mode != dev.nathan.rex.model.TransportMode.DIRECT) {
                        SmallBannerButton("Direct Rex", onClick = onSwitchDirect)
                    }
                    SmallBannerButton("Offline Demo", onClick = onSwitchDemo)
                }
            }
        }
    }
}

@Composable
private fun SmallBannerButton(label: String, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.md),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.borderStrong),
        modifier = Modifier.defaultMinSize(minHeight = 36.dp),
    ) {
        Box(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text = label, style = RexType.fsXs, color = colors.textStrong)
        }
    }
}

/**
 * Helper hook enforcing the 300 ms Claude Code key-drop arming rule visually (`alpha = 0.70`) and
 * functionally without shifting layout height.
 */
@Composable
fun rememberPromptArmed(
    prompt: PromptCard,
    confirmState: PromptConfirmState,
    onNoteSeen: (PromptCard) -> Unit,
): Boolean {
    val key = confirmState.promptKey(prompt)
    var armed by
        remember(key) {
            mutableStateOf(confirmState.isArmed(prompt, SystemClock.elapsedRealtime()))
        }
    LaunchedEffect(key) {
        onNoteSeen(prompt)
        val remain = confirmState.remainingArmMs(prompt, SystemClock.elapsedRealtime())
        if (remain > 0L) {
            armed = false
            delay(remain + 16L)
        }
        armed = true
    }
    return armed
}

/**
 * Fixed-height (`52.dp`) inline prompt bar rendered inside `blocked` Pulse Session Cards.
 *
 * ANTI-THUMB-SHIFT INVARIANT: Height is strictly locked to `52.dp` in both default and Confirm
 * states. Tapping a `requiresConfirm` option cross-fades (`120 ms`) in-place to `[Cancel]` +
 * `[Confirm <short>]` so ZERO adjacent elements shift vertically!
 */
@Composable
fun FixedHeightInlinePromptBar(
    prompt: PromptCard,
    confirmState: PromptConfirmState,
    onNoteSeen: (PromptCard) -> Unit,
    onOptionTap: (PromptCard, PromptOption) -> Unit,
    onConfirmTap: (PromptCard) -> Unit,
    onCancelConfirm: (PromptCard) -> Unit,
    onOpenOverflow: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val armed = rememberPromptArmed(prompt, confirmState, onNoteSeen)
    val submitting = confirmState.isSubmitting(prompt)
    val pendingOptionId = confirmState.pendingOptionId(prompt)
    val pendingOption = pendingOptionId?.let { id ->
        prompt.options.firstOrNull { it.optionId == id }
    }
    val alpha by
        animateFloatAsState(
            targetValue = if (armed && !submitting) 1f else 0.70f,
            animationSpec = tween(RexMotion.DUR_FAST_MS),
            label = "inline_prompt_alpha",
        )

    val inlineOptions = remember(prompt) { prompt.options.filter { it.inlineVisible }.take(2) }
    val hasOverflow = prompt.options.size > inlineOptions.size

    Box(
        modifier = modifier.fillMaxWidth().height(RexSizes.inlinePromptBarHeight).alpha(alpha),
        contentAlignment = Alignment.Center,
    ) {
        AnimatedContent(
            targetState = pendingOption,
            transitionSpec = {
                fadeIn(tween(RexMotion.DUR_FAST_MS)) togetherWith
                    fadeOut(tween(RexMotion.DUR_FAST_MS))
            },
            label = "inline_prompt_confirm_swap",
        ) { confirming ->
            if (confirming != null) {
                Row(
                    modifier = Modifier.fillMaxWidth().height(RexSizes.inlinePromptBarHeight),
                    horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    PromptActionChip(
                        label = "Cancel",
                        fill = colors.bgElevated,
                        textColor = colors.text,
                        borderColor = colors.borderStrong,
                        enabled = armed && !submitting,
                        onClick = { onCancelConfirm(prompt) },
                        modifier = Modifier.weight(0.9f).height(44.dp),
                    )
                    PromptActionChip(
                        label = confirming.confirmLabel ?: "Confirm ${confirming.shortLabel}",
                        fill =
                            if (confirming.style == PromptOptionStyle.DANGER) {
                                colors.statusError
                            } else {
                                colors.statusBlocked
                            },
                        textColor = colors.primaryText,
                        borderColor = Color.Transparent,
                        enabled = armed && !submitting,
                        onClick = { onConfirmTap(prompt) },
                        modifier = Modifier.weight(1.3f).height(44.dp),
                    )
                }
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth().height(RexSizes.inlinePromptBarHeight),
                    horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    for (opt in inlineOptions) {
                        val (fill, fg, stroke) = promptOptionColors(opt.style)
                        PromptActionChip(
                            label = opt.shortLabel,
                            fill = fill,
                            textColor = fg,
                            borderColor = stroke,
                            enabled = armed && !submitting,
                            onClick = { onOptionTap(prompt, opt) },
                            modifier = Modifier.weight(1f).height(44.dp),
                        )
                    }
                    if (hasOverflow) {
                        Surface(
                            onClick = onOpenOverflow,
                            shape = RoundedCornerShape(RexRadii.md),
                            color = colors.bgElevated,
                            border = BorderStroke(RexSizes.hairline, colors.border),
                            modifier =
                                Modifier.size(44.dp).semantics {
                                    contentDescription = "More prompt options"
                                },
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = RexIcons.MoreHoriz,
                                    contentDescription = null,
                                    tint = colors.textDim,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * Floating bottom-docked Prompt Card used in Session Detail across BOTH `Stream` and `Terminal`.
 * Each option row is strictly locked to `48.dp` height and swaps in-place on Confirm!
 *
 * The card covers what the agent wrote just before asking, which is what the answer depends on.
 * Collapsed, it is one line (badge, question, chevron) and the stream behind it can be read.
 */
@Composable
fun FixedHeightPromptCard(
    prompt: PromptCard,
    confirmState: PromptConfirmState,
    collapsed: Boolean,
    onToggleCollapsed: () -> Unit,
    onNoteSeen: (PromptCard) -> Unit,
    onOptionTap: (PromptCard, PromptOption) -> Unit,
    onConfirmTap: (PromptCard) -> Unit,
    onCancelConfirm: (PromptCard) -> Unit,
    onDismiss: (PromptCard) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val armed = rememberPromptArmed(prompt, confirmState, onNoteSeen)
    val submitting = confirmState.isSubmitting(prompt)
    val pendingId = confirmState.pendingOptionId(prompt)
    val alpha by
        animateFloatAsState(
            targetValue = if (armed && !submitting) 1f else 0.70f,
            animationSpec = tween(RexMotion.DUR_FAST_MS),
            label = "docked_prompt_alpha",
        )

    Surface(
        modifier = modifier.fillMaxWidth().alpha(alpha),
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(1.dp, colors.statusBlocked.copy(alpha = 0.60f)),
        shadowElevation = 8.dp,
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            Row(
                modifier =
                    Modifier.fillMaxWidth()
                        .clip(RoundedCornerShape(RexRadii.sm))
                        .clickable(role = Role.Button, onClick = onToggleCollapsed)
                        .semantics {
                            contentDescription =
                                if (collapsed) "Expand question" else "Collapse question"
                        },
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                Box(
                    modifier =
                        Modifier.clip(RoundedCornerShape(RexRadii.pill))
                            .background(colors.statusBlockedTint)
                            .padding(horizontal = 8.dp, vertical = 2.dp),
                ) {
                    Text(
                        text = prompt.title.ifBlank { prompt.kind.label },
                        style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
                        color = colors.statusBlocked,
                    )
                }
                if (!armed) {
                    Text(
                        text = "Arming…",
                        style = RexType.fs2xsMono,
                        color = colors.textDim,
                    )
                }
                Text(
                    text = if (collapsed) prompt.question.lineSequence().first() else "",
                    style = RexType.fsSmMedium,
                    color = colors.text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Icon(
                    imageVector = if (collapsed) RexIcons.ExpandLess else RexIcons.ExpandMore,
                    contentDescription = null,
                    tint = colors.textDim,
                    modifier = Modifier.size(20.dp),
                )
            }

            AnimatedVisibility(visible = !collapsed) {
                Column(verticalArrangement = Arrangement.spacedBy(RexSpacing.s2)) {
                    if (prompt.question.isNotBlank()) {
                        // A real question can run long; it scrolls inside the card instead of being
                        // cut.
                        Box(
                            modifier =
                                Modifier.fillMaxWidth()
                                    .heightIn(max = PROMPT_QUESTION_MAX_HEIGHT)
                                    .verticalScroll(rememberScrollState()),
                        ) {
                            Text(
                                text = prompt.question,
                                style = RexType.fsMdMedium,
                                color = colors.textStrong,
                            )
                        }
                    }

                    prompt.commandPreview
                        ?.takeIf { it.isNotBlank() }
                        ?.let { cmd ->
                            Box(
                                modifier =
                                    Modifier.fillMaxWidth()
                                        .clip(RoundedCornerShape(RexRadii.sm))
                                        .background(colors.bgInput)
                                        .border(
                                            RexSizes.hairline,
                                            colors.border,
                                            RoundedCornerShape(RexRadii.sm),
                                        )
                                        .padding(horizontal = 10.dp, vertical = 6.dp),
                            ) {
                                Text(
                                    text = cmd,
                                    style = RexType.fsXsMono,
                                    color = colors.statusWorking,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }

                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        for (opt in prompt.options) {
                            val isConfirming = pendingId == opt.optionId
                            // Locked 48dp row height — NEVER expands on Confirm!
                            Box(
                                modifier = Modifier.fillMaxWidth().height(RexSizes.promptRowHeight),
                            ) {
                                AnimatedContent(
                                    targetState = isConfirming,
                                    transitionSpec = {
                                        fadeIn(tween(RexMotion.DUR_FAST_MS)) togetherWith
                                            fadeOut(tween(RexMotion.DUR_FAST_MS))
                                    },
                                    label = "docked_row_swap_${opt.optionId}",
                                ) { confirming ->
                                    if (confirming) {
                                        Row(
                                            modifier = Modifier.fillMaxWidth().fillMaxHeight(),
                                            horizontalArrangement =
                                                Arrangement.spacedBy(RexSpacing.s2),
                                            verticalAlignment = Alignment.CenterVertically,
                                        ) {
                                            PromptActionChip(
                                                label = "Cancel",
                                                fill = colors.bgElevated,
                                                textColor = colors.text,
                                                borderColor = colors.borderStrong,
                                                enabled = armed && !submitting,
                                                onClick = { onCancelConfirm(prompt) },
                                                modifier = Modifier.weight(0.85f).fillMaxHeight(),
                                            )
                                            PromptActionChip(
                                                label = opt.confirmLabel ?: "Confirm",
                                                fill =
                                                    if (opt.style == PromptOptionStyle.DANGER) {
                                                        colors.statusError
                                                    } else {
                                                        colors.statusBlocked
                                                    },
                                                textColor = colors.primaryText,
                                                borderColor = Color.Transparent,
                                                enabled = armed && !submitting,
                                                onClick = { onConfirmTap(prompt) },
                                                modifier = Modifier.weight(1.35f).fillMaxHeight(),
                                            )
                                        }
                                    } else {
                                        val (fill, fg, stroke) = promptOptionColors(opt.style)
                                        Surface(
                                            onClick = {
                                                if (armed && !submitting) onOptionTap(prompt, opt)
                                            },
                                            enabled = armed && !submitting,
                                            shape = RoundedCornerShape(RexRadii.md),
                                            color = fill,
                                            border =
                                                if (stroke != Color.Transparent) {
                                                    BorderStroke(RexSizes.hairline, stroke)
                                                } else {
                                                    null
                                                },
                                            modifier = Modifier.fillMaxWidth().fillMaxHeight(),
                                        ) {
                                            Row(
                                                modifier = Modifier.padding(horizontal = 12.dp),
                                                verticalAlignment = Alignment.CenterVertically,
                                                horizontalArrangement = Arrangement.SpaceBetween,
                                            ) {
                                                Column(modifier = Modifier.weight(1f)) {
                                                    Text(
                                                        text = opt.label,
                                                        style = RexType.fsMdMedium,
                                                        color = fg,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                    opt.description
                                                        ?.takeIf { it.isNotBlank() }
                                                        ?.let { detail ->
                                                            Text(
                                                                text = detail,
                                                                style = RexType.fs2xs,
                                                                color = fg.copy(alpha = 0.72f),
                                                                maxLines = 1,
                                                                overflow = TextOverflow.Ellipsis,
                                                            )
                                                        }
                                                }
                                                if (opt.requiresConfirm) {
                                                    Spacer(Modifier.width(6.dp))
                                                    Text(
                                                        text = "Confirm",
                                                        style = RexType.fs2xs,
                                                        color = fg.copy(alpha = 0.78f),
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if (prompt.takesComposerReply() || prompt.canDismiss()) {
                        PromptCardFooter(
                            showReplyHint = prompt.takesComposerReply(),
                            canDismiss = prompt.canDismiss() && !submitting,
                            showDismiss = prompt.canDismiss(),
                            onDismiss = { onDismiss(prompt) },
                        )
                    }
                }
            }
        }
    }
}

/**
 * Last row of the docked card. The reply itself is typed in the message box below, which has the
 * mic and the paperclip; Dismiss is Escape for when the key bar is hidden.
 */
@Composable
private fun PromptCardFooter(
    showReplyHint: Boolean,
    canDismiss: Boolean,
    showDismiss: Boolean,
    onDismiss: () -> Unit,
) {
    val colors = RexThemeTokens.colors

    Row(
        modifier = Modifier.fillMaxWidth().heightIn(min = 36.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
    ) {
        Text(
            text = if (showReplyHint) "Or reply in the message box below" else "",
            style = RexType.fs2xs,
            color = colors.textDim,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )

        if (showDismiss) {
            Surface(
                onClick = onDismiss,
                enabled = canDismiss,
                shape = RoundedCornerShape(RexRadii.md),
                color = colors.bgElevated,
                border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                modifier =
                    Modifier.height(36.dp).semantics {
                        contentDescription = "Dismiss question (Escape)"
                    },
            ) {
                Box(
                    modifier = Modifier.padding(horizontal = 14.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(text = "Dismiss", style = RexType.fsSmMedium, color = colors.text)
                }
            }
        }
    }
}

private val PROMPT_QUESTION_MAX_HEIGHT = 132.dp

@Composable
private fun PromptActionChip(
    label: String,
    fill: Color,
    textColor: Color,
    borderColor: Color,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(RexRadii.md),
        color = fill,
        border =
            if (borderColor != Color.Transparent) {
                BorderStroke(RexSizes.hairline, borderColor)
            } else {
                null
            },
        modifier = modifier,
    ) {
        Box(
            modifier = Modifier.padding(horizontal = 10.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = label,
                style = RexType.fsSmMedium,
                color = textColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun promptOptionColors(style: PromptOptionStyle): Triple<Color, Color, Color> {
    val colors = RexThemeTokens.colors
    return when (style) {
        PromptOptionStyle.PRIMARY -> Triple(colors.primary, colors.primaryText, Color.Transparent)
        PromptOptionStyle.WARNING ->
            Triple(
                colors.statusWorkingTint,
                colors.statusWorking,
                colors.statusWorking.copy(alpha = 0.45f),
            )
        PromptOptionStyle.DANGER ->
            Triple(
                colors.statusErrorTint,
                colors.statusError,
                colors.statusError.copy(alpha = 0.45f),
            )
        PromptOptionStyle.DEFAULT ->
            Triple(colors.bgElevated, colors.textStrong, colors.borderStrong)
    }
}

private fun emptyHostTitle(status: ConnectionStatus): String =
    when {
        status.urlMissing -> "No host URL set"
        status.phase == ConnectionPhase.CONNECTING -> "Connecting to ${status.hostName}…"
        status.phase == ConnectionPhase.AUTH_ERROR -> "Tailscale auth denied"
        status.phase == ConnectionPhase.UNREACHABLE ||
            status.phase == ConnectionPhase.RECONNECTING -> "Waiting for ${status.hostName}"
        else -> "No active Rex panes"
    }

@Composable
fun EmptyHostState(
    status: ConnectionStatus,
    onOpenTailscale: () -> Unit,
    onSwitchDirect: () -> Unit,
    onSwitchDemo: () -> Unit,
    onOpenSettings: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    Column(
        modifier = modifier.fillMaxWidth().padding(horizontal = 28.dp, vertical = 48.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(RexSpacing.s3),
    ) {
        Text(
            text = emptyHostTitle(status),
            style = RexType.fsLg,
            color = colors.textStrong,
        )
        Text(
            text =
                when {
                    status.urlMissing ->
                        "Open Hosts and enter your rex-bridge URL, or preview offline demo fixtures."
                    status.phase == ConnectionPhase.CONNECTED ->
                        "Create a session or open a pane on your Mac to see live agents here."
                    else ->
                        "Make sure Tailscale is connected and rex-bridge is running, or preview offline demo fixtures."
                },
            style = RexType.fsMd,
            color = colors.textDim,
        )
        Spacer(Modifier.height(RexSpacing.s1))
        Button(
            onClick = onSwitchDemo,
            colors =
                ButtonDefaults.buttonColors(
                    containerColor = colors.primary,
                    contentColor = colors.primaryText,
                ),
            shape = RoundedCornerShape(RexRadii.md),
            contentPadding = PaddingValues(horizontal = 20.dp, vertical = 12.dp),
            modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
        ) {
            Text("Preview Offline Demo", style = RexType.fsMdMedium)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2)) {
            OutlinedButton(
                onClick = onOpenTailscale,
                border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                shape = RoundedCornerShape(RexRadii.md),
                modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Text("Open Tailscale", style = RexType.fsSmMedium, color = colors.text)
            }
            OutlinedButton(
                onClick = onSwitchDirect,
                border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                shape = RoundedCornerShape(RexRadii.md),
                modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Text("Direct Rex", style = RexType.fsSmMedium, color = colors.text)
            }
            OutlinedButton(
                onClick = onOpenSettings,
                border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                shape = RoundedCornerShape(RexRadii.md),
                modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Text("Hosts", style = RexType.fsSmMedium, color = colors.text)
            }
        }
    }
}
