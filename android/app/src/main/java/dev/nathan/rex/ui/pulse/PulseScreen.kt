package dev.nathan.rex.ui.pulse

import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BackendFilter
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.HomeView
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.PulseFilter
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.SessionGroup
import dev.nathan.rex.model.StateCounts
import dev.nathan.rex.state.PromptConfirmState
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.theme.RexMotion
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.AgentMarkBadge
import dev.nathan.rex.ui.components.AttentionJumpChip
import dev.nathan.rex.ui.components.ConnectionIssueBanner
import dev.nathan.rex.ui.components.ConnectionPill
import dev.nathan.rex.ui.components.EmptyHostState
import dev.nathan.rex.ui.components.FixedHeightInlinePromptBar
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.SourceBadge
import dev.nathan.rex.ui.components.StatusDot

private data class PulseSection(
    val key: String,
    val title: String,
    val accentColor: Color,
    val blocks: List<BlockSummary>,
)

@Composable
fun HomeTopBar(
    uiState: RexUiState,
    onHostPillClick: () -> Unit,
    onSearchClick: () -> Unit,
    onAttentionJumpClick: () -> Unit,
    onSettingsClick: () -> Unit,
    onNewSessionClick: () -> Unit,
    onSelectHomeView: (HomeView) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    Column(
        modifier = modifier.fillMaxWidth().background(colors.bg),
    ) {
        Row(
            modifier =
                Modifier.fillMaxWidth()
                    .height(RexSizes.headerHeight)
                    .padding(horizontal = RexSpacing.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Box(
                modifier = Modifier.weight(1f),
                contentAlignment = Alignment.CenterStart,
            ) {
                ConnectionPill(
                    status = uiState.connection,
                    onClick = onHostPillClick,
                )
            }
            IconButton(
                onClick = onSearchClick,
                modifier = Modifier.size(RexSizes.touchTargetMin),
            ) {
                Icon(
                    imageVector = RexIcons.Search,
                    contentDescription = "Search sessions and transcripts",
                    tint = colors.text,
                    modifier = Modifier.size(20.dp),
                )
            }
            AttentionJumpChip(
                attentionCount = uiState.snapshot.attentionCount,
                errorCount = uiState.snapshot.counts.error,
                onClick = onAttentionJumpClick,
            )
            IconButton(
                onClick = onSettingsClick,
                modifier = Modifier.size(RexSizes.touchTargetMin),
            ) {
                Icon(
                    imageVector = RexIcons.Settings,
                    contentDescription = "Settings and hosts",
                    tint = colors.textDim,
                    modifier = Modifier.size(20.dp),
                )
            }
        }

        Row(
            modifier =
                Modifier.fillMaxWidth()
                    .padding(horizontal = RexSpacing.s4)
                    .padding(bottom = RexSpacing.s2),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            SegmentedPill(
                items = listOf(HomeView.PULSE to "Inbox", HomeView.SPACES to "Spaces"),
                selected = uiState.homeView,
                onSelect = onSelectHomeView,
                modifier = Modifier.weight(1f),
                compact = true,
            )
            Surface(
                onClick = onNewSessionClick,
                shape = RoundedCornerShape(RexRadii.pill),
                color = colors.bgPanel,
                border = BorderStroke(RexSizes.hairline, colors.border),
                modifier = Modifier.height(38.dp).semantics { contentDescription = "New session" },
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Icon(
                        imageVector = RexIcons.Add,
                        contentDescription = null,
                        tint = colors.accent,
                        modifier = Modifier.size(16.dp),
                    )
                    Text(text = "New", style = RexType.fsXs, color = colors.textStrong)
                }
            }
        }
    }
}

@Composable
fun PulseScreen(
    uiState: RexUiState,
    bottomContentPaddingDp: Int,
    onSelectFilter: (PulseFilter) -> Unit,
    onToggleAgent: (AgentKind) -> Unit,
    onToggleSession: (String) -> Unit,
    onClearFilters: () -> Unit,
    onToggleSection: (String) -> Unit,
    onOpenBlock: (String) -> Unit,
    onTogglePin: (String) -> Unit,
    onMarkRead: (String) -> Unit,
    onAttachVoice: (BlockSummary) -> Unit,
    onInterruptBlock: (String) -> Unit,
    onNotePromptSeen: (PromptCard) -> Unit,
    onPromptOptionTap: (PromptCard, PromptOption) -> Unit,
    onPromptConfirmTap: (PromptCard) -> Unit,
    onPromptCancelConfirm: (PromptCard) -> Unit,
    onOpenTailscale: () -> Unit,
    onSwitchDirect: () -> Unit,
    onSwitchDemo: () -> Unit,
    onOpenSettings: () -> Unit,
    modifier: Modifier = Modifier,
    onSelectBackend: (BackendFilter) -> Unit = {},
) {
    val colors = RexThemeTokens.colors
    val showHerdrChrome = uiState.showHerdrChrome
    var pendingInterruptBlock by remember { mutableStateOf<BlockSummary?>(null) }

    val filtered =
        remember(
            uiState.snapshot.blocks,
            uiState.activeFilter,
            uiState.activeAgents,
            uiState.activeSessionIds,
            uiState.backendFilter,
        ) {
            uiState.filteredBlocks
        }

    val sections =
        remember(filtered, colors.themeId) {
            buildList {
                val pinned = filtered.filter { it.pinned }
                val unpinned = filtered.filterNot { it.pinned }
                if (pinned.isNotEmpty()) {
                    add(PulseSection("pinned", "Pinned", colors.accent, pinned))
                }
                val blocked = unpinned.filter { it.state == BlockState.BLOCKED }
                if (blocked.isNotEmpty()) {
                    add(PulseSection("blocked", "Needs you", colors.statusBlocked, blocked))
                }
                val errored = unpinned.filter { it.state == BlockState.ERROR }
                if (errored.isNotEmpty()) {
                    add(PulseSection("error", "Error", colors.statusError, errored))
                }
                val working = unpinned.filter { it.state == BlockState.WORKING }
                if (working.isNotEmpty()) {
                    add(PulseSection("working", "Working", colors.statusWorking, working))
                }
                val done = unpinned.filter { it.state == BlockState.DONE }
                if (done.isNotEmpty()) {
                    add(PulseSection("done", "Done", colors.statusDone, done))
                }
                val idle = unpinned.filter { it.state == BlockState.IDLE }
                if (idle.isNotEmpty()) {
                    add(PulseSection("idle", "Idle", colors.statusIdle, idle))
                }
            }
        }

    val referenceIso = if (uiState.connection.isDemo) uiState.snapshot.generatedAt else null

    Column(modifier = modifier.fillMaxSize().background(colors.bg)) {
        FilterRail(
            counts = uiState.snapshot.counts,
            sessions = uiState.snapshot.sessions,
            activeFilter = uiState.activeFilter,
            activeAgents = uiState.activeAgents,
            activeSessionIds = uiState.activeSessionIds,
            hasActiveFilters = uiState.hasActiveFilters,
            onSelectFilter = onSelectFilter,
            onToggleAgent = onToggleAgent,
            onToggleSession = onToggleSession,
            onClearFilters = onClearFilters,
            showBackendFilter = showHerdrChrome,
            backendFilter = uiState.backendFilter,
            onSelectBackend = onSelectBackend,
        )

        Box(modifier = Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

        if (uiState.snapshot.blocks.isEmpty()) {
            EmptyHostState(
                status = uiState.connection,
                onOpenTailscale = onOpenTailscale,
                onSwitchDirect = onSwitchDirect,
                onSwitchDemo = onSwitchDemo,
                onOpenSettings = onOpenSettings,
            )
        } else {
            val listState = rememberLazyListState()
            LaunchedEffect(uiState.activeFilter, uiState.activeAgents, uiState.activeSessionIds) {
                listState.scrollToItem(0)
            }
            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize(),
                contentPadding =
                    PaddingValues(
                        start = RexSpacing.s4,
                        end = RexSpacing.s4,
                        top = RexSpacing.s2,
                        bottom = bottomContentPaddingDp.dp,
                    ),
                verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                if (uiState.connection.banner != dev.nathan.rex.transport.ConnectionBanner.NONE) {
                    item(key = "connection_banner") {
                        ConnectionIssueBanner(
                            status = uiState.connection,
                            onOpenTailscale = onOpenTailscale,
                            onSwitchDirect = onSwitchDirect,
                            onSwitchDemo = onSwitchDemo,
                            modifier = Modifier.padding(bottom = RexSpacing.s1),
                        )
                    }
                }

                if (filtered.isEmpty()) {
                    item(key = "empty_filter") {
                        Column(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 48.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                        ) {
                            Text(
                                text = "No panes match these filters",
                                style = RexType.fsMdMedium,
                                color = colors.textStrong,
                            )
                            TextButton(onClick = onClearFilters) {
                                Text("Clear filters", color = colors.accent)
                            }
                        }
                    }
                }

                for (section in sections) {
                    val collapsed = section.key in uiState.collapsedSections
                    item(key = "section:${section.key}") {
                        PulseSectionHeader(
                            title = section.title,
                            count = section.blocks.size,
                            accent = section.accentColor,
                            collapsed = collapsed,
                            onToggle = { onToggleSection(section.key) },
                        )
                    }
                    if (!collapsed) {
                        // Invariant 1: ALWAYS key by FULL UUIDv7 blockId — NEVER truncate!
                        items(items = section.blocks, key = { it.blockId }) { block ->
                            SwipeableSessionCard(
                                block = block,
                                selected = block.blockId == uiState.selectedBlockId,
                                referenceIso = referenceIso,
                                promptConfirm = uiState.promptConfirm,
                                showSourceBadge = showHerdrChrome,
                                onOpen = { onOpenBlock(block.blockId) },
                                onTogglePin = { onTogglePin(block.blockId) },
                                onMarkRead = { onMarkRead(block.blockId) },
                                onAttachVoice = { onAttachVoice(block) },
                                onRequestInterrupt = {
                                    if (block.state == BlockState.WORKING) {
                                        pendingInterruptBlock = block
                                    } else {
                                        onInterruptBlock(block.blockId)
                                    }
                                },
                                onNotePromptSeen = onNotePromptSeen,
                                onPromptOptionTap = onPromptOptionTap,
                                onPromptConfirmTap = onPromptConfirmTap,
                                onPromptCancelConfirm = onPromptCancelConfirm,
                            )
                        }
                    }
                }
            }
        }
    }

    pendingInterruptBlock?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingInterruptBlock = null },
            containerColor = colors.bgPanel,
            titleContentColor = colors.textStrong,
            textContentColor = colors.text,
            title = { Text("Interrupt ${target.title}?") },
            text = { Text("Sends Ctrl-C to the running foreground process in this pane.") },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingInterruptBlock = null
                        onInterruptBlock(target.blockId)
                    },
                ) {
                    Text("Send ^C", color = colors.statusError)
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingInterruptBlock = null }) {
                    Text("Cancel", color = colors.textDim)
                }
            },
        )
    }
}

@Composable
private fun FilterRail(
    counts: StateCounts,
    sessions: List<SessionGroup>,
    activeFilter: PulseFilter,
    activeAgents: Set<AgentKind>,
    activeSessionIds: Set<String>,
    hasActiveFilters: Boolean,
    onSelectFilter: (PulseFilter) -> Unit,
    onToggleAgent: (AgentKind) -> Unit,
    onToggleSession: (String) -> Unit,
    onClearFilters: () -> Unit,
    showBackendFilter: Boolean = false,
    backendFilter: BackendFilter = BackendFilter.ALL,
    onSelectBackend: (BackendFilter) -> Unit = {},
) {
    val colors = RexThemeTokens.colors
    val scroll = rememberScrollState()

    Row(
        modifier =
            Modifier.fillMaxWidth()
                .horizontalScroll(scroll)
                .padding(horizontal = RexSpacing.s4, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (hasActiveFilters) {
            RailChip(
                label = "Clear",
                count = null,
                selected = false,
                dotColor = null,
                accentColor = colors.statusBlocked,
                onClick = onClearFilters,
                leadingIcon = {
                    Icon(
                        imageVector = RexIcons.Close,
                        contentDescription = null,
                        tint = colors.statusBlocked,
                        modifier = Modifier.size(13.dp),
                    )
                },
            )
        }

        for (filter in PulseFilter.entries) {
            val count =
                when (filter) {
                    PulseFilter.ALL -> counts.all
                    PulseFilter.NEEDS_YOU -> counts.needsYou
                    PulseFilter.WORKING -> counts.working
                    PulseFilter.DONE -> counts.done
                    PulseFilter.IDLE -> counts.idle
                    PulseFilter.PINNED -> counts.pinned
                }
            val dot =
                when (filter) {
                    PulseFilter.NEEDS_YOU -> if (counts.needsYou > 0) colors.statusBlocked else null
                    PulseFilter.WORKING -> if (counts.working > 0) colors.statusWorking else null
                    PulseFilter.DONE -> if (counts.done > 0) colors.statusDone else null
                    else -> null
                }
            RailChip(
                label = filter.label,
                count = count.takeIf { it > 0 },
                selected = activeFilter == filter,
                dotColor = dot,
                accentColor = colors.accent,
                onClick = { onSelectFilter(filter) },
            )
        }

        RailDivider()

        if (showBackendFilter) {
            // All | Rex | Herdr: only when Herdr is connected or present.
            for (backend in BackendFilter.entries) {
                RailChip(
                    label = backend.label,
                    count = null,
                    selected = backendFilter == backend,
                    dotColor = null,
                    accentColor = colors.accent,
                    onClick = { onSelectBackend(backend) },
                )
            }
            RailDivider()
        }

        for (agent in AgentKind.entries) {
            RailChip(
                label = agent.displayName,
                count = null,
                selected = agent in activeAgents,
                dotColor = colors.agentColor(agent),
                accentColor = colors.agentColor(agent),
                onClick = { onToggleAgent(agent) },
            )
        }

        if (sessions.isNotEmpty()) {
            RailDivider()
            for (session in sessions) {
                RailChip(
                    label = session.label,
                    count = null,
                    selected = session.sessionId in activeSessionIds,
                    dotColor = null,
                    accentColor = colors.accent,
                    onClick = { onToggleSession(session.sessionId) },
                )
            }
        }
    }
}

@Composable
private fun RailDivider() {
    val colors = RexThemeTokens.colors
    Box(modifier = Modifier.width(1.dp).height(18.dp).background(colors.border))
}

@Composable
private fun RailChip(
    label: String,
    count: Int?,
    selected: Boolean,
    dotColor: Color?,
    accentColor: Color,
    onClick: () -> Unit,
    leadingIcon: (@Composable () -> Unit)? = null,
) {
    val colors = RexThemeTokens.colors
    val bg by
        animateColorAsState(
            targetValue = if (selected) accentColor.copy(alpha = 0.16f) else colors.bgPanel,
            animationSpec = tween(RexMotion.DUR_FAST_MS),
            label = "chip_bg",
        )
    val stroke = if (selected) accentColor.copy(alpha = 0.65f) else colors.border
    val textColor = if (selected) colors.textStrong else colors.textDim

    // 44dp vertical touch target wrapping a crisp 34dp visual pill (docs/design-tokens.md).
    Box(
        modifier =
            Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin)
                .clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier =
                Modifier.height(32.dp)
                    .clip(RoundedCornerShape(RexRadii.pill))
                    .background(bg)
                    .border(RexSizes.hairline, stroke, RoundedCornerShape(RexRadii.pill))
                    .padding(horizontal = 11.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            if (leadingIcon != null) {
                leadingIcon()
            } else if (dotColor != null) {
                Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(dotColor))
            }
            Text(
                text = label,
                style =
                    RexType.fsSm.copy(
                        fontWeight = if (selected) FontWeight.Medium else FontWeight.Normal,
                    ),
                color = textColor,
                maxLines = 1,
            )
            if (count != null) {
                Text(
                    text = count.toString(),
                    style = RexType.fs2xsMono,
                    color = if (selected) accentColor else colors.textDim,
                    maxLines = 1,
                )
            }
        }
    }
}

@Composable
private fun PulseSectionHeader(
    title: String,
    count: Int,
    accent: Color,
    collapsed: Boolean,
    onToggle: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val rotation by
        animateFloatAsState(
            targetValue = if (collapsed) -90f else 0f,
            animationSpec = tween(RexMotion.DUR_FAST_MS),
            label = "chevron_rot",
        )
    Row(
        modifier =
            Modifier.fillMaxWidth()
                .defaultMinSize(minHeight = 36.dp)
                .clickable(role = Role.Button, onClick = onToggle)
                .padding(top = 6.dp, bottom = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(accent))
        Text(
            text = title.uppercase(),
            style =
                RexType.fs2xs.copy(
                    letterSpacing =
                        androidx.compose.ui.unit.TextUnit(
                            0.6f,
                            androidx.compose.ui.unit.TextUnitType.Sp,
                        ),
                ),
            color = colors.textDim,
        )
        Text(text = count.toString(), style = RexType.fs2xsMono, color = colors.textDim)
        Spacer(Modifier.weight(1f))
        Icon(
            imageVector = RexIcons.ExpandMore,
            contentDescription = if (collapsed) "Expand $title" else "Collapse $title",
            tint = colors.textDim,
            modifier = Modifier.size(16.dp).rotate(rotation),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SwipeableSessionCard(
    block: BlockSummary,
    selected: Boolean,
    referenceIso: String?,
    promptConfirm: PromptConfirmState,
    showSourceBadge: Boolean,
    onOpen: () -> Unit,
    onTogglePin: () -> Unit,
    onMarkRead: () -> Unit,
    onAttachVoice: () -> Unit,
    onRequestInterrupt: () -> Unit,
    onNotePromptSeen: (PromptCard) -> Unit,
    onPromptOptionTap: (PromptCard, PromptOption) -> Unit,
    onPromptConfirmTap: (PromptCard) -> Unit,
    onPromptCancelConfirm: (PromptCard) -> Unit,
) {
    val colors = RexThemeTokens.colors
    val dismissState =
        rememberSwipeToDismissBoxState(
            confirmValueChange = { value ->
                when (value) {
                    SwipeToDismissBoxValue.StartToEnd -> {
                        if (block.unread) {
                            onMarkRead()
                        } else {
                            onTogglePin()
                        }
                        false
                    }
                    SwipeToDismissBoxValue.EndToStart -> {
                        if (block.state == BlockState.WORKING) {
                            onRequestInterrupt()
                        } else {
                            onAttachVoice()
                        }
                        false
                    }
                    SwipeToDismissBoxValue.Settled -> false
                }
            },
        )

    SwipeToDismissBox(
        state = dismissState,
        backgroundContent = {
            val dir = dismissState.dismissDirection
            val bg =
                when (dir) {
                    SwipeToDismissBoxValue.StartToEnd -> colors.accentTint
                    SwipeToDismissBoxValue.EndToStart ->
                        if (block.state == BlockState.WORKING) {
                            colors.statusErrorTint
                        } else {
                            colors.statusDoneTint
                        }
                    else -> Color.Transparent
                }
            Row(
                modifier =
                    Modifier.fillMaxSize()
                        .clip(RoundedCornerShape(RexRadii.lg))
                        .background(bg)
                        .padding(horizontal = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement =
                    if (dir == SwipeToDismissBoxValue.EndToStart) {
                        Arrangement.End
                    } else {
                        Arrangement.Start
                    },
            ) {
                if (dir == SwipeToDismissBoxValue.StartToEnd) {
                    Icon(
                        imageVector =
                            if (block.unread) RexIcons.CheckCircleOutline else RexIcons.PushPin,
                        contentDescription = null,
                        tint = colors.accent,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text =
                            if (block.unread) {
                                "Mark read"
                            } else if (block.pinned) {
                                "Unpin"
                            } else {
                                "Pin"
                            },
                        style = RexType.fsXs,
                        color = colors.accent,
                    )
                } else if (dir == SwipeToDismissBoxValue.EndToStart) {
                    val isWork = block.state == BlockState.WORKING
                    Text(
                        text = if (isWork) "Interrupt ^C" else "Voice attach",
                        style = RexType.fsXs,
                        color = if (isWork) colors.statusError else colors.statusDone,
                    )
                    Spacer(Modifier.width(6.dp))
                    Icon(
                        imageVector = if (isWork) RexIcons.Stop else RexIcons.GraphicEq,
                        contentDescription = null,
                        tint = if (isWork) colors.statusError else colors.statusDone,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        },
        content = {
            SessionCard(
                block = block,
                selected = selected,
                referenceIso = referenceIso,
                promptConfirm = promptConfirm,
                showSourceBadge = showSourceBadge,
                onOpen = onOpen,
                onNotePromptSeen = onNotePromptSeen,
                onPromptOptionTap = onPromptOptionTap,
                onPromptConfirmTap = onPromptConfirmTap,
                onPromptCancelConfirm = onPromptCancelConfirm,
            )
        },
    )
}

/** Crisp max-3-line Session Card + fixed-height (`52.dp`) inline prompt strip when blocked. */
@Composable
fun SessionCard(
    block: BlockSummary,
    selected: Boolean,
    referenceIso: String?,
    promptConfirm: PromptConfirmState,
    onOpen: () -> Unit,
    onNotePromptSeen: (PromptCard) -> Unit,
    onPromptOptionTap: (PromptCard, PromptOption) -> Unit,
    onPromptConfirmTap: (PromptCard) -> Unit,
    onPromptCancelConfirm: (PromptCard) -> Unit,
    modifier: Modifier = Modifier,
    showSourceBadge: Boolean = false,
) {
    val colors = RexThemeTokens.colors
    val isBlocked = block.state == BlockState.BLOCKED
    val isError = block.state == BlockState.ERROR
    val leftAccent =
        when {
            isBlocked -> colors.statusBlocked
            isError -> colors.statusError
            selected -> colors.accent
            else -> null
        }
    val cardBorder =
        when {
            selected -> colors.accent.copy(alpha = 0.75f)
            isBlocked -> colors.statusBlocked.copy(alpha = 0.55f)
            isError -> colors.statusError.copy(alpha = 0.45f)
            else -> colors.border
        }
    val relTime =
        remember(block.updatedAt, referenceIso) {
            PulseRules.relativeTimeLabel(block.updatedAt, referenceIso)
        }
    val bodyLine =
        block.prompt?.question?.takeIf { it.isNotBlank() && block.lastWords.isBlank() }
            ?: block.lastWords.ifBlank { block.cwd }

    val metaParts =
        remember(block) {
            buildList {
                    block.branch
                        ?.takeIf { it.isNotBlank() }
                        ?.let { b ->
                            add(if (block.dirty) "$b*" else b)
                        }
                    val loc =
                        listOf(block.sessionLabel, block.windowLabel)
                            .filter { it.isNotBlank() }
                            .joinToString(" › ")
                    if (loc.isNotBlank()) add(loc)
                    if (block.ports.isNotEmpty()) {
                        add(block.ports.take(2).joinToString(" ") { ":$it" })
                    }
                }
                .joinToString(" · ")
        }

    Surface(
        onClick = onOpen,
        shape = RoundedCornerShape(RexRadii.lg),
        color = if (selected) colors.bgElevated else colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, cardBorder),
        modifier = modifier.fillMaxWidth(),
    ) {
        Box(modifier = Modifier.fillMaxWidth()) {
            if (leftAccent != null) {
                Box(
                    modifier = Modifier.matchParentSize().padding(end = 0.dp),
                ) {
                    Box(
                        modifier = Modifier.width(3.dp).fillMaxHeight().background(leftAccent),
                    )
                }
            }

            Column(
                modifier =
                    Modifier.fillMaxWidth()
                        .padding(
                            start = if (leftAccent != null) 14.dp else RexSpacing.s3,
                            end = RexSpacing.s3,
                            top = RexSpacing.s3,
                            bottom = RexSpacing.s3,
                        ),
                verticalArrangement = Arrangement.spacedBy(5.dp),
            ) {
                // Line 1: Agent mark + Title + pin/mute + status dot + relative time.
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    AgentMarkBadge(agent = block.agent)
                    Text(
                        text = block.title.ifBlank { block.windowLabel },
                        style = RexType.fsLg,
                        color = colors.textStrong,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (block.pinned) {
                        Icon(
                            imageVector = RexIcons.PushPin,
                            contentDescription = "Pinned",
                            tint = colors.accent,
                            modifier = Modifier.size(13.dp),
                        )
                    }
                    if (block.muted) {
                        Icon(
                            imageVector = RexIcons.NotificationsOff,
                            contentDescription = "Muted",
                            tint = colors.textDim,
                            modifier = Modifier.size(13.dp),
                        )
                    }
                    if (block.state == BlockState.WORKING && block.progress != null) {
                        Text(
                            text = "${block.progress}%",
                            style = RexType.fs2xsMono,
                            color = colors.statusWorking,
                        )
                    }
                    StatusDot(state = block.state)
                    if (relTime.isNotEmpty()) {
                        Text(
                            text = relTime,
                            style = RexType.fsXsMono,
                            color = colors.textDim,
                            maxLines = 1,
                        )
                    }
                }

                // Inline 2dp progress hairline when working with progress.
                if (block.state == BlockState.WORKING && block.progress != null) {
                    val fraction = (block.progress.coerceIn(0, 100)) / 100f
                    Box(
                        modifier =
                            Modifier.fillMaxWidth()
                                .height(2.dp)
                                .clip(RoundedCornerShape(1.dp))
                                .background(colors.bgElevated),
                    ) {
                        Box(
                            modifier =
                                Modifier.fillMaxWidth(fraction)
                                    .fillMaxHeight()
                                    .background(colors.statusWorking),
                        )
                    }
                }

                // Line 2: Body preview (single line — max 3 content lines total per card).
                Text(
                    text = bodyLine,
                    style = RexType.fsMd,
                    color = if (block.unread) colors.textStrong else colors.text,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )

                // Line 3: Quiet meta strip.
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (showSourceBadge) {
                        SourceBadge(block = block)
                    }
                    Text(
                        text = metaParts,
                        style = RexType.fsXs.copy(fontFamily = FontFamily.Monospace),
                        color = colors.textDim,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    if (block.elevatedChildStatus) {
                        Box(
                            modifier =
                                Modifier.clip(RoundedCornerShape(RexRadii.pill))
                                    .background(colors.statusBlockedTint)
                                    .padding(horizontal = 6.dp, vertical = 1.dp),
                        ) {
                            Text(
                                text = "subagent",
                                style = RexType.fs2xs,
                                color = colors.statusBlocked,
                            )
                        }
                    }
                    if (block.voiceAttached) {
                        Box(
                            modifier =
                                Modifier.clip(RoundedCornerShape(RexRadii.pill))
                                    .background(colors.statusDoneTint)
                                    .padding(horizontal = 6.dp, vertical = 1.dp),
                        ) {
                            Text(
                                text = "voice",
                                style = RexType.fs2xs,
                                color = colors.statusDone,
                            )
                        }
                    }
                    if (block.unread) {
                        Box(
                            modifier =
                                Modifier.defaultMinSize(minWidth = 18.dp)
                                    .height(18.dp)
                                    .clip(CircleShape)
                                    .background(colors.accentTint)
                                    .padding(horizontal = 5.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                text = block.unreadCount.coerceAtLeast(1).toString(),
                                style = RexType.fs2xsMono.copy(fontWeight = FontWeight.SemiBold),
                                color = colors.accent,
                            )
                        }
                    }
                }

                // Inline fixed-height (52dp) prompt bar strictly on blocked cards with prompt.
                val prompt = block.prompt
                if (isBlocked && prompt != null && prompt.options.isNotEmpty()) {
                    Spacer(Modifier.height(3.dp))
                    FixedHeightInlinePromptBar(
                        prompt = prompt,
                        confirmState = promptConfirm,
                        onNoteSeen = onNotePromptSeen,
                        onOptionTap = onPromptOptionTap,
                        onConfirmTap = onPromptConfirmTap,
                        onCancelConfirm = onPromptCancelConfirm,
                        onOpenOverflow = onOpen,
                    )
                }
            }
        }
    }
}
