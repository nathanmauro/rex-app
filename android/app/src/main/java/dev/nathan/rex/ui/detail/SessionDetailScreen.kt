package dev.nathan.rex.ui.detail

import android.graphics.Typeface
import android.net.Uri
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.currentStateAsState
import dev.nathan.rex.model.BlockDetailResponse
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.DiffFile
import dev.nathan.rex.model.DiffResponse
import dev.nathan.rex.model.HostUrls
import dev.nathan.rex.model.OscStatusRecord
import dev.nathan.rex.model.ProcessNode
import dev.nathan.rex.model.PromptCard
import dev.nathan.rex.model.PromptOption
import dev.nathan.rex.model.RexActionItem
import dev.nathan.rex.state.BarKey
import dev.nathan.rex.state.ComposerAttachment
import dev.nathan.rex.state.ComposerAttachments
import dev.nathan.rex.state.ComposerBanner
import dev.nathan.rex.state.LiveTypingEvent
import dev.nathan.rex.state.ModifierHold
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.state.composerReplyHint
import dev.nathan.rex.state.takesComposerReply
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.AgentMarkBadge
import dev.nathan.rex.ui.components.FixedHeightPromptCard
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.SourceBadge
import dev.nathan.rex.ui.components.StatusDot
import dev.nathan.rex.vt.VtLine
import dev.nathan.rex.vt.VtPalette
import dev.nathan.rex.vt.VtSession
import dev.nathan.rex.vt.VtSnapshot
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

@Composable
fun SessionDetailScreen(
    uiState: RexUiState,
    block: BlockSummary,
    showBackButton: Boolean,
    onBack: () -> Unit,
    onSelectTab: (DetailTab) -> Unit,
    onTogglePin: () -> Unit,
    onToggleMute: () -> Unit,
    onNewWindow: () -> Unit,
    onSplitRight: () -> Unit,
    onSplitDown: () -> Unit,
    onInterrupt: () -> Unit,
    onReadLastTurn: () -> Unit,
    onShowOnMac: () -> Unit,
    onAttachVoice: () -> Unit,
    onClosePane: () -> Unit,
    onToggleFit: (Int, Int) -> Unit,
    onUpdateFontSp: (Float) -> Unit,
    onToggleWrap: () -> Unit,
    onToggleQuickKeys: () -> Unit,
    onBarKey: (BarKey) -> Unit,
    onLockBarModifier: (BarKey) -> Unit,
    onTypeWithModifiers: (Char) -> Boolean,
    onTypeIntoTerminal: (blockId: String, bytes: String) -> Unit,
    onPasteIntoTerminal: (blockId: String, text: String) -> Unit,
    onTypedTextForgotten: (blockId: String) -> Unit,
    onFitForTyping: (blockId: String, cols: Int, rows: Int) -> Unit,
    liveTypingEvents: SharedFlow<LiveTypingEvent>,
    onSetDirectTyping: (Boolean) -> Unit,
    onToggleKeyboardSuggestions: () -> Unit,
    onUpdateDraft: (String) -> Unit,
    onSendDraft:
        (forceWhileTyping: Boolean, flattenNewlines: Boolean, allowUnsafeNewlines: Boolean) -> Unit,
    onDismissBanner: () -> Unit,
    onStartDictation: ((String) -> Unit) -> Unit,
    onStopDictation: () -> Unit,
    onNotePromptSeen: (PromptCard) -> Unit,
    onPromptOptionTap: (PromptCard, PromptOption) -> Unit,
    onPromptConfirmTap: (PromptCard) -> Unit,
    onPromptCancelConfirm: (PromptCard) -> Unit,
    onDismissPrompt: (PromptCard) -> Unit,
    onOpenUrl: (String) -> Unit,
    onActionQueryChange: (String) -> Unit,
    onRunPaletteAction: (RexActionItem) -> Unit,
    onCopiedToast: (String) -> Unit,
    vtSnapshot: StateFlow<VtSnapshot>,
    onLoadEarlierHistory: () -> Unit,
    onExpandTerminalWindow: () -> Unit,
    onResetTerminalWindow: () -> Unit,
    attachments: StateFlow<Map<String, List<ComposerAttachment>>>,
    onAttachFiles: (List<Uri>) -> Unit,
    onRetryAttachment: (String) -> Unit,
    onRemoveAttachment: (String) -> Unit,
    modifier: Modifier = Modifier,
    showSourceBadge: Boolean = false,
    /** Height in px of the quick-key rail plus the composer; 0 once neither is on screen. */
    onDockHeightChanged: (Int) -> Unit = {},
) {
    val colors = RexThemeTokens.colors
    var menuExpanded by remember { mutableStateOf(false) }

    val reportDockHeight by rememberUpdatedState(onDockHeightChanged)
    DisposableEffect(Unit) {
        onDispose {
            reportDockHeight(0)
        }
    }
    val canAttach = ComposerAttachments.canAttach(uiState.transportMode, uiState.connection, block)

    val draftText = uiState.draftsByBlock[block.blockId].orEmpty()
    var textFieldValue by
        remember(block.blockId) {
            mutableStateOf(TextFieldValue(draftText, TextRange(draftText.length)))
        }
    LaunchedEffect(draftText, block.blockId) {
        if (textFieldValue.text != draftText) {
            textFieldValue =
                TextFieldValue(
                    text = draftText,
                    selection = TextRange(draftText.length),
                )
        }
    }

    val insertAtCaret: (String) -> Unit = { spoken ->
        val cur = textFieldValue
        val start = cur.selection.start.coerceIn(0, cur.text.length)
        val end = cur.selection.end.coerceIn(start, cur.text.length)
        val needLeadingSpace = start > 0 && !cur.text[start - 1].isWhitespace()
        val inserted = (if (needLeadingSpace) " " else "") + spoken
        val nextText = cur.text.substring(0, start) + inserted + cur.text.substring(end)
        val nextCursor = start + inserted.length
        textFieldValue = TextFieldValue(nextText, TextRange(nextCursor))
        onUpdateDraft(nextText)
    }

    // On the Terminal tab the keyboard belongs to the terminal, not to a message box. Its state
    // is per session: another session's keyboard must never carry this one's text.
    val directTyping = uiState.detailTab == DetailTab.TERMINAL && uiState.terminalDirectTyping
    val terminalKeyboard = remember(block.blockId) { TerminalKeyboardController() }
    var terminalKeyboardUp by remember(block.blockId) { mutableStateOf(false) }
    var terminalGrid by remember(block.blockId) { mutableStateOf(IntSize.Zero) }

    val forgetTypedText: () -> Unit = {
        terminalKeyboard.forgetTypedText()
        onTypedTextForgotten(block.blockId)
    }

    val modifierHeld = uiState.ctrlHold.active || uiState.altHold.active
    val typeIntoTerminal: (String, String) -> Unit = { fromBlockId, bytes ->
        // A late callback from a session's keyboard that has since closed goes nowhere.
        if (fromBlockId == block.blockId) {
            if (modifierHeld) {
                // The character became a chord: the keyboard's copy of it is not on the line.
                forgetTypedText()
            }

            onTypeIntoTerminal(fromBlockId, bytes)
        }
    }
    val pasteIntoTerminal: (String, String) -> Unit = { fromBlockId, text ->
        if (fromBlockId == block.blockId) {
            onPasteIntoTerminal(fromBlockId, text)
        }
    }

    val forgetAndType by rememberUpdatedState { thenType: String? ->
        forgetTypedText()
        thenType?.let { onTypeIntoTerminal(block.blockId, it) }
    }
    LaunchedEffect(block.blockId, liveTypingEvents) {
        liveTypingEvents.collect { event ->
            if (event.blockId == block.blockId) {
                forgetAndType(event.thenType)
            }
        }
    }

    // Keyboard up takes the session and fits it to the phone. Measured once the keyboard has
    // slid up and the terminal has shrunk; hiding it again changes nothing, so nothing flaps.
    // Coming back to the app with the keyboard still up counts as raising it: leaving gave the
    // Mac its size back.
    val fitForTyping by rememberUpdatedState(onFitForTyping)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val resumed = lifecycle.currentStateAsState().value.isAtLeast(Lifecycle.State.RESUMED)
    LaunchedEffect(block.blockId, terminalKeyboardUp, directTyping, resumed) {
        if (terminalKeyboardUp && directTyping && resumed) {
            delay(KEYBOARD_SETTLE_MS)

            val grid = terminalGrid

            if (grid.width > 0 && grid.height > 0) {
                fitForTyping(block.blockId, grid.width, grid.height)
            }
        }
    }

    val prompt = block.prompt
    val showFloatingPrompt =
        prompt != null &&
            prompt.options.isNotEmpty() &&
            (uiState.detailTab == DetailTab.STREAM || uiState.detailTab == DetailTab.TERMINAL)

    // Collapsing is per question: the next one opens expanded, so it cannot be missed.
    var promptCollapsed by remember(block.blockId, prompt?.promptId) { mutableStateOf(false) }
    var promptCardHeightPx by remember { mutableIntStateOf(0) }
    val promptCardHeightDp = with(LocalDensity.current) { promptCardHeightPx.toDp().value.toInt() }

    Column(
        modifier =
            modifier.fillMaxSize().background(colors.bg).navigationBarsPadding().imePadding(),
    ) {
        // Header Bar.
        Row(
            modifier =
                Modifier.fillMaxWidth()
                    .height(RexSizes.headerHeight)
                    .padding(horizontal = if (showBackButton) 4.dp else RexSpacing.s4),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (showBackButton) {
                IconButton(
                    onClick = onBack,
                    modifier = Modifier.size(RexSizes.touchTargetMin),
                ) {
                    Icon(
                        imageVector = RexIcons.ArrowBack,
                        contentDescription = "Back to inbox",
                        tint = colors.textStrong,
                    )
                }
            }
            AgentMarkBadge(agent = block.agent, size = 26.dp)
            Column(modifier = Modifier.weight(1f)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = block.title.ifBlank { block.windowLabel },
                        style = RexType.fsLg,
                        color = colors.textStrong,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    StatusDot(state = block.state, size = 7.dp)
                    if (showSourceBadge || block.isHerdr) {
                        SourceBadge(block = block)
                    }
                }
                val subtitle =
                    remember(block) {
                        buildList {
                                block.branch
                                    ?.takeIf { it.isNotBlank() }
                                    ?.let { b ->
                                        add(if (block.dirty) "$b*" else b)
                                    }
                                if (block.sessionLabel.isNotBlank()) {
                                    add("${block.sessionLabel} › ${block.windowLabel}")
                                }
                            }
                            .joinToString(" · ")
                    }
                if (subtitle.isNotBlank()) {
                    Text(
                        text = subtitle,
                        style = RexType.fs2xsMono,
                        color = colors.textDim,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            if (uiState.isSpeakingTts) {
                IconButton(
                    onClick = onReadLastTurn,
                    modifier = Modifier.size(RexSizes.touchTargetMin),
                ) {
                    Icon(
                        imageVector = RexIcons.Stop,
                        contentDescription = "Stop reading aloud",
                        tint = colors.statusWorking,
                        modifier = Modifier.size(20.dp),
                    )
                }
            }

            Box {
                IconButton(
                    onClick = { menuExpanded = true },
                    modifier = Modifier.size(RexSizes.touchTargetMin),
                ) {
                    Icon(
                        imageVector = RexIcons.MoreVert,
                        contentDescription = "Pane actions",
                        tint = colors.text,
                    )
                }
                DropdownMenu(
                    expanded = menuExpanded,
                    onDismissRequest = { menuExpanded = false },
                    containerColor = colors.bgPanel,
                ) {
                    DropdownMenuItem(
                        text = { Text("Attach Voice here", color = colors.textStrong) },
                        leadingIcon = {
                            Icon(RexIcons.GraphicEq, null, tint = colors.statusDone)
                        },
                        onClick = {
                            menuExpanded = false
                            onAttachVoice()
                        },
                    )
                    DropdownMenuItem(
                        text = {
                            Text(
                                if (uiState.isSpeakingTts) "Stop reading aloud"
                                else "Read Last Turn Aloud",
                                color = colors.textStrong,
                            )
                        },
                        leadingIcon = {
                            Icon(RexIcons.VolumeUp, null, tint = colors.textDim)
                        },
                        onClick = {
                            menuExpanded = false
                            onReadLastTurn()
                        },
                    )
                    DropdownMenuItem(
                        text = {
                            Text(
                                if (block.isHerdr) "Show in Herdr" else "Show on Mac",
                                color = colors.textStrong,
                            )
                        },
                        leadingIcon = {
                            Icon(RexIcons.DesktopMac, null, tint = colors.accent)
                        },
                        onClick = {
                            menuExpanded = false
                            onShowOnMac()
                        },
                    )
                    HorizontalDivider(color = colors.border)
                    DropdownMenuItem(
                        text = {
                            Text(
                                if (block.isHerdr) "New Session" else "New Window",
                                color = colors.text,
                            )
                        },
                        onClick = {
                            menuExpanded = false
                            onNewWindow()
                        },
                    )
                    if (!block.isHerdr) {
                        DropdownMenuItem(
                            text = { Text("Split Right (H)", color = colors.text) },
                            onClick = {
                                menuExpanded = false
                                onSplitRight()
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Split Down (V)", color = colors.text) },
                            onClick = {
                                menuExpanded = false
                                onSplitDown()
                            },
                        )
                    }
                    HorizontalDivider(color = colors.border)
                    DropdownMenuItem(
                        text = {
                            Text(
                                if (block.pinned) "Unpin pane" else "Pin pane",
                                color = colors.text,
                            )
                        },
                        onClick = {
                            menuExpanded = false
                            onTogglePin()
                        },
                    )
                    DropdownMenuItem(
                        text = {
                            Text(
                                if (block.muted) "Unmute pane" else "Mute pane",
                                color = colors.text,
                            )
                        },
                        onClick = {
                            menuExpanded = false
                            onToggleMute()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text("Interrupt (^C)", color = colors.statusWorking) },
                        onClick = {
                            menuExpanded = false
                            onInterrupt()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text("Close Pane", color = colors.statusError) },
                        onClick = {
                            menuExpanded = false
                            onClosePane()
                        },
                    )
                }
            }
        }

        // 3-way segmented pill: Stream | Terminal | Inspect.
        SegmentedPill(
            items =
                listOf(
                    DetailTab.STREAM to if (uiState.supportsTranscripts) "Stream" else "Stream*",
                    DetailTab.TERMINAL to "Terminal",
                    DetailTab.INSPECT to "Inspect",
                ),
            selected = uiState.detailTab,
            onSelect = onSelectTab,
            compact = true,
            modifier =
                Modifier.fillMaxWidth()
                    .padding(horizontal = RexSpacing.s4)
                    .padding(bottom = RexSpacing.s2),
        )

        Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

        // Main viewport with floating docked Prompt Card overlay (never reflows terminal cells!).
        Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
            when (uiState.detailTab) {
                DetailTab.STREAM ->
                    StreamTab(
                        block = block,
                        turns = uiState.transcriptsByBlock[block.blockId].orEmpty(),
                        supportsTranscripts = uiState.supportsTranscripts,
                        extraBottomPaddingDp =
                            streamBottomPaddingDp(showFloatingPrompt, promptCardHeightDp),
                        jumpBottomPaddingDp =
                            streamJumpBottomPaddingDp(showFloatingPrompt, promptCardHeightDp),
                        onSwitchTerminal = { onSelectTab(DetailTab.TERMINAL) },
                        onCopiedToast = onCopiedToast,
                    )

                DetailTab.TERMINAL ->
                    TerminalTab(
                        snapshotFlow = vtSnapshot,
                        isHerdr = block.isHerdr,
                        blockMode2004 = block.mode2004,
                        fitMode = uiState.terminalFitMode,
                        fontSp = uiState.terminalFontSp,
                        wrapLines = uiState.terminalWrapLines,
                        quickKeysExpanded = uiState.quickKeysExpanded,
                        onToggleFit = onToggleFit,
                        onUpdateFontSp = onUpdateFontSp,
                        onToggleWrap = onToggleWrap,
                        onToggleQuickKeys = onToggleQuickKeys,
                        onLoadEarlierHistory = onLoadEarlierHistory,
                        onExpandWindow = onExpandTerminalWindow,
                        onResetWindow = onResetTerminalWindow,
                        onCopiedToast = onCopiedToast,
                        onTapSurface = { if (directTyping) terminalKeyboard.show() },
                        followCursor = directTyping && terminalKeyboardUp,
                        onGridEstimate = { cols, rows -> terminalGrid = IntSize(cols, rows) },
                    )

                DetailTab.INSPECT ->
                    InspectTab(
                        block = block,
                        detail = uiState.detailsByBlock[block.blockId],
                        diff = uiState.diffsByBlock[block.blockId],
                        supportsGitDiff = uiState.supportsGitDiff,
                        actions = uiState.actions,
                        actionQuery = uiState.actionQuery,
                        bridgeUrl = uiState.bridgeUrl,
                        directRexUrl = uiState.directRexUrl,
                        onShowOnMac = onShowOnMac,
                        onOpenUrl = onOpenUrl,
                        onActionQueryChange = onActionQueryChange,
                        onRunPaletteAction = onRunPaletteAction,
                        onCopiedToast = onCopiedToast,
                    )
            }

            if (showFloatingPrompt) {
                FixedHeightPromptCard(
                    prompt = prompt,
                    confirmState = uiState.promptConfirm,
                    collapsed = promptCollapsed,
                    onToggleCollapsed = { promptCollapsed = !promptCollapsed },
                    onNoteSeen = onNotePromptSeen,
                    onOptionTap = onPromptOptionTap,
                    onConfirmTap = onPromptConfirmTap,
                    onCancelConfirm = onPromptCancelConfirm,
                    onDismiss = onDismissPrompt,
                    modifier =
                        Modifier.align(Alignment.BottomCenter)
                            .padding(horizontal = RexSpacing.s3, vertical = RexSpacing.s2)
                            .onSizeChanged { size -> promptCardHeightPx = size.height },
                )
            }
        }

        // Quick-key rail and composer measure as one stack: the root's floating voice capsule
        // rides above whatever height they reach together.
        Column(
            modifier =
                Modifier.fillMaxWidth().onSizeChanged { size -> reportDockHeight(size.height) },
        ) {
            // Collapsible paged key bar above the IME on the Stream and Terminal tabs.
            AnimatedVisibility(
                visible = keyBarShown(uiState.detailTab, uiState.quickKeysExpanded),
                enter = expandVertically() + fadeIn(),
                exit = shrinkVertically() + fadeOut(),
            ) {
                TerminalKeyBar(
                    ctrl = uiState.ctrlHold,
                    alt = uiState.altHold,
                    onKey = { key ->
                        if (directTyping) {
                            // A bar key moves the terminal's line out from under the keyboard.
                            forgetTypedText()
                        }

                        onBarKey(key)
                    },
                    onLockModifier = onLockBarModifier,
                )
            }

            if (directTyping) {
                key(block.blockId) {
                    TerminalTypeDock(
                        blockId = block.blockId,
                        keyboard = terminalKeyboard,
                        keyboardUp = terminalKeyboardUp,
                        suggestions = uiState.terminalKeyboardSuggestions,
                        isDictating = uiState.isDictating,
                        dictationPartial = uiState.dictationPartial,
                        heldModifiers = heldModifiersLabel(uiState.ctrlHold, uiState.altHold),
                        onBytes = typeIntoTerminal,
                        onPaste = pasteIntoTerminal,
                        onKeyboardUpChanged = { terminalKeyboardUp = it },
                        onToggleSuggestions = onToggleKeyboardSuggestions,
                        onUseMessageBox = { onSetDirectTyping(false) },
                        onHoldDictateStart = {
                            onStartDictation { spoken ->
                                forgetTypedText()
                                onTypeIntoTerminal(block.blockId, spoken)
                            }
                        },
                        onHoldDictateStop = onStopDictation,
                        attachmentSlot = {
                            AttachmentChipRow(
                                attachmentsFlow = attachments,
                                blockId = block.blockId,
                                onRetry = onRetryAttachment,
                                onRemove = onRemoveAttachment,
                            )
                        },
                        onAttachFiles = if (canAttach) onAttachFiles else null,
                    )
                }
            }

            // Bottom Composer Dock (Stream, and Terminal when it is not typed into directly).
            if (uiState.detailTab != DetailTab.INSPECT && !directTyping) {
                ComposerDock(
                    value = textFieldValue,
                    isSending = uiState.isSending,
                    isDictating = uiState.isDictating,
                    dictationPartial = uiState.dictationPartial,
                    heldModifiers = heldModifiersLabel(uiState.ctrlHold, uiState.altHold),
                    promptReplyHint =
                        prompt?.takeIf { it.takesComposerReply() }?.composerReplyHint(),
                    mode2004 = block.mode2004,
                    banner = uiState.composerBanner,
                    onValueChange = { next ->
                        // With Ctrl or Alt held, the next character typed is a chord for the
                        // terminal, not text for the draft.
                        val typedOne = next.text.length == textFieldValue.text.length + 1
                        val modifierHeld = uiState.ctrlHold.active || uiState.altHold.active

                        if (typedOne && modifierHeld && onTypeWithModifiers(next.text.last())) {
                            return@ComposerDock
                        }

                        textFieldValue = next
                        onUpdateDraft(next.text)
                    },
                    onSend = { onSendDraft(false, false, false) },
                    onForceSendWhileTyping = { onSendDraft(true, false, false) },
                    onFlattenAndSend = { onSendDraft(false, true, false) },
                    onSendUnsafeNewlines = { onSendDraft(false, false, true) },
                    onDismissBanner = onDismissBanner,
                    onHoldDictateStart = { onStartDictation(insertAtCaret) },
                    onHoldDictateStop = onStopDictation,
                    attachmentSlot = {
                        AttachmentChipRow(
                            attachmentsFlow = attachments,
                            blockId = block.blockId,
                            onRetry = onRetryAttachment,
                            onRemove = onRemoveAttachment,
                        )
                    },
                    onAttachFiles = if (canAttach) onAttachFiles else null,
                    onTypeInTerminal =
                        if (uiState.detailTab == DetailTab.TERMINAL) {
                            { onSetDirectTyping(true) }
                        } else {
                            null
                        },
                )
            }
        }
    }
}

/** Long enough for the keyboard to slide up and the terminal to shrink before it is measured. */
private const val KEYBOARD_SETTLE_MS = 450L

/**
 * Scrolls just enough to show [row], leaving it near the bottom so the output above it stays in
 * view. Rows already on screen stay where they are.
 */
private suspend fun LazyListState.bringRowIntoView(row: Int) {
    val shown = layoutInfo.visibleItemsInfo.firstOrNull { it.index == row }

    if (shown != null && shown.offset >= 0 && shown.offset + shown.size <= visibleEnd()) {
        return
    }

    // Rows near the end cannot reach the top, so measure where the jump really left the row.
    scrollToItem(row)

    val landed = layoutInfo.visibleItemsInfo.firstOrNull { it.index == row } ?: return
    val overshoot = landed.offset + landed.size - visibleEnd()

    if (overshoot != 0) {
        scrollBy(overshoot.toFloat())
    }
}

private fun LazyListState.visibleEnd(): Int =
    layoutInfo.viewportEndOffset - layoutInfo.afterContentPadding

/** The key bar rides above the composer wherever there is one: Stream and Terminal. */
internal fun keyBarShown(tab: DetailTab, expanded: Boolean): Boolean =
    expanded && tab != DetailTab.INSPECT

/** "Ctrl", "Alt" or "Ctrl+Alt" while a modifier waits for its key; null when none does. */
internal fun heldModifiersLabel(ctrl: ModifierHold, alt: ModifierHold): String? {
    val held = buildList {
        if (ctrl.active) add("Ctrl")
        if (alt.active) add("Alt")
    }

    return held.joinToString("+").ifEmpty { null }
}

/**
 * Zero-WebView native ANSI VT viewport: a keyed `LazyColumn` of draw-only rows (see
 * [VtRowRenderer]) fed by its own `StateFlow<VtSnapshot>`, so PTY bytes recompose this view only.
 *
 * - Default mode is **Watch/Observe** (never calls `own_block` / never resizes the Mac pane).
 * - Suppresses `isUserScrolling` transitions caused by programmatic `terminal_ready { reset: true
 *   }` so floating jump-to-latest stays accurate and scrolled-up reading position is preserved!
 * - Selection is an explicit mode (long-press or the copy toggle) over a frozen window, so the
 *   streaming list never pays for a selection registrar.
 */
@Composable
private fun TerminalTab(
    snapshotFlow: StateFlow<VtSnapshot>,
    isHerdr: Boolean,
    blockMode2004: Boolean,
    fitMode: Boolean,
    fontSp: Float,
    wrapLines: Boolean,
    quickKeysExpanded: Boolean,
    onToggleFit: (Int, Int) -> Unit,
    onUpdateFontSp: (Float) -> Unit,
    onToggleWrap: () -> Unit,
    onToggleQuickKeys: () -> Unit,
    onLoadEarlierHistory: () -> Unit,
    onExpandWindow: () -> Unit,
    onResetWindow: () -> Unit,
    onCopiedToast: (String) -> Unit,
    /** A plain tap on the screen: raises the keyboard when the terminal is typed into. */
    onTapSurface: () -> Unit,
    /** The terminal's keyboard is up: keep the cursor's row on screen, not the last line. */
    followCursor: Boolean,
    /** The grid that fits the visible area, for a take that fits the session to the phone. */
    onGridEstimate: (cols: Int, rows: Int) -> Unit,
) {
    val tapSurface by rememberUpdatedState(onTapSurface)
    val reportGrid by rememberUpdatedState(onGridEstimate)
    val snapshot by snapshotFlow.collectAsStateWithLifecycle()
    val colors = RexThemeTokens.colors
    val density = LocalDensity.current
    val scope = rememberCoroutineScope()
    val listState = rememberLazyListState()
    val hScrollState = rememberScrollState()

    var isUserScrolling by remember { mutableStateOf(false) }
    var lastResetToken by remember { mutableLongStateOf(snapshot.resetToken) }
    var suppressScrollFlip by remember { mutableStateOf(false) }
    var liveFontSp by remember(fontSp) { mutableFloatStateOf(fontSp) }
    var selectionWindow by remember { mutableStateOf<List<VtLine>?>(null) }
    // Distance from the bottom to restore after a "Load earlier" reseed swaps the buffer.
    var pendingAnchorFromBottom by remember { mutableStateOf<Int?>(null) }
    var lastExpandStart by remember { mutableStateOf(-1) }

    val atBottom by remember {
        derivedStateOf {
            val total = listState.layoutInfo.totalItemsCount
            if (total == 0) {
                true
            } else {
                val lastVisible = listState.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0
                lastVisible >= total - 2
            }
        }
    }
    val nearTop by remember { derivedStateOf { listState.firstVisibleItemIndex <= 6 } }
    val atTop by remember { derivedStateOf { listState.firstVisibleItemIndex == 0 } }

    // Only let explicit user drags flip `isUserScrolling`, never programmatic `reset()`!
    LaunchedEffect(listState.isScrollInProgress, atBottom) {
        if (suppressScrollFlip) return@LaunchedEffect
        if (listState.isScrollInProgress) {
            isUserScrolling = !atBottom
        } else if (atBottom) {
            if (snapshot.lines.size > VtSession.FOLLOW_WINDOW_LINES) {
                // Back at the bottom after widening: return to the cheap follow window.
                onResetWindow()
            }
            isUserScrolling = false
        }
    }

    // Scrolled near the top of the local window: widen it by one 400-line step.
    LaunchedEffect(nearTop, snapshot.windowStart, isUserScrolling) {
        if (
            isUserScrolling &&
                nearTop &&
                snapshot.hasMoreLocal &&
                snapshot.windowStart != lastExpandStart
        ) {
            lastExpandStart = snapshot.windowStart
            onExpandWindow()
        }
    }

    LaunchedEffect(snapshot.resetToken) {
        if (snapshot.resetToken != lastResetToken) {
            lastResetToken = snapshot.resetToken
            // Guard programmatic buffer reset (Invariant 8): keep `isUserScrolling` untouched!
            suppressScrollFlip = true
            val anchor = pendingAnchorFromBottom
            if (anchor != null && snapshot.lines.isNotEmpty()) {
                pendingAnchorFromBottom = null
                listState.scrollToItem((snapshot.lines.size - anchor).coerceAtLeast(0))
            } else if (!isUserScrolling && snapshot.lines.isNotEmpty()) {
                listState.scrollToItem(snapshot.lines.lastIndex)
            }
            suppressScrollFlip = false
        }
    }

    val cursorLine = if (snapshot.cursorVisible) snapshot.cursorY else -1
    val followRow = if (followCursor && cursorLine in snapshot.lines.indices) cursorLine else -1

    val viewportHeight by remember { derivedStateOf { listState.layoutInfo.viewportSize.height } }

    // The keyboard sliding up shrinks the list under the cursor, so a new height re-follows it.
    LaunchedEffect(snapshot.version, followRow, viewportHeight) {
        if (!isUserScrolling && snapshot.lines.isNotEmpty()) {
            suppressScrollFlip = true

            if (followRow >= 0) {
                // A tall grid seen in Observe has blank rows below the prompt; the last line
                // would put the line being typed off screen.
                listState.bringRowIntoView(followRow)
            } else {
                listState.scrollToItem(snapshot.lines.lastIndex)
            }

            suppressScrollFlip = false
        }
    }

    // Typing means looking at the cursor: the keyboard coming up ends a scroll back.
    LaunchedEffect(followCursor) {
        if (followCursor) {
            isUserScrolling = false
        }
    }

    val mode2004 = blockMode2004 && snapshot.mode2004

    Column(modifier = Modifier.fillMaxSize().background(colors.termBg)) {
        BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
            val metrics =
                remember(liveFontSp, density) {
                    density.vtMetrics(Typeface.MONOSPACE, liveFontSp)
                }
            val renderer =
                remember(metrics, colors) {
                    VtRowRenderer(Typeface.MONOSPACE, metrics, colors)
                }
            val padStartPx = with(density) { 10.dp.toPx() }
            val availWidthPx = with(density) { (maxWidth - 20.dp).toPx() }
            val availHeightPx = with(density) { (maxHeight - 40.dp).toPx() }
            val visibleCols = (availWidthPx / metrics.cellWidthPx).toInt().coerceAtLeast(10)
            val estCols = visibleCols.coerceIn(40, 240)
            val estRows = (availHeightPx / metrics.lineHeightPx).roundToInt().coerceIn(12, 100)

            LaunchedEffect(estCols, estRows) {
                reportGrid(estCols, estRows)
            }

            Column(modifier = Modifier.fillMaxSize()) {
                // Compact terminal toolbar.
                Row(
                    modifier =
                        Modifier.fillMaxWidth()
                            .background(colors.bgElevated.copy(alpha = 0.65f))
                            .padding(horizontal = RexSpacing.s3, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (isHerdr) {
                        // Herdr: observe by default (zero resize); Take is explicit and released
                        // on back, background or WS close.
                        Text(
                            text = if (fitMode) "Taking" else "Observe",
                            style = RexType.fs2xsMono,
                            color = if (fitMode) colors.accent else colors.textDim,
                        )
                        TermToolbarPill(
                            label = if (fitMode) "Release PTY" else "Take PTY",
                            active = fitMode,
                            activeColor = colors.accent,
                            onClick = { onToggleFit(estCols, estRows) },
                        )
                    } else {
                        TermToolbarPill(
                            label = if (fitMode) "Fit ${estCols}×${estRows}" else "Watch",
                            active = fitMode,
                            activeColor = colors.accent,
                            onClick = { onToggleFit(estCols, estRows) },
                        )
                    }
                    Text(
                        text = "${snapshot.cols}×${snapshot.rows}",
                        style = RexType.fs2xsMono,
                        color = colors.textDim,
                    )
                    if (!mode2004) {
                        Box(
                            modifier =
                                Modifier.clip(RoundedCornerShape(4.dp))
                                    .background(colors.statusWorkingTint)
                                    .padding(horizontal = 5.dp, vertical = 1.dp),
                        ) {
                            Text(
                                "2004 OFF",
                                style = RexType.fs2xsMono,
                                color = colors.statusWorking,
                            )
                        }
                    }
                    Spacer(Modifier.weight(1f))
                    Text(
                        text = "${liveFontSp.roundToInt()}sp",
                        style = RexType.fs2xsMono,
                        color = colors.textDim,
                        modifier =
                            Modifier.clip(RoundedCornerShape(4.dp))
                                .clickable {
                                    val next = if (liveFontSp >= 16f) 10.5f else liveFontSp + 2f
                                    liveFontSp = next
                                    onUpdateFontSp(next)
                                }
                                .padding(horizontal = 5.dp, vertical = 2.dp),
                    )
                    TermIconToggle(
                        icon = RexIcons.ContentCopy,
                        desc = "Select and copy terminal text",
                        active = selectionWindow != null,
                        onClick = { selectionWindow = snapshot.lines },
                    )
                    TermIconToggle(
                        icon = RexIcons.WrapText,
                        desc = if (wrapLines) "Disable line wrap" else "Enable line wrap",
                        active = wrapLines,
                        onClick = onToggleWrap,
                    )
                    TermIconToggle(
                        icon = RexIcons.Keyboard,
                        desc = if (quickKeysExpanded) "Hide quick keys" else "Show quick keys",
                        active = quickKeysExpanded,
                        onClick = onToggleQuickKeys,
                    )
                }

                Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

                Box(
                    modifier =
                        Modifier.weight(1f).fillMaxWidth().twoFingerPinch { zoom ->
                            val next = (liveFontSp * zoom).coerceIn(8f, 22f)
                            if (kotlin.math.abs(next - liveFontSp) >= 0.15f) {
                                liveFontSp = next
                                onUpdateFontSp(next)
                            }
                        },
                ) {
                    val maxCells =
                        if (wrapLines) {
                            visibleCols
                        } else {
                            remember(snapshot.lines, visibleCols) {
                                var widest = maxOf(visibleCols, snapshot.cols)
                                for (line in snapshot.lines) {
                                    widest = maxOf(widest, line.cellCount)
                                }
                                widest.coerceAtMost(NO_WRAP_MAX_CELLS)
                            }
                        }
                    val contentWidthDp =
                        with(density) { (maxCells * metrics.cellWidthPx + 2 * padStartPx).toDp() }
                    val listMod =
                        if (wrapLines) {
                            Modifier.fillMaxSize()
                        } else {
                            Modifier.fillMaxHeight()
                                .horizontalScroll(hScrollState)
                                .width(contentWidthDp)
                        }
                    val cursorRow = if (snapshot.cursorVisible) snapshot.cursorY else -1
                    LazyColumn(
                        state = listState,
                        modifier =
                            listMod.pointerInput(Unit) {
                                detectTapGestures(
                                    onTap = { tapSurface() },
                                    onLongPress = { selectionWindow = snapshot.lines },
                                )
                            },
                        contentPadding = PaddingValues(top = 8.dp, bottom = 24.dp),
                    ) {
                        itemsIndexed(
                            items = snapshot.lines,
                            key = { _, line -> line.id },
                        ) { index, line ->
                            VtRow(
                                line = line,
                                renderer = renderer,
                                visibleCols = visibleCols,
                                wrap = wrapLines,
                                cursorCol = if (index == cursorRow) snapshot.cursorX else -1,
                                horizontalPaddingPx = padStartPx,
                            )
                        }
                    }

                    // Tiered history: only when the bridge says there is more (never on
                    // alt-screen panes, so Claude/nvim never show a dead button).
                    if (
                        snapshot.hasMoreHistory &&
                            !snapshot.hasMoreLocal &&
                            atTop &&
                            snapshot.lines.isNotEmpty()
                    ) {
                        Surface(
                            onClick = {
                                pendingAnchorFromBottom =
                                    snapshot.lines.size - listState.firstVisibleItemIndex
                                onLoadEarlierHistory()
                            },
                            shape = RoundedCornerShape(RexRadii.pill),
                            color = colors.bgElevated,
                            border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                            shadowElevation = 3.dp,
                            modifier = Modifier.align(Alignment.TopCenter).padding(top = 8.dp),
                        ) {
                            Text(
                                text = "Load earlier",
                                style = RexType.fs2xsMono,
                                color = colors.textStrong,
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 5.dp),
                            )
                        }
                    }

                    // Floating jump-to-latest pill inside dedicated 44dp right gutter.
                    if (isUserScrolling && snapshot.lines.isNotEmpty()) {
                        Box(
                            modifier =
                                Modifier.align(Alignment.BottomEnd)
                                    .width(RexSizes.terminalRightGutter)
                                    .padding(end = 4.dp, bottom = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Surface(
                                onClick = {
                                    isUserScrolling = false
                                    onResetWindow()
                                    scope.launch {
                                        listState.animateScrollToItem(snapshot.lines.lastIndex)
                                    }
                                },
                                shape = CircleShape,
                                color = colors.bgElevated,
                                border = BorderStroke(1.dp, colors.accent.copy(alpha = 0.65f)),
                                shadowElevation = 4.dp,
                                modifier = Modifier.size(38.dp),
                            ) {
                                Box(contentAlignment = Alignment.Center) {
                                    Icon(
                                        imageVector = RexIcons.ArrowDownward,
                                        contentDescription = "Jump to latest terminal output",
                                        tint = colors.accent,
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

    selectionWindow?.let { frozen ->
        TerminalSelectionSheet(
            lines = frozen,
            fontSp = liveFontSp,
            onCopy = { text ->
                onCopiedToast("Copied terminal text")
                text
            },
            onDone = { selectionWindow = null },
        )
    }
}

/**
 * Explicit selection mode: a frozen copy of the visible window inside a `SelectionContainer`, with
 * Copy (all) and Done. Nothing here runs while the live terminal streams or flings.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TerminalSelectionSheet(
    lines: List<VtLine>,
    fontSp: Float,
    onCopy: (String) -> String,
    onDone: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val clipboard = LocalClipboardManager.current
    val textStyle =
        remember(fontSp, colors.termFg) {
            RexType.fsSmMono.copy(
                fontSize = fontSp.sp,
                lineHeight = (fontSp * 1.32f).sp,
                color = colors.termFg,
            )
        }
    val annotated =
        remember(lines, colors.themeId) {
            lines.map { VtPalette.toAnnotatedString(it, colors) }
        }
    ModalBottomSheet(
        onDismissRequest = onDone,
        containerColor = colors.termBg,
        contentColor = colors.termFg,
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = RexSpacing.s4, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(
                "Select text",
                style = RexType.fsSmMedium,
                color = colors.textStrong,
                modifier = Modifier.weight(1f),
            )
            TermToolbarPill(
                label = "Copy",
                active = false,
                activeColor = colors.accent,
                onClick = {
                    val all = lines.joinToString("\n") { it.plainText.trimEnd() }
                    clipboard.setText(AnnotatedString(onCopy(all)))
                },
            )
            TermToolbarPill(
                label = "Done",
                active = true,
                activeColor = colors.accent,
                onClick = onDone,
            )
        }
        SelectionContainer {
            LazyColumn(
                modifier = Modifier.fillMaxWidth().fillMaxHeight(0.82f),
                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                state =
                    rememberLazyListState(
                        initialFirstVisibleItemIndex = (lines.size - 1).coerceAtLeast(0),
                    ),
            ) {
                items(annotated.size) { i ->
                    val text = annotated[i]
                    Text(
                        text = if (text.isEmpty()) AnnotatedString(" ") else text,
                        style = textStyle,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
        }
    }
}

private const val NO_WRAP_MAX_CELLS = 1_024

@Composable
private fun TermToolbarPill(
    label: String,
    active: Boolean,
    activeColor: Color,
    onClick: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.pill),
        color = if (active) activeColor.copy(alpha = 0.16f) else colors.bgPanel,
        border =
            BorderStroke(
                RexSizes.hairline,
                if (active) activeColor.copy(alpha = 0.6f) else colors.border,
            ),
    ) {
        Text(
            text = label,
            style =
                RexType.fs2xsMono.copy(
                    fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                ),
            color = if (active) activeColor else colors.textDim,
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
        )
    }
}

@Composable
private fun TermIconToggle(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    desc: String,
    active: Boolean,
    onClick: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    Box(
        modifier =
            Modifier.size(RexSizes.touchTargetMin).clickable(onClick = onClick).semantics {
                contentDescription = desc
            },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier =
                Modifier.size(30.dp)
                    .clip(RoundedCornerShape(RexRadii.sm))
                    .background(if (active) colors.accentTint else Color.Transparent),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = if (active) colors.accent else colors.textDim,
                modifier = Modifier.size(16.dp),
            )
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun InspectTab(
    block: BlockSummary,
    detail: BlockDetailResponse?,
    diff: DiffResponse?,
    supportsGitDiff: Boolean,
    actions: List<RexActionItem>,
    actionQuery: String,
    bridgeUrl: String,
    directRexUrl: String,
    onShowOnMac: () -> Unit,
    onOpenUrl: (String) -> Unit,
    onActionQueryChange: (String) -> Unit,
    onRunPaletteAction: (RexActionItem) -> Unit,
    onCopiedToast: (String) -> Unit,
) {
    val colors = RexThemeTokens.colors
    val clipboard = LocalClipboardManager.current
    val expandedFiles = remember(block.blockId) { mutableStateMapOf<String, Boolean>() }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding =
            PaddingValues(
                start = RexSpacing.s4,
                end = RexSpacing.s4,
                top = RexSpacing.s4,
                bottom = 88.dp,
            ),
        verticalArrangement = Arrangement.spacedBy(RexSpacing.s3),
    ) {
        // Quick Show on Mac action.
        item(key = "inspect_mac") {
            Surface(
                onClick = onShowOnMac,
                shape = RoundedCornerShape(RexRadii.lg),
                color = colors.accentTint,
                border = BorderStroke(RexSizes.hairline, colors.accent.copy(alpha = 0.45f)),
                modifier =
                    Modifier.fillMaxWidth().defaultMinSize(minHeight = RexSizes.touchTargetMin),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Icon(
                        RexIcons.DesktopMac,
                        null,
                        tint = colors.accent,
                        modifier = Modifier.size(18.dp),
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text("Show on Mac", style = RexType.fsMdMedium, color = colors.textStrong)
                        Text(
                            text =
                                if (block.isHerdr) {
                                    "Explicitly focuses this pane in Herdr on your Mac."
                                } else {
                                    "Explicitly focuses this pane in Rex.app on your Mac."
                                },
                            style = RexType.fsXs,
                            color = colors.textDim,
                        )
                    }
                    Icon(
                        RexIcons.OpenInNew,
                        null,
                        tint = colors.accent,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }

        // Process tree & preferred foreground cwd.
        item(key = "inspect_process") {
            InspectCard(title = "Process & Workspace") {
                val proc = detail?.process
                val preferredCwd = proc?.preferredCwd() ?: block.cwd
                InspectKeyValue("cwd", preferredCwd.ifBlank { "—" }, mono = true)
                InspectKeyValue("blockId", block.blockId, mono = true)
                block.transcriptProfile?.let { prof ->
                    InspectKeyValue("profile", prof, mono = true)
                }
                if (proc?.lastExit != null || block.lastExit != null) {
                    InspectKeyValue(
                        "lastExit",
                        (proc?.lastExit ?: block.lastExit).toString(),
                        mono = true,
                    )
                }
                val chain =
                    buildList<Pair<String, ProcessNode>> {
                        proc?.child?.let { add("root" to it) }
                        proc?.ancestors?.forEach { anc ->
                            if (anc.pid != proc.child?.pid) add("parent" to anc)
                        }
                        proc?.foreground?.let { add("fg" to it) }
                    }
                if (chain.isNotEmpty()) {
                    HorizontalDivider(
                        color = colors.border,
                        modifier = Modifier.padding(vertical = 4.dp),
                    )
                    for ((role, node) in chain) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Text(
                                text = role,
                                style = RexType.fs2xsMono,
                                color = if (role == "fg") colors.accent else colors.textDim,
                                modifier = Modifier.width(44.dp),
                            )
                            Text(
                                text = "${node.argv0.ifBlank { node.name }} (${node.pid})",
                                style = RexType.fsXsMono,
                                color = if (role == "fg") colors.textStrong else colors.text,
                            )
                        }
                    }
                }
                val modes = detail?.modes
                Spacer(Modifier.height(4.dp))
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    val m2004 = modes?.bracketedPaste2004 ?: block.mode2004
                    ModeBadge("DEC 2004 ${if (m2004) "ON" else "OFF"}", ok = m2004)
                    if (modes?.altScreen == true) ModeBadge("AltScreen", ok = true)
                    if (modes?.kittyKeyboard == true) ModeBadge("Kitty KB", ok = true)
                    if (modes?.focusEvents == true) ModeBadge("Focus", ok = true)
                    ModeBadge("${block.cols}×${block.rows}", ok = true)
                }
            }
        }

        // Listening TCP ports.
        val ports = detail?.ports.orEmpty()
        if (ports.isNotEmpty() || block.ports.isNotEmpty()) {
            item(key = "inspect_ports") {
                InspectCard(title = "Listening Ports") {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        if (ports.isNotEmpty()) {
                            for (p in ports) {
                                Surface(
                                    onClick = { onOpenUrl(p.url) },
                                    shape = RoundedCornerShape(RexRadii.md),
                                    color = colors.bgElevated,
                                    border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                                    modifier = Modifier.defaultMinSize(minHeight = 40.dp),
                                ) {
                                    Row(
                                        modifier =
                                            Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    ) {
                                        Text(
                                            text = ":${p.port}",
                                            style =
                                                RexType.fsSmMono.copy(
                                                    fontWeight = FontWeight.SemiBold,
                                                ),
                                            color = colors.accent,
                                        )
                                        Text(
                                            text = p.processName.ifBlank { p.protocol },
                                            style = RexType.fs2xs,
                                            color = colors.textDim,
                                        )
                                        Icon(
                                            imageVector = RexIcons.ContentCopy,
                                            contentDescription = "Copy port URL",
                                            tint = colors.textDim,
                                            modifier =
                                                Modifier.size(16.dp).clickable {
                                                    clipboard.setText(AnnotatedString(p.url))
                                                    onCopiedToast("Copied ${p.url}")
                                                },
                                        )
                                    }
                                }
                            }
                        } else {
                            for (port in block.ports) {
                                val url = HostUrls.macPortUrl(port, bridgeUrl, directRexUrl)
                                Surface(
                                    onClick = { onOpenUrl(url) },
                                    shape = RoundedCornerShape(RexRadii.md),
                                    color = colors.bgElevated,
                                    border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                                ) {
                                    Text(
                                        text = ":$port",
                                        style = RexType.fsSmMono,
                                        color = colors.accent,
                                        modifier =
                                            Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Git branch/dirty & syntax-tinted unified diff viewer.
        item(key = "inspect_git") {
            InspectCard(title = "Git & Diff") {
                val git = diff?.git
                if (!supportsGitDiff) {
                    Text(
                        text =
                            "Git status & diffs require Bridge mode (Rex rev 37 exposes no git API).",
                        style = RexType.fsSm,
                        color = colors.textDim,
                    )
                } else if (git == null) {
                    Text(
                        text = "No git repository detected.",
                        style = RexType.fsSm,
                        color = colors.textDim,
                    )
                } else {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Text(
                            text = "${git.repo} · ${git.branch}${if (git.dirty) "*" else ""}",
                            style = RexType.fsSmMono.copy(fontWeight = FontWeight.SemiBold),
                            color = colors.textStrong,
                            modifier = Modifier.weight(1f),
                        )
                        if (git.added > 0 || git.removed > 0) {
                            Text(
                                "+${git.added}",
                                style = RexType.fsXsMono,
                                color = colors.statusDone,
                            )
                            Text(
                                "-${git.removed}",
                                style = RexType.fsXsMono,
                                color = colors.statusError,
                            )
                        } else {
                            Text("clean", style = RexType.fsXsMono, color = colors.statusDone)
                        }
                    }
                    if (git.ahead > 0 || git.behind > 0 || git.untrackedCount > 0) {
                        Text(
                            text =
                                "↑${git.ahead} ↓${git.behind} · staged ${git.stagedCount} · " +
                                    "unstaged ${git.unstagedCount} · untracked ${git.untrackedCount}",
                            style = RexType.fs2xsMono,
                            color = colors.textDim,
                        )
                    }
                    val files = diff.files
                    if (files.isNotEmpty()) {
                        Spacer(Modifier.height(4.dp))
                        for (file in files) {
                            val isExpanded = expandedFiles[file.path] ?: (files.size <= 2)
                            DiffFileView(
                                file = file,
                                expanded = isExpanded,
                                onToggle = { expandedFiles[file.path] = !isExpanded },
                            )
                        }
                    }
                }
            }
        }

        // OSC 7501 status record history (stale filtered + elevated child highlighted).
        val osc = detail?.oscHistory.orEmpty()
        if (osc.isNotEmpty()) {
            item(key = "inspect_osc") {
                InspectCard(title = "OSC 7501 Status History") {
                    for (rec in osc.asReversed()) {
                        OscRecordRow(rec)
                    }
                }
            }
        }

        // Searchable Rex Command Palette (allowlisted named verbs).
        item(key = "inspect_palette") {
            InspectCard(title = "Rex Command Palette") {
                Box(
                    modifier =
                        Modifier.fillMaxWidth()
                            .height(40.dp)
                            .clip(RoundedCornerShape(RexRadii.md))
                            .background(colors.bgInput)
                            .border(
                                RexSizes.hairline,
                                colors.border,
                                RoundedCornerShape(RexRadii.md),
                            )
                            .padding(horizontal = 10.dp),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    if (actionQuery.isEmpty()) {
                        Text(
                            "Filter allowlisted actions…",
                            style = RexType.fsInput,
                            color = colors.textDim,
                        )
                    }
                    BasicTextField(
                        value = actionQuery,
                        onValueChange = onActionQueryChange,
                        textStyle = RexType.fsInput.copy(color = colors.textStrong),
                        cursorBrush = SolidColor(colors.accent),
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Spacer(Modifier.height(4.dp))
                for (action in actions) {
                    Row(
                        modifier =
                            Modifier.fillMaxWidth()
                                .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                                .clip(RoundedCornerShape(RexRadii.md))
                                .clickable { onRunPaletteAction(action) }
                                .padding(horizontal = 6.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = action.label,
                                style = RexType.fsSmMedium,
                                color =
                                    if (action.destructive) colors.statusError
                                    else colors.textStrong,
                            )
                            Text(
                                text = action.name,
                                style = RexType.fs2xsMono,
                                color = colors.textDim,
                            )
                        }
                        Icon(
                            imageVector = RexIcons.PlayArrow,
                            contentDescription = "Run ${action.label}",
                            tint = if (action.destructive) colors.statusError else colors.accent,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun InspectCard(title: String, content: @Composable () -> Unit) {
    val colors = RexThemeTokens.colors
    Surface(
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(text = title.uppercase(), style = RexType.fs2xs, color = colors.textDim)
            content()
        }
    }
}

@Composable
private fun InspectKeyValue(key: String, value: String, mono: Boolean = false) {
    val colors = RexThemeTokens.colors
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Text(
            text = key,
            style = RexType.fsXsMono,
            color = colors.textDim,
            modifier = Modifier.width(64.dp),
        )
        Text(
            text = value,
            style = if (mono) RexType.fsXsMono else RexType.fsXs,
            color = colors.text,
            modifier = Modifier.weight(1f),
        )
    }
}

@Composable
private fun ModeBadge(label: String, ok: Boolean) {
    val colors = RexThemeTokens.colors
    Box(
        modifier =
            Modifier.clip(RoundedCornerShape(RexRadii.pill))
                .background(if (ok) colors.bgElevated else colors.statusWorkingTint)
                .border(
                    RexSizes.hairline,
                    if (ok) colors.border else colors.statusWorking.copy(alpha = 0.5f),
                    RoundedCornerShape(RexRadii.pill),
                )
                .padding(horizontal = 8.dp, vertical = 2.dp),
    ) {
        Text(
            text = label,
            style = RexType.fs2xsMono,
            color = if (ok) colors.textDim else colors.statusWorking,
        )
    }
}

@Composable
private fun DiffFileView(file: DiffFile, expanded: Boolean, onToggle: () -> Unit) {
    val colors = RexThemeTokens.colors
    Column(
        modifier =
            Modifier.fillMaxWidth()
                .clip(RoundedCornerShape(RexRadii.md))
                .background(colors.bgInput)
                .border(RexSizes.hairline, colors.border, RoundedCornerShape(RexRadii.md)),
    ) {
        Row(
            modifier =
                Modifier.fillMaxWidth()
                    .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                    .background(colors.bgElevated)
                    .clickable(onClick = onToggle)
                    .padding(horizontal = 10.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                text = file.path,
                style = RexType.fsXsMono.copy(fontWeight = FontWeight.Medium),
                color = colors.textStrong,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Text("+${file.added}", style = RexType.fs2xsMono, color = colors.statusDone)
            Text("-${file.removed}", style = RexType.fs2xsMono, color = colors.statusError)
            Icon(
                imageVector = if (expanded) RexIcons.ExpandLess else RexIcons.ExpandMore,
                contentDescription = null,
                tint = colors.textDim,
                modifier = Modifier.size(15.dp),
            )
        }
        if (expanded && !file.binary && file.patch.isNotBlank()) {
            val hScroll = rememberScrollState()
            Column(
                modifier =
                    Modifier.fillMaxWidth().horizontalScroll(hScroll).padding(vertical = 6.dp),
            ) {
                for (line in file.patch.lines()) {
                    val (bg, fg) =
                        when {
                            line.startsWith("@@") -> colors.accentTint to colors.accent
                            line.startsWith("+") -> colors.statusDoneTint to colors.statusDone
                            line.startsWith("-") -> colors.statusErrorTint to colors.statusError
                            else -> Color.Transparent to colors.text
                        }
                    Text(
                        text = line.ifEmpty { " " },
                        style = RexType.fsXsMono.copy(fontSize = 11.5.sp, lineHeight = 17.sp),
                        color = fg,
                        softWrap = false,
                        modifier = Modifier.background(bg).padding(horizontal = 10.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun OscRecordRow(rec: OscStatusRecord) {
    val colors = RexThemeTokens.colors
    Row(
        modifier =
            Modifier.fillMaxWidth()
                .clip(RoundedCornerShape(RexRadii.sm))
                .background(if (rec.elevated) colors.statusBlockedTint else colors.bgElevated)
                .padding(horizontal = 8.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        StatusDot(state = rec.state, size = 7.dp)
        Column(modifier = Modifier.weight(1f)) {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = rec.id ?: "root",
                    style = RexType.fs2xsMono.copy(fontWeight = FontWeight.SemiBold),
                    color = if (rec.stale) colors.textDim else colors.textStrong,
                )
                Text(
                    text = "${rec.ownerName}:${rec.ownerPid}",
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                )
                if (rec.stale) {
                    Text("stale", style = RexType.fs2xsMono, color = colors.textDim)
                }
                if (rec.elevated) {
                    Text("elevated", style = RexType.fs2xsMono, color = colors.statusBlocked)
                }
            }
            rec.message
                ?.takeIf { it.isNotBlank() }
                ?.let { msg ->
                    Text(
                        text = msg,
                        style = RexType.fsXs,
                        color = if (rec.stale) colors.textDim else colors.text,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
        }
    }
}

@Composable
private fun ComposerDock(
    value: TextFieldValue,
    isSending: Boolean,
    isDictating: Boolean,
    dictationPartial: String,
    heldModifiers: String?,
    /** Set while Send answers the prompt on screen instead of messaging the agent. */
    promptReplyHint: String?,
    mode2004: Boolean,
    banner: ComposerBanner,
    onValueChange: (TextFieldValue) -> Unit,
    onSend: () -> Unit,
    onForceSendWhileTyping: () -> Unit,
    onFlattenAndSend: () -> Unit,
    onSendUnsafeNewlines: () -> Unit,
    onDismissBanner: () -> Unit,
    onHoldDictateStart: () -> Unit,
    onHoldDictateStop: () -> Unit,
    attachmentSlot: @Composable () -> Unit,
    /** Null hides the paperclip (no `block-files` support, or the pane takes no input). */
    onAttachFiles: ((List<Uri>) -> Unit)?,
    /** Set on the Terminal tab: switches from this message box to typing into the terminal. */
    onTypeInTerminal: (() -> Unit)? = null,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current
    val canSend = value.text.isNotBlank() && !isSending

    Column(
        modifier =
            Modifier.fillMaxWidth()
                .background(colors.bgPanel)
                .border(RexSizes.hairline, colors.border),
    ) {
        if (banner !is ComposerBanner.None) {
            ComposerGuardBanner(
                banner = banner,
                onForceSendWhileTyping = onForceSendWhileTyping,
                onFlattenAndSend = onFlattenAndSend,
                onSendUnsafeNewlines = onSendUnsafeNewlines,
                onDismiss = onDismissBanner,
            )
        }

        if (isDictating || dictationPartial.isNotBlank()) {
            Row(
                modifier =
                    Modifier.fillMaxWidth()
                        .background(colors.accentTint)
                        .padding(horizontal = 12.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Box(modifier = Modifier.size(6.dp).clip(CircleShape).background(colors.accent))
                Text(
                    text = dictationPartial.ifBlank { "Dictating — lands at caret unsent…" },
                    style = RexType.fsXs,
                    color = colors.textStrong,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        attachmentSlot()

        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp),
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            if (onAttachFiles != null) {
                AttachFileButton(onAttach = onAttachFiles)
            }

            if (onTypeInTerminal != null) {
                DockIconButton(
                    icon = RexIcons.Keyboard,
                    label = "Type straight into the terminal",
                    onClick = onTypeInTerminal,
                )
            }

            // 16sp hard minimum input font prevents mobile zoom (docs/design-tokens.md).
            Box(
                modifier =
                    Modifier.weight(1f)
                        .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                        .clip(RoundedCornerShape(RexRadii.lg))
                        .background(colors.bgInput)
                        .border(
                            RexSizes.hairline,
                            if (heldModifiers != null) colors.accent else colors.borderStrong,
                            RoundedCornerShape(RexRadii.lg),
                        )
                        .padding(horizontal = 12.dp, vertical = 10.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                val placeholderText =
                    when {
                        heldModifiers != null -> "$heldModifiers held · type a key…"
                        promptReplyHint != null -> promptReplyHint
                        !mode2004 -> "Message (single line · 2004 OFF)…"
                        else -> "Message agent…"
                    }
                if (value.text.isEmpty()) {
                    Text(
                        text = placeholderText,
                        style = RexType.fsInput,
                        color = colors.textDim,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                BasicTextField(
                    value = value,
                    onValueChange = onValueChange,
                    textStyle = RexType.fsInput.copy(color = colors.textStrong),
                    cursorBrush = SolidColor(colors.accent),
                    maxLines = 5,
                    modifier =
                        Modifier.fillMaxWidth().semantics {
                            contentDescription = placeholderText
                        },
                )
            }

            // Hold-to-dictate mic button (always inserts text at caret UNSENT).
            Box(
                modifier =
                    Modifier.size(RexSizes.touchTargetMin)
                        .clip(CircleShape)
                        .background(if (isDictating) colors.accentTint else colors.bgElevated)
                        .border(
                            RexSizes.hairline,
                            if (isDictating) colors.accent else colors.border,
                            CircleShape,
                        )
                        .semantics { contentDescription = "Hold to dictate into composer" }
                        .pointerInput(Unit) {
                            detectTapGestures(
                                onPress = {
                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                    onHoldDictateStart()
                                    tryAwaitRelease()
                                    onHoldDictateStop()
                                },
                            )
                        },
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = RexIcons.Mic,
                    contentDescription = null,
                    tint = if (isDictating) colors.accent else colors.text,
                    modifier = Modifier.size(19.dp),
                )
            }

            // Guarded Send button.
            Surface(
                onClick = onSend,
                enabled = canSend,
                shape = CircleShape,
                color = if (canSend) colors.primary else colors.bgElevated,
                modifier = Modifier.size(RexSizes.touchTargetMin),
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = RexIcons.Send,
                        contentDescription = "Send message",
                        tint = if (canSend) colors.primaryText else colors.textDim,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun ComposerGuardBanner(
    banner: ComposerBanner,
    onForceSendWhileTyping: () -> Unit,
    onFlattenAndSend: () -> Unit,
    onSendUnsafeNewlines: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val tint =
        when (banner) {
            is ComposerBanner.AgentBlocked -> colors.statusBlockedTint
            is ComposerBanner.Error -> colors.statusErrorTint
            else -> colors.statusWorkingTint
        }
    val fg =
        when (banner) {
            is ComposerBanner.AgentBlocked -> colors.statusBlocked
            is ComposerBanner.Error -> colors.statusError
            else -> colors.statusWorking
        }
    Column(
        modifier =
            Modifier.fillMaxWidth().background(tint).padding(horizontal = 12.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                text =
                    when (banner) {
                        is ComposerBanner.InputBusy ->
                            "Mac user may be typing" +
                                (banner.draftPreview?.let { ": “$it”" } ?: ".")
                        is ComposerBanner.Mode2004Off ->
                            "DEC mode 2004 is OFF — multi-line paste would submit early."
                        is ComposerBanner.AgentBlocked -> banner.message
                        is ComposerBanner.Error -> banner.message
                        ComposerBanner.None -> ""
                    },
                style = RexType.fsXs,
                color = colors.textStrong,
                modifier = Modifier.weight(1f),
            )
            Icon(
                imageVector = RexIcons.Close,
                contentDescription = "Dismiss warning",
                tint = fg,
                modifier = Modifier.size(22.dp).clickable(onClick = onDismiss).padding(2.dp),
            )
        }
        when (banner) {
            is ComposerBanner.InputBusy -> {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    BannerActionChip("Send anyway", fg, onClick = onForceSendWhileTyping)
                }
            }
            is ComposerBanner.Mode2004Off -> {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    BannerActionChip("Flatten to 1 line", colors.accent, onClick = onFlattenAndSend)
                    BannerActionChip("Send raw", fg, onClick = onSendUnsafeNewlines)
                }
            }
            else -> Unit
        }
    }
}

@Composable
private fun BannerActionChip(label: String, color: Color, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.sm),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, color.copy(alpha = 0.6f)),
    ) {
        Text(
            text = label,
            style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
            color = color,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
        )
    }
}

private const val PROMPT_CARD_CLEARANCE_DP = 28

// The voice capsule floats 10dp above the dock and stands 48dp tall; 8dp of air above that.
private const val VOICE_CAPSULE_CLEARANCE_DP = 66

/**
 * Bottom room the stream leaves for what floats over it, so its last entry can always be scrolled
 * clear. With no prompt that is the voice capsule in the corner, whose label can be any width. The
 * prompt card's height follows its question and options and drops to one line when collapsed, so
 * the measured height wins; the fixed value only covers the frame before the first measurement.
 */
internal fun streamBottomPaddingDp(promptShown: Boolean, measuredCardDp: Int): Int =
    when {
        !promptShown -> VOICE_CAPSULE_CLEARANCE_DP
        measuredCardDp > 0 -> measuredCardDp + PROMPT_CARD_CLEARANCE_DP
        else -> 250
    }

/**
 * The jump-to-latest button sits mid-screen, beside the capsule, and only a prompt card lifts it.
 */
internal fun streamJumpBottomPaddingDp(promptShown: Boolean, measuredCardDp: Int): Int =
    if (promptShown) streamBottomPaddingDp(promptShown, measuredCardDp) - 8 else 12
