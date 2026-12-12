package dev.nathan.rex.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.nathan.rex.BuildConfig
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.HomeView
import dev.nathan.rex.model.StateSnapshot
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.state.RexAppViewModel
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexTheme
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.transport.NamedKey
import dev.nathan.rex.ui.components.ProvideStatusPulse
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.SyncDialogSystemBarPolarity
import dev.nathan.rex.ui.detail.SessionDetailScreen
import dev.nathan.rex.ui.detail.keyBarShown
import dev.nathan.rex.ui.pulse.HomeTopBar
import dev.nathan.rex.ui.pulse.PulseScreen
import dev.nathan.rex.ui.search.SearchScreen
import dev.nathan.rex.ui.settings.SettingsScreen
import dev.nathan.rex.ui.share.SharePickerScreen
import dev.nathan.rex.ui.spaces.SpacesScreen
import dev.nathan.rex.ui.voice.FloatingVoiceCapsule
import dev.nathan.rex.ui.voice.VoiceSheet

@Composable
fun RexAppRoot(
    viewModel: RexAppViewModel,
    onSystemBarPolarityChange: (isDarkTheme: Boolean) -> Unit,
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val context = LocalContext.current

    LaunchedEffect(uiState.themeId.isDark) {
        onSystemBarPolarityChange(uiState.themeId.isDark)
    }

    // Request runtime audio permissions ONLY on explicit user voice/dictate action — NEVER on
    // launch!
    var pendingAudioAction by remember { mutableStateOf<(() -> Unit)?>(null) }
    val permLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
            val action = pendingAudioAction
            pendingAudioAction = null
            action?.invoke()
        }

    val runWithAudioPermissions: (() -> Unit) -> Unit = { action ->
        if (uiState.voice.isDemo || uiState.transportMode == TransportMode.DEMO) {
            action()
        } else {
            val needed = buildList {
                if (
                    ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) !=
                        PackageManager.PERMISSION_GRANTED
                ) {
                    add(Manifest.permission.RECORD_AUDIO)
                }
                if (
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                        ContextCompat.checkSelfPermission(
                            context,
                            Manifest.permission.BLUETOOTH_CONNECT,
                        ) != PackageManager.PERMISSION_GRANTED
                ) {
                    add(Manifest.permission.BLUETOOTH_CONNECT)
                }
                if (
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        ContextCompat.checkSelfPermission(
                            context,
                            Manifest.permission.POST_NOTIFICATIONS,
                        ) != PackageManager.PERMISSION_GRANTED
                ) {
                    add(Manifest.permission.POST_NOTIFICATIONS)
                }
            }
            if (needed.isEmpty()) {
                action()
            } else {
                pendingAudioAction = action
                permLauncher.launch(needed.toTypedArray())
            }
        }
    }

    RexTheme(themeId = uiState.themeId) {
        ProvideStatusPulse(active = uiState.snapshot.counts.working > 0) {
            val colors = RexThemeTokens.colors

            BackHandler(
                enabled =
                    uiState.pendingShare != null ||
                        uiState.showSearch ||
                        uiState.showSettings ||
                        uiState.selectedBlockId != null,
            ) {
                when {
                    uiState.pendingShare != null -> viewModel.cancelShare()
                    uiState.showSearch -> viewModel.closeSearch()
                    uiState.showSettings -> viewModel.closeSettings()
                    uiState.selectedBlockId != null -> viewModel.navigateBackFromDetail()
                }
            }

            BoxWithConstraints(modifier = Modifier.fillMaxSize().background(colors.bg)) {
                val isWide = maxWidth >= 700.dp
                val selectedBlock = uiState.selectedBlock

                // Quick-key rail plus composer of the open detail screen, 0 when none is up.
                var detailDockHeightPx by remember { mutableIntStateOf(0) }

                val pendingShare = uiState.pendingShare

                when {
                    pendingShare != null -> {
                        SharePickerScreen(
                            payload = pendingShare,
                            blocks = uiState.snapshot.blocks,
                            onPick = viewModel::deliverShare,
                            onCancel = viewModel::cancelShare,
                        )
                    }

                    uiState.showSearch -> {
                        SearchScreen(
                            uiState = uiState,
                            onBack = viewModel::closeSearch,
                            onQueryChange = { viewModel.onSearchQueryChange(it) },
                            onScopeChange = viewModel::setSearchScope,
                            onOpenBlock = { id, tab -> viewModel.openBlock(id, explicitTab = tab) },
                        )
                    }

                    uiState.showSettings -> {
                        SettingsScreen(
                            uiState = uiState,
                            onBack = viewModel::closeSettings,
                            onSelectTransport = { viewModel.switchTransport(it) },
                            onSaveHostUrls = viewModel::saveHostUrls,
                            onTestConnection = viewModel::testConnection,
                            onOpenTailscale = viewModel::openTailscaleApp,
                            onSelectTheme = viewModel::setTheme,
                            onUpdateFontSp = viewModel::updateTerminalFontSp,
                            onToggleWrap = viewModel::toggleTerminalWrap,
                            onSaveBosunDeviceId = viewModel::saveBosunDeviceId,
                            onSetPttDefault = viewModel::voiceSetPushToTalk,
                            onSetPromptWatch = viewModel::setPromptWatchEnabled,
                            onSetLiveChip = viewModel::setLiveChipEnabled,
                            onSetOpenOnTerminal = viewModel::setOpenOnTerminal,
                            onSetDirectTyping = viewModel::setTerminalDirectTyping,
                            onSetAutoFit = viewModel::setTerminalAutoFit,
                        )
                    }

                    isWide -> {
                        Row(modifier = Modifier.fillMaxSize().statusBarsPadding()) {
                            HomePaneColumn(
                                uiState = uiState,
                                viewModel = viewModel,
                                bottomPaddingDp = 28,
                                modifier = Modifier.width(348.dp).fillMaxHeight(),
                            )
                            Box(
                                Modifier.width(RexSizes.hairline)
                                    .fillMaxHeight()
                                    .background(colors.border),
                            )
                            if (selectedBlock != null) {
                                SessionDetailHost(
                                    uiState = uiState,
                                    block = selectedBlock,
                                    showBackButton = false,
                                    viewModel = viewModel,
                                    runWithAudioPermissions = runWithAudioPermissions,
                                    onDockHeightChanged = { detailDockHeightPx = it },
                                    modifier = Modifier.weight(1f).fillMaxHeight(),
                                )
                            } else {
                                Box(
                                    modifier = Modifier.weight(1f).fillMaxHeight(),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    Text(
                                        text = "Select a Rex pane from Inbox or Spaces",
                                        style = RexType.fsMd,
                                        color = colors.textDim,
                                    )
                                }
                            }
                        }
                    }

                    selectedBlock != null -> {
                        SessionDetailHost(
                            uiState = uiState,
                            block = selectedBlock,
                            showBackButton = true,
                            viewModel = viewModel,
                            runWithAudioPermissions = runWithAudioPermissions,
                            onDockHeightChanged = { detailDockHeightPx = it },
                            modifier = Modifier.fillMaxSize().statusBarsPadding(),
                        )
                    }

                    else -> {
                        HomePaneColumn(
                            uiState = uiState,
                            viewModel = viewModel,
                            bottomPaddingDp = 88,
                            modifier =
                                Modifier.fillMaxSize().statusBarsPadding().navigationBarsPadding(),
                        )
                    }
                }

                // Persistent Floating Voice Capsule — positioned so it NEVER covers the
                // Composer's Send or the Terminal quick-key rail.
                val showCapsule = !uiState.showSearch && !uiState.showSettings
                if (showCapsule) {
                    // The dock sits under the detail pane on a phone and a wide screen alike.
                    val dockVisible =
                        selectedBlock != null && uiState.detailTab != DetailTab.INSPECT
                    val capsuleBottom =
                        voiceCapsuleBottomInset(
                            dockVisible = dockVisible,
                            measuredDock = with(LocalDensity.current) { detailDockHeightPx.toDp() },
                            quickKeysShown =
                                keyBarShown(uiState.detailTab, uiState.quickKeysExpanded),
                        )

                    // A docked prompt card fills the space above the dock, so the capsule
                    // steps aside until it is answered.
                    val hasDockedPrompt = dockVisible && selectedBlock?.prompt != null
                    if (!hasDockedPrompt) {
                        FloatingVoiceCapsule(
                            voice = uiState.voice,
                            onTapOpenSheet = { viewModel.setVoiceSheetVisible(true) },
                            onPttPress = {
                                runWithAudioPermissions { viewModel.voiceSetPttHeld(true) }
                            },
                            onPttRelease = {
                                if (uiState.voice.pttHeld) viewModel.voiceSetPttHeld(false)
                            },
                            modifier =
                                Modifier.align(Alignment.BottomEnd)
                                    .navigationBarsPadding()
                                    .padding(end = RexSpacing.s4, bottom = capsuleBottom),
                        )
                    }
                }

                // Transient editorial toast pill.
                AnimatedVisibility(
                    visible = uiState.toastMessage != null,
                    enter = fadeIn(),
                    exit = fadeOut(),
                    modifier =
                        Modifier.align(Alignment.TopCenter)
                            .statusBarsPadding()
                            .padding(top = 56.dp, start = 20.dp, end = 20.dp),
                ) {
                    uiState.toastMessage?.let { msg ->
                        Surface(
                            shape = RoundedCornerShape(RexRadii.pill),
                            color = colors.bgElevated,
                            border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                            shadowElevation = 6.dp,
                        ) {
                            Text(
                                text = msg,
                                style = RexType.fsXs,
                                color = colors.textStrong,
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                            )
                        }
                    }
                }
            }

            if (uiState.showVoiceSheet) {
                VoiceSheet(
                    voice = uiState.voice,
                    activeBlock = uiState.selectedBlock,
                    onDismiss = { viewModel.setVoiceSheetVisible(false) },
                    onConnect = { runWithAudioPermissions(viewModel::voiceConnect) },
                    onDisconnect = viewModel::voiceDisconnect,
                    onTalkHere = { runWithAudioPermissions(viewModel::voiceTalkHere) },
                    onToggleMute = viewModel::voiceToggleMute,
                    onSetPtt = viewModel::voiceSetPushToTalk,
                    onPttHeld = { held ->
                        if (held) {
                            runWithAudioPermissions { viewModel.voiceSetPttHeld(true) }
                        } else {
                            viewModel.voiceSetPttHeld(false)
                        }
                    },
                    onBargeIn = viewModel::voiceBargeIn,
                    onSetMode = viewModel::voiceSetMode,
                    onTakeOverAttach = { block, owner ->
                        viewModel.voiceAttachBlock(block, take = true, expect = owner)
                    },
                    onStopAgentEsc = viewModel::voiceStopAgentEsc,
                    onDismissWarning = viewModel::dismissVoiceWarning,
                )
            }

            if (uiState.showHostSheet) {
                HostQuickSwitchSheet(
                    uiState = uiState,
                    onDismiss = { viewModel.setHostSheetVisible(false) },
                    onSelectMode = { mode ->
                        viewModel.setHostSheetVisible(false)
                        viewModel.switchTransport(mode)
                    },
                    onEmulatorPreset = {
                        viewModel.setHostSheetVisible(false)
                        viewModel.applyEmulatorPreset()
                    },
                    onOpenTailscale = viewModel::openTailscaleApp,
                    onOpenSettings = { viewModel.openSettings() },
                )
            }

            if (uiState.showNewSessionSheet) {
                NewSessionSheet(
                    showBackendPicker =
                        uiState.transportMode == TransportMode.BRIDGE &&
                            (uiState.connection.herdrConnected == true ||
                                uiState.snapshot.host.herdrConnected == true),
                    onDismiss = { viewModel.setNewSessionSheetVisible(false) },
                    onCreate = viewModel::createSession,
                )
            }

            uiState.pendingCloseBlockId?.let { closeId ->
                val target = uiState.snapshot.blocks.firstOrNull { it.blockId == closeId }
                AlertDialog(
                    onDismissRequest = viewModel::cancelClosePane,
                    containerColor = colors.bgPanel,
                    titleContentColor = colors.textStrong,
                    textContentColor = colors.text,
                    title = { Text("Close active pane?") },
                    text = {
                        Text(
                            "“${target?.title ?: closeId}” is currently ${target?.state?.label?.lowercase() ?: "active"}. " +
                                "Closing terminates its terminal process.",
                        )
                    },
                    confirmButton = {
                        TextButton(
                            onClick = { viewModel.confirmClosePane(closeId, confirmed = true) },
                        ) {
                            Text("Close pane", color = colors.statusError)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = viewModel::cancelClosePane) {
                            Text("Cancel", color = colors.textDim)
                        }
                    },
                )
            }

            uiState.pendingDestructiveAction?.let { action ->
                AlertDialog(
                    onDismissRequest = viewModel::cancelDestructiveAction,
                    containerColor = colors.bgPanel,
                    titleContentColor = colors.textStrong,
                    textContentColor = colors.text,
                    title = { Text("Confirm ${action.label}?") },
                    text = { Text("${action.description}\n\nVerb: ${action.name}") },
                    confirmButton = {
                        TextButton(
                            onClick = { viewModel.runPaletteAction(action, confirmed = true) },
                        ) {
                            Text("Confirm", color = colors.statusError)
                        }
                    },
                    dismissButton = {
                        TextButton(onClick = viewModel::cancelDestructiveAction) {
                            Text("Cancel", color = colors.textDim)
                        }
                    },
                )
            }
        }
    }
}

@Composable
private fun HomePaneColumn(
    uiState: RexUiState,
    viewModel: RexAppViewModel,
    bottomPaddingDp: Int,
    modifier: Modifier = Modifier,
) {
    Column(modifier = modifier) {
        HomeTopBar(
            uiState = uiState,
            onHostPillClick = { viewModel.setHostSheetVisible(true) },
            onSearchClick = viewModel::openSearch,
            onAttentionJumpClick = viewModel::jumpToNextAttention,
            onSettingsClick = { viewModel.openSettings() },
            onNewSessionClick = { viewModel.setNewSessionSheetVisible(true) },
            onSelectHomeView = viewModel::setHomeView,
        )
        when (uiState.homeView) {
            HomeView.PULSE ->
                PulseScreen(
                    uiState = uiState,
                    bottomContentPaddingDp = bottomPaddingDp,
                    onSelectFilter = viewModel::setFilter,
                    onToggleAgent = viewModel::toggleAgentFilter,
                    onToggleSession = viewModel::toggleSessionFilter,
                    onClearFilters = viewModel::clearFilters,
                    onToggleSection = viewModel::toggleSectionCollapsed,
                    onOpenBlock = { viewModel.openBlock(it) },
                    onTogglePin = viewModel::togglePin,
                    onMarkRead = viewModel::markRead,
                    onAttachVoice = { viewModel.voiceAttachBlock(it) },
                    onInterruptBlock = { viewModel.sendTerminalKey(NamedKey.CTRL_C, it) },
                    onNotePromptSeen = viewModel::notePromptSeen,
                    onPromptOptionTap = viewModel::onPromptOptionTap,
                    onPromptConfirmTap = viewModel::onPromptConfirmTap,
                    onPromptCancelConfirm = viewModel::onPromptCancelConfirm,
                    onOpenTailscale = viewModel::openTailscaleApp,
                    onSwitchDirect = { viewModel.switchTransport(TransportMode.DIRECT) },
                    onSwitchDemo = { viewModel.switchTransport(TransportMode.DEMO) },
                    onOpenSettings = { viewModel.openSettings() },
                    onSelectBackend = viewModel::setBackendFilter,
                )

            HomeView.SPACES ->
                SpacesScreen(
                    uiState = uiState,
                    bottomContentPaddingDp = bottomPaddingDp,
                    onOpenBlock = { viewModel.openBlock(it) },
                    onCreateWindow = { viewModel.createWindow(it) },
                    onOpenTailscale = viewModel::openTailscaleApp,
                    onSwitchDirect = { viewModel.switchTransport(TransportMode.DIRECT) },
                    onSwitchDemo = { viewModel.switchTransport(TransportMode.DEMO) },
                    onOpenSettings = { viewModel.openSettings() },
                    onSelectBackend = viewModel::setBackendFilter,
                )
        }
    }
}

@Composable
private fun SessionDetailHost(
    uiState: RexUiState,
    block: dev.nathan.rex.model.BlockSummary,
    showBackButton: Boolean,
    viewModel: RexAppViewModel,
    runWithAudioPermissions: (() -> Unit) -> Unit,
    onDockHeightChanged: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    // The detail screen never reads the roster, so hand it a roster-free copy: a background card
    // changing then leaves this whole subtree skippable (only `block` matters).
    val detailState = remember(uiState) { uiState.copy(snapshot = DETACHED_ROSTER) }
    SessionDetailScreen(
        uiState = detailState,
        showSourceBadge = uiState.showHerdrChrome,
        vtSnapshot = viewModel.vtSnapshot,
        onLoadEarlierHistory = viewModel::loadEarlierTerminalHistory,
        onExpandTerminalWindow = viewModel::expandTerminalWindow,
        onResetTerminalWindow = viewModel::resetTerminalWindow,
        attachments = viewModel.attachments,
        onAttachFiles = { uris -> viewModel.attachFiles(block.blockId, uris) },
        onRetryAttachment = { id -> viewModel.retryAttachment(block.blockId, id) },
        onRemoveAttachment = { id -> viewModel.removeAttachment(block.blockId, id) },
        block = block,
        showBackButton = showBackButton,
        onBack = viewModel::navigateBackFromDetail,
        onSelectTab = viewModel::selectDetailTab,
        onTogglePin = { viewModel.togglePin(block.blockId) },
        onToggleMute = { viewModel.toggleMute(block.blockId) },
        onNewWindow = { viewModel.createWindow(block.sessionId) },
        onSplitRight = { viewModel.splitPane(block.blockId, "right") },
        onSplitDown = { viewModel.splitPane(block.blockId, "down") },
        onInterrupt = { viewModel.sendTerminalKey(NamedKey.CTRL_C, block.blockId) },
        onReadLastTurn = { viewModel.readLastTurnAloud(block.blockId) },
        onShowOnMac = { viewModel.focusOnMac(block.blockId) },
        onAttachVoice = { viewModel.voiceAttachBlock(block) },
        onClosePane = { viewModel.requestClosePane(block.blockId) },
        onToggleFit = viewModel::toggleTerminalFit,
        onUpdateFontSp = viewModel::updateTerminalFontSp,
        onToggleWrap = viewModel::toggleTerminalWrap,
        onToggleQuickKeys = viewModel::toggleQuickKeysExpanded,
        onBarKey = { viewModel.pressBarKey(it, block.blockId) },
        onLockBarModifier = viewModel::lockBarModifier,
        onTypeWithModifiers = { viewModel.typeWithModifiers(it, block.blockId) },
        onTypeIntoTerminal = { blockId, bytes -> viewModel.typeIntoTerminal(bytes, blockId) },
        onPasteIntoTerminal = viewModel::pasteIntoTerminal,
        onTypedTextForgotten = viewModel::onTypedTextForgotten,
        onFitForTyping = viewModel::fitForTyping,
        liveTypingEvents = viewModel.liveTypingEvents,
        onSetDirectTyping = viewModel::setTerminalDirectTyping,
        onToggleKeyboardSuggestions = viewModel::toggleTerminalKeyboardSuggestions,
        onUpdateDraft = { viewModel.updateDraft(block.blockId, it) },
        onSendDraft = { force, flatten, unsafe ->
            viewModel.sendComposerDraft(
                blockId = block.blockId,
                forceWhileTyping = force,
                flattenNewlines = flatten,
                allowUnsafeNewlines = unsafe,
            )
        },
        onDismissBanner = viewModel::dismissComposerBanner,
        onStartDictation = { onInsert ->
            runWithAudioPermissions { viewModel.startDictation(onInsert) }
        },
        onStopDictation = viewModel::stopDictation,
        onNotePromptSeen = viewModel::notePromptSeen,
        onPromptOptionTap = viewModel::onPromptOptionTap,
        onPromptConfirmTap = viewModel::onPromptConfirmTap,
        onPromptCancelConfirm = viewModel::onPromptCancelConfirm,
        onDismissPrompt = viewModel::dismissPrompt,
        onOpenUrl = viewModel::openExternalUrl,
        onActionQueryChange = viewModel::onActionQueryChange,
        onRunPaletteAction = { viewModel.runPaletteAction(it) },
        onCopiedToast = viewModel::showToast,
        onDockHeightChanged = onDockHeightChanged,
        modifier = modifier,
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HostQuickSwitchSheet(
    uiState: RexUiState,
    onDismiss: () -> Unit,
    onSelectMode: (TransportMode) -> Unit,
    onEmulatorPreset: () -> Unit,
    onOpenTailscale: () -> Unit,
    onOpenSettings: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = colors.bgPanel,
        contentColor = colors.text,
    ) {
        SyncDialogSystemBarPolarity(isDarkTheme = colors.isDark)
        Column(
            modifier =
                Modifier.fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = RexSpacing.s5)
                    .padding(bottom = RexSpacing.s5),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s3),
        ) {
            Text("Host & Connection", style = RexType.fsXl, color = colors.textStrong)
            Text(
                text =
                    "${uiState.connection.hostName} · ${uiState.connection.phase.name.lowercase()} · " +
                        "rev ${uiState.connection.rexApiRevision}" +
                        (uiState.connection.rttMs?.let { " · ${it}ms RTT" } ?: ""),
                style = RexType.fsXsMono,
                color = colors.textDim,
            )
            SegmentedPill(
                items =
                    listOf(
                        TransportMode.BRIDGE to "Bridge",
                        TransportMode.DIRECT to "Direct Rex",
                        TransportMode.DEMO to "Offline Demo",
                    ),
                selected = uiState.transportMode,
                onSelect = onSelectMode,
                modifier = Modifier.fillMaxWidth(),
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                OutlinedButton(
                    onClick = onEmulatorPreset,
                    border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                    shape = RoundedCornerShape(RexRadii.md),
                    modifier =
                        Modifier.weight(1f).defaultMinSize(minHeight = RexSizes.touchTargetMin),
                ) {
                    Text("10.0.2.2:7460", style = RexType.fsXsMono, color = colors.textStrong)
                }
                OutlinedButton(
                    onClick = onOpenTailscale,
                    border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                    shape = RoundedCornerShape(RexRadii.md),
                    modifier =
                        Modifier.weight(1f).defaultMinSize(minHeight = RexSizes.touchTargetMin),
                ) {
                    Text("Tailscale", style = RexType.fsSmMedium, color = colors.textStrong)
                }
            }
            Button(
                onClick = onOpenSettings,
                colors =
                    ButtonDefaults.buttonColors(
                        containerColor = colors.bgElevated,
                        contentColor = colors.textStrong,
                    ),
                shape = RoundedCornerShape(RexRadii.md),
                modifier =
                    Modifier.fillMaxWidth().defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Text("All Host & Theme Settings", style = RexType.fsSmMedium)
            }
        }
    }
}

private val DETACHED_ROSTER = StateSnapshot()

private val CAPSULE_GAP_ABOVE_DOCK = 10.dp

/**
 * Bottom inset that keeps the floating voice capsule clear of the detail screen's dock (the
 * quick-key rail plus the composer). The dock grows with a long draft, attachment chips and
 * banners, so its measured height wins; the fixed insets are a one-line composer and only cover the
 * frame before the first measurement.
 */
internal fun voiceCapsuleBottomInset(
    dockVisible: Boolean,
    measuredDock: Dp,
    quickKeysShown: Boolean,
): Dp =
    when {
        !dockVisible -> 14.dp
        measuredDock > 0.dp -> measuredDock + CAPSULE_GAP_ABOVE_DOCK
        quickKeysShown -> 122.dp
        else -> 74.dp
    }

private enum class NewSessionBackend(val wire: String?, val label: String) {
    REX(null, "Rex"),
    HERDR("herdr", "Herdr"),
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NewSessionSheet(
    showBackendPicker: Boolean,
    onDismiss: () -> Unit,
    onCreate: (label: String, cwd: String, preset: AgentKind, backend: String?) -> Unit,
) {
    val colors = RexThemeTokens.colors
    var label by remember { mutableStateOf("") }
    // Prefilled from rex.sessionCwd in local.properties; blank lets Rex pick its default.
    var cwd by remember { mutableStateOf(BuildConfig.DEFAULT_SESSION_CWD) }
    var preset by remember { mutableStateOf(AgentKind.CLAUDE) }
    var backend by remember { mutableStateOf(NewSessionBackend.REX) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = colors.bgPanel,
        contentColor = colors.text,
    ) {
        SyncDialogSystemBarPolarity(isDarkTheme = colors.isDark)
        Column(
            modifier =
                Modifier.fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = RexSpacing.s5)
                    .padding(bottom = RexSpacing.s5),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s3),
        ) {
            Text("New Session", style = RexType.fsXl, color = colors.textStrong)
            if (showBackendPicker) {
                SegmentedPill(
                    items = NewSessionBackend.entries.map { it to it.label },
                    selected = backend,
                    onSelect = { backend = it },
                    compact = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            SegmentedPill(
                items = AgentKind.entries.map { it to it.displayName },
                selected = preset,
                onSelect = { preset = it },
                compact = true,
                modifier = Modifier.fillMaxWidth(),
            )
            SheetInput("Session label", label, { label = it }, "e.g. rex-app")
            SheetInput("Working directory", cwd, { cwd = it }, "/Users/you/Developer/project")
            Spacer(Modifier.height(4.dp))
            Button(
                onClick = {
                    onCreate(label, cwd, preset, if (showBackendPicker) backend.wire else null)
                },
                colors =
                    ButtonDefaults.buttonColors(
                        containerColor = colors.primary,
                        contentColor = colors.primaryText,
                    ),
                shape = RoundedCornerShape(RexRadii.md),
                modifier =
                    Modifier.fillMaxWidth().defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Text("Create Session", style = RexType.fsMdMedium)
            }
        }
    }
}

@Composable
private fun SheetInput(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
) {
    val colors = RexThemeTokens.colors
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(label, style = RexType.fsXs, color = colors.textDim)
        Box(
            modifier =
                Modifier.fillMaxWidth()
                    .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                    .clip(RoundedCornerShape(RexRadii.md))
                    .background(colors.bgInput)
                    .border(RexSizes.hairline, colors.borderStrong, RoundedCornerShape(RexRadii.md))
                    .padding(horizontal = 12.dp, vertical = 10.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (value.isEmpty()) {
                Text(placeholder, style = RexType.fsInput, color = colors.textDim)
            }
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                textStyle = RexType.fsInput.copy(color = colors.textStrong),
                cursorBrush = SolidColor(colors.accent),
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
}
