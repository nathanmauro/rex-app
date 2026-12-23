package dev.nathan.rex.ui.spaces

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.BackendFilter
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.PaneRect
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.WindowGroup
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.EmptyHostState
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.SourceBadge
import dev.nathan.rex.ui.components.StatusDot

/**
 * Pure normalized `[0..1]` hit-tester mapping a tap inside a [WindowGroup]'s pane diagram to the
 * exact full `blockId`. Prefers `floating` layer over `tiled` layer.
 */
fun hitTestPaneRect(panes: List<PaneRect>, normX: Float, normY: Float): PaneRect? {
    val floating =
        panes.asReversed().firstOrNull { p ->
            p.layer == "floating" &&
                normX >= p.x &&
                normX <= p.x + p.w &&
                normY >= p.y &&
                normY <= p.y + p.h
        }
    if (floating != null) return floating
    return panes.asReversed().firstOrNull { p ->
        normX >= p.x && normX <= p.x + p.w && normY >= p.y && normY <= p.y + p.h
    }
}

@Composable
fun SpacesScreen(
    uiState: RexUiState,
    bottomContentPaddingDp: Int,
    onOpenBlock: (String) -> Unit,
    onCreateWindow: (String) -> Unit,
    onOpenTailscale: () -> Unit,
    onSwitchDirect: () -> Unit,
    onSwitchDemo: () -> Unit,
    onOpenSettings: () -> Unit,
    modifier: Modifier = Modifier,
    onSelectBackend: (BackendFilter) -> Unit = {},
) {
    val colors = RexThemeTokens.colors
    val showHerdrChrome = uiState.showHerdrChrome
    val blocksById =
        remember(uiState.snapshot.blocks) {
            uiState.snapshot.blocks.associateBy { it.blockId }
        }
    val blocksBySession =
        remember(uiState.snapshot.blocks) { uiState.snapshot.blocks.groupBy { it.sessionId } }
    val sessions =
        remember(
            uiState.snapshot.sessions,
            uiState.activeSessionIds,
            uiState.backendFilter,
            blocksBySession,
        ) {
            uiState.snapshot.sessions.filter { session ->
                (uiState.activeSessionIds.isEmpty() ||
                    session.sessionId in uiState.activeSessionIds) &&
                    uiState.backendFilter.matches(
                        session,
                        blocksBySession[session.sessionId].orEmpty(),
                    )
            }
        }

    if (sessions.isEmpty() && uiState.backendFilter == BackendFilter.ALL) {
        EmptyHostState(
            status = uiState.connection,
            onOpenTailscale = onOpenTailscale,
            onSwitchDirect = onSwitchDirect,
            onSwitchDemo = onSwitchDemo,
            onOpenSettings = onOpenSettings,
            modifier = modifier,
        )
        return
    }

    LazyColumn(
        modifier = modifier.fillMaxSize().background(colors.bg),
        contentPadding =
            PaddingValues(
                start = RexSpacing.s4,
                end = RexSpacing.s4,
                top = RexSpacing.s2,
                bottom = bottomContentPaddingDp.dp,
            ),
        verticalArrangement = Arrangement.spacedBy(RexSpacing.s4),
    ) {
        if (showHerdrChrome) {
            item(key = "backend-filter") {
                SegmentedPill(
                    items = BackendFilter.entries.map { it to it.label },
                    selected = uiState.backendFilter,
                    onSelect = onSelectBackend,
                    compact = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
        items(items = sessions, key = { it.sessionId }) { session ->
            val sessionBlocks = blocksBySession[session.sessionId].orEmpty()
            SessionSpaceCard(
                session = session,
                showSourceBadge = showHerdrChrome,
                sourceIsHerdr = session.isHerdr || sessionBlocks.any { it.isHerdr },
                remoteHost =
                    session.remoteHost ?: sessionBlocks.firstNotNullOfOrNull { it.remoteHost },
                blocksById = blocksById,
                selectedBlockId = uiState.selectedBlockId,
                onOpenBlock = onOpenBlock,
                onCreateWindow = { onCreateWindow(session.sessionId) },
            )
        }
    }
}

@Composable
private fun SessionSpaceCard(
    session: SessionGroup,
    showSourceBadge: Boolean,
    sourceIsHerdr: Boolean,
    remoteHost: String?,
    blocksById: Map<String, BlockSummary>,
    selectedBlockId: String?,
    onOpenBlock: (String) -> Unit,
    onCreateWindow: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val paneCount = session.windows.sumOf { it.panes.size }

    Column(verticalArrangement = Arrangement.spacedBy(RexSpacing.s2)) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            Text(
                text = session.label,
                style = RexType.fsLg,
                color = colors.textStrong,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = "${session.windows.size}w · ${paneCount}p",
                style = RexType.fsXsMono,
                color = colors.textDim,
            )
            if (showSourceBadge) {
                val base = if (sourceIsHerdr) "HRD" else "REX"
                SourceBadge(
                    label = remoteHost?.takeIf { it.isNotBlank() }?.let { "$it·$base" } ?: base,
                    isHerdr = sourceIsHerdr,
                )
            }
            Spacer(Modifier.weight(1f))
            Surface(
                onClick = onCreateWindow,
                shape = RoundedCornerShape(RexRadii.pill),
                color = colors.bgPanel,
                border = BorderStroke(RexSizes.hairline, colors.border),
                modifier = Modifier.defaultMinSize(minHeight = 32.dp),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                ) {
                    Icon(
                        imageVector = RexIcons.Add,
                        contentDescription = "New window in ${session.label}",
                        tint = colors.accent,
                        modifier = Modifier.size(14.dp),
                    )
                    Text(text = "Window", style = RexType.fs2xs, color = colors.text)
                }
            }
        }

        for (window in session.windows) {
            WindowTileCard(
                window = window,
                isActiveWindow = window.windowId == session.activeWindowId,
                blocksById = blocksById,
                selectedBlockId = selectedBlockId,
                onOpenBlock = onOpenBlock,
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun WindowTileCard(
    window: WindowGroup,
    isActiveWindow: Boolean,
    blocksById: Map<String, BlockSummary>,
    selectedBlockId: String?,
    onOpenBlock: (String) -> Unit,
) {
    val colors = RexThemeTokens.colors
    val textMeasurer = rememberTextMeasurer()

    Surface(
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border =
            BorderStroke(
                RexSizes.hairline,
                if (isActiveWindow) colors.borderStrong else colors.border,
            ),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = "${window.index + 1}",
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                    modifier =
                        Modifier.clip(RoundedCornerShape(4.dp))
                            .background(colors.bgElevated)
                            .padding(horizontal = 5.dp, vertical = 1.dp),
                )
                Text(
                    text = window.label,
                    style = RexType.fsMdMedium,
                    color = colors.textStrong,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (isActiveWindow) {
                    Box(
                        modifier = Modifier.size(6.dp).clip(CircleShape).background(colors.accent),
                    )
                }
                Spacer(Modifier.weight(1f))
                Text(
                    text =
                        "${window.panes.size} ${if (window.panes.size == 1) "pane" else "panes"}",
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                )
            }

            if (window.panes.isEmpty()) {
                Box(
                    modifier =
                        Modifier.fillMaxWidth()
                            .height(64.dp)
                            .clip(RoundedCornerShape(RexRadii.md))
                            .background(colors.bgInput),
                    contentAlignment = Alignment.Center,
                ) {
                    Text("Empty window", style = RexType.fsXs, color = colors.textDim)
                }
            } else {
                PaneRectCanvas(
                    panes = window.panes,
                    selectedBlockId = selectedBlockId,
                    textMeasurer = textMeasurer,
                    onTapPane = { pane -> onOpenBlock(pane.blockId) },
                    modifier =
                        Modifier.fillMaxWidth()
                            .height(if (window.panes.size <= 1) 88.dp else 132.dp),
                )

                // Accessible chip strip directly beneath the tiled map for thumb & UI-tree clarity.
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    for (pane in window.panes) {
                        val summary = blocksById[pane.blockId]
                        val state = summary?.state ?: pane.state
                        val isSel = pane.blockId == selectedBlockId
                        Row(
                            modifier =
                                Modifier.defaultMinSize(minHeight = 36.dp)
                                    .clip(RoundedCornerShape(RexRadii.md))
                                    .background(if (isSel) colors.accentTint else colors.bgElevated)
                                    .border(
                                        RexSizes.hairline,
                                        if (isSel) colors.accent else colors.border,
                                        RoundedCornerShape(RexRadii.md),
                                    )
                                    .clickable { onOpenBlock(pane.blockId) }
                                    .padding(horizontal = 9.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(5.dp),
                        ) {
                            StatusDot(state = state, size = 6.dp)
                            Text(
                                text = pane.agent.monogram,
                                style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
                                color = colors.agentColor(pane.agent),
                            )
                            Text(
                                text = summary?.title ?: pane.title,
                                style = RexType.fsXs,
                                color = colors.text,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PaneRectCanvas(
    panes: List<PaneRect>,
    selectedBlockId: String?,
    textMeasurer: TextMeasurer,
    onTapPane: (PaneRect) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val ordered =
        remember(panes) {
            panes.sortedBy { if (it.layer == "floating") 1 else 0 }
        }

    Canvas(
        modifier =
            modifier
                .clip(RoundedCornerShape(RexRadii.md))
                .background(colors.bgInput)
                .border(RexSizes.hairline, colors.border, RoundedCornerShape(RexRadii.md))
                .semantics {
                    contentDescription =
                        "Tiled pane map with ${panes.size} panes: " +
                            panes.joinToString(", ") { "${it.title} (${it.state.label})" }
                }
                .pointerInput(ordered) {
                    detectTapGestures { offset ->
                        if (size.width <= 0 || size.height <= 0) return@detectTapGestures
                        val nx = (offset.x / size.width.toFloat()).coerceIn(0f, 1f)
                        val ny = (offset.y / size.height.toFloat()).coerceIn(0f, 1f)
                        hitTestPaneRect(ordered, nx, ny)?.let(onTapPane)
                    }
                },
    ) {
        val gap = 3.dp.toPx()
        val pad = 4.dp.toPx()
        val innerW = (size.width - pad * 2f).coerceAtLeast(1f)
        val innerH = (size.height - pad * 2f).coerceAtLeast(1f)
        val corner = CornerRadius(RexRadii.sm.toPx(), RexRadii.sm.toPx())

        for (pane in ordered) {
            val left = pad + pane.x * innerW + gap / 2f
            val top = pad + pane.y * innerH + gap / 2f
            val width = (pane.w * innerW - gap).coerceAtLeast(8f)
            val height = (pane.h * innerH - gap).coerceAtLeast(8f)

            val stColor = colors.statusColor(pane.state)
            val fillColor =
                if (pane.state == dev.nathan.rex.model.BlockState.IDLE) {
                    colors.bgElevated
                } else {
                    stColor.copy(alpha = if (colors.isDark) 0.16f else 0.12f)
                }
            val isSel = pane.blockId == selectedBlockId
            val strokeColor =
                when {
                    isSel -> colors.accent
                    pane.focused -> stColor.copy(alpha = 0.90f)
                    else -> stColor.copy(alpha = 0.45f)
                }
            val strokeW = if (isSel || pane.focused) 1.5.dp.toPx() else 1.dp.toPx()

            drawRoundRect(
                color = fillColor,
                topLeft = Offset(left, top),
                size = Size(width, height),
                cornerRadius = corner,
            )
            drawRoundRect(
                color = strokeColor,
                topLeft = Offset(left, top),
                size = Size(width, height),
                cornerRadius = corner,
                style = Stroke(width = strokeW),
            )

            // Status dot + monogram + title drawn natively inside the tiled pane rect.
            val dotRadius = 3.2.dp.toPx()
            val inset = 8.dp.toPx()
            if (width > inset * 2.5f && height > 24.dp.toPx()) {
                drawCircle(
                    color = stColor,
                    radius = dotRadius,
                    center = Offset(left + inset + dotRadius, top + inset + dotRadius + 2f),
                )
                val availW =
                    (width - inset * 2f - dotRadius * 2f - 6.dp.toPx()).toInt().coerceAtLeast(1)
                val badgeLayout =
                    textMeasurer.measure(
                        text = "${pane.agent.monogram}  ${pane.title}",
                        style = RexType.fs2xs.copy(color = colors.textStrong),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        constraints = Constraints(maxWidth = availW),
                    )
                drawText(
                    textLayoutResult = badgeLayout,
                    topLeft =
                        Offset(
                            left + inset + dotRadius * 2f + 6.dp.toPx(),
                            top + inset - 1.dp.toPx(),
                        ),
                )
            }
            if (height > 46.dp.toPx() && width > 56.dp.toPx()) {
                val stateLayout =
                    textMeasurer.measure(
                        text = pane.state.label.lowercase(),
                        style = RexType.fs2xsMono.copy(color = stColor),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        constraints =
                            Constraints(maxWidth = (width - inset * 2f).toInt().coerceAtLeast(1)),
                    )
                drawText(
                    textLayoutResult = stateLayout,
                    topLeft = Offset(left + inset, top + height - inset - stateLayout.size.height),
                )
            }
        }
    }
}
