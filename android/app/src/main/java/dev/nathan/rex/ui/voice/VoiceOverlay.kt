package dev.nathan.rex.ui.voice

import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.model.BosunAttachStatus
import dev.nathan.rex.model.VoiceMode
import dev.nathan.rex.model.VoicePlace
import dev.nathan.rex.theme.RexMotion
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.SyncDialogSystemBarPolarity
import dev.nathan.rex.ui.components.rememberReducedMotion
import dev.nathan.rex.voice.AudioRouteKind
import dev.nathan.rex.voice.VoiceUiState
import dev.nathan.rex.voice.VoiceVisualState

/**
 * Persistent floating `48.dp` Voice Capsule.
 *
 * - Tap opens [VoiceSheet] (UI only — never auto-claims mic!).
 * - Long-press runs instant Push-to-Talk (haptic tick on press/release).
 * - Starts quiet and static (`off`) on launch; zero network or audio activity.
 */
@Composable
fun FloatingVoiceCapsule(
    voice: VoiceUiState,
    onTapOpenSheet: () -> Unit,
    onPttPress: () -> Unit,
    onPttRelease: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current
    val reducedMotion = rememberReducedMotion()

    val ringColor =
        when (voice.visualState) {
            VoiceVisualState.OFF -> colors.borderStrong
            VoiceVisualState.STARTING,
            VoiceVisualState.RECONNECTING -> colors.statusWorking
            VoiceVisualState.LISTENING -> colors.statusDone
            VoiceVisualState.SPEAKING -> colors.statusWorking
            VoiceVisualState.PTT -> colors.accent
            VoiceVisualState.ERROR -> colors.statusError
        }

    val breatheAlpha =
        if (
            !reducedMotion &&
                (voice.visualState == VoiceVisualState.STARTING ||
                    voice.visualState == VoiceVisualState.RECONNECTING)
        ) {
            val t = rememberInfiniteTransition(label = "voice_breathe")
            t.animateFloat(
                    initialValue = 0.45f,
                    targetValue = 1f,
                    animationSpec =
                        infiniteRepeatable(
                            animation = tween(RexMotion.DUR_BREATHE_MS / 2),
                            repeatMode = RepeatMode.Reverse,
                        ),
                    label = "voice_alpha",
                )
                .value
        } else {
            1f
        }

    val smoothAmp by
        animateFloatAsState(
            targetValue = voice.amplitude.coerceIn(0f, 1f),
            animationSpec = tween(90),
            label = "voice_amp",
        )

    val isLive = voice.connected || voice.connecting || voice.reconnecting
    val targetLabel =
        when {
            voice.visualState == VoiceVisualState.PTT -> "Talking…"
            voice.visualState == VoiceVisualState.ERROR -> "Error"
            !isLive -> "Voice"
            voice.mode == VoiceMode.SESSION && !voice.attachedBlockTitle.isNullOrBlank() ->
                voice.attachedBlockTitle.take(14)
            else -> "Operator"
        }

    Surface(
        shape = RoundedCornerShape(RexRadii.pill),
        color = colors.bgPanel.copy(alpha = 0.96f),
        border = BorderStroke(if (isLive) 1.5.dp else 1.dp, ringColor.copy(alpha = breatheAlpha)),
        shadowElevation = 6.dp,
        modifier =
            modifier
                .height(RexSizes.voiceCapsuleHeight)
                .semantics {
                    contentDescription =
                        "Voice capsule, ${voice.visualState.label}. Tap for voice sheet, hold for push to talk."
                }
                .pointerInput(Unit) {
                    detectTapGestures(
                        onTap = { onTapOpenSheet() },
                        onLongPress = {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            onPttPress()
                        },
                        onPress = {
                            tryAwaitRelease()
                            onPttRelease()
                        },
                    )
                },
    ) {
        Row(
            modifier = Modifier.padding(start = 8.dp, end = 14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(modifier = Modifier.size(32.dp), contentAlignment = Alignment.Center) {
                if (isLive && smoothAmp > 0.02f) {
                    Canvas(modifier = Modifier.size(32.dp)) {
                        val r = size.minDimension / 2f * (0.72f + 0.28f * smoothAmp)
                        drawCircle(
                            color = ringColor.copy(alpha = 0.30f),
                            radius = r,
                        )
                        drawCircle(
                            color = ringColor,
                            radius = r,
                            style = Stroke(width = 1.5.dp.toPx()),
                        )
                    }
                }
                Box(
                    modifier =
                        Modifier.size(28.dp)
                            .alpha(breatheAlpha)
                            .clip(CircleShape)
                            .background(
                                if (isLive) ringColor.copy(alpha = 0.18f) else colors.bgElevated,
                            ),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector =
                            when {
                                voice.userMuted && voice.connected -> RexIcons.MicOff
                                isLive -> RexIcons.GraphicEq
                                else -> RexIcons.Mic
                            },
                        contentDescription = null,
                        tint = if (isLive) ringColor else colors.text,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
            Text(
                text = targetLabel,
                style = RexType.fsSmMedium,
                color = if (isLive) colors.textStrong else colors.text,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (isLive && voice.isDemo) {
                Text(text = "sim", style = RexType.fs2xsMono, color = colors.textDim)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VoiceSheet(
    voice: VoiceUiState,
    activeBlock: BlockSummary?,
    onDismiss: () -> Unit,
    onConnect: () -> Unit,
    onDisconnect: () -> Unit,
    onTalkHere: () -> Unit,
    onToggleMute: () -> Unit,
    onSetPtt: (Boolean) -> Unit,
    onPttHeld: (Boolean) -> Unit,
    onBargeIn: () -> Unit,
    onSetMode: (VoiceMode) -> Unit,
    onTakeOverAttach: (BlockSummary, String?) -> Unit,
    onStopAgentEsc: () -> Unit,
    onDismissWarning: (String) -> Unit,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val captionsListState = rememberLazyListState()
    var confirmStopAgent by remember { mutableStateOf(false) }

    LaunchedEffect(voice.captions.size) {
        if (voice.captions.isNotEmpty()) {
            captionsListState.animateScrollToItem(voice.captions.lastIndex)
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.bgPanel,
        contentColor = colors.text,
        shape = RoundedCornerShape(topStart = RexRadii.xl, topEnd = RexRadii.xl),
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
            // Sheet Header: Title + Place pill + Audio route badge.
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(text = "Bosun Voice", style = RexType.fsXl, color = colors.textStrong)
                    Text(
                        text =
                            buildString {
                                append(voice.engineLabel)
                                append(" · ")
                                append(voice.selfIdentity)
                                if (voice.networkPath.isNotBlank()) {
                                    append(" · ")
                                    append(voice.networkPath)
                                }
                            },
                        style = RexType.fs2xsMono,
                        color = colors.textDim,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                VoicePlacePill(place = voice.place, other = voice.otherAudio)
                AudioRouteBadge(route = voice.audioRoute)
            }

            // Mode toggle: Operator vs Session.
            SegmentedPill(
                items = listOf(VoiceMode.OPERATOR to "Operator", VoiceMode.SESSION to "Session"),
                selected = voice.mode,
                onSelect = onSetMode,
                modifier = Modifier.fillMaxWidth(),
            )

            // Attach status line (exact Bosun attach status enum).
            if (voice.mode == VoiceMode.SESSION || voice.attachStatus != null) {
                val st = voice.attachStatus
                val statusColor =
                    when (st) {
                        BosunAttachStatus.STARTED,
                        BosunAttachStatus.ALREADY_RUNNING,
                        BosunAttachStatus.MOVED -> colors.statusDone
                        BosunAttachStatus.RUNNING_ELSEWHERE,
                        BosunAttachStatus.CHANGED,
                        BosunAttachStatus.NEEDS_CHOICE -> colors.statusWorking
                        BosunAttachStatus.VOICE_FAILED,
                        BosunAttachStatus.FAILED -> colors.statusError
                        null -> colors.textDim
                    }
                Row(
                    modifier =
                        Modifier.fillMaxWidth()
                            .clip(RoundedCornerShape(RexRadii.md))
                            .background(colors.bgElevated)
                            .border(
                                RexSizes.hairline,
                                colors.border,
                                RoundedCornerShape(RexRadii.md),
                            )
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text =
                                voice.attachedBlockTitle
                                    ?: activeBlock?.title
                                    ?: "No session selected",
                            style = RexType.fsSmMedium,
                            color = colors.textStrong,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        val desc =
                            voice.attachMessage
                                ?: st?.let { "${it.label} (${it.wire})" }
                                ?: "Binds voice turns to this Rex pane"
                        Text(text = desc, style = RexType.fs2xs, color = statusColor)
                    }
                    if (st == BosunAttachStatus.RUNNING_ELSEWHERE && activeBlock != null) {
                        Surface(
                            onClick = { onTakeOverAttach(activeBlock, voice.attachCurrentOwner) },
                            shape = RoundedCornerShape(RexRadii.sm),
                            color = colors.statusWorkingTint,
                            border = BorderStroke(RexSizes.hairline, colors.statusWorking),
                        ) {
                            Text(
                                text = "Take over",
                                style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
                                color = colors.statusWorking,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                            )
                        }
                    }
                }
            }

            // Live voice warnings (input_busy / agent_blocked / turn_contaminated) or errors.
            voice.error
                ?.takeIf { it.isNotBlank() }
                ?.let { err ->
                    Box(
                        modifier =
                            Modifier.fillMaxWidth()
                                .clip(RoundedCornerShape(RexRadii.md))
                                .background(colors.statusErrorTint)
                                .border(
                                    RexSizes.hairline,
                                    colors.statusError.copy(alpha = 0.5f),
                                    RoundedCornerShape(RexRadii.md),
                                )
                                .padding(horizontal = 12.dp, vertical = 8.dp),
                    ) {
                        Text(text = err, style = RexType.fsXs, color = colors.statusError)
                    }
                }
            for (warn in voice.warnings) {
                Row(
                    modifier =
                        Modifier.fillMaxWidth()
                            .clip(RoundedCornerShape(RexRadii.md))
                            .background(colors.statusWorkingTint)
                            .padding(horizontal = 10.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        text = "${warn.code}: ${warn.message}",
                        style = RexType.fsXs,
                        color = colors.statusWorking,
                        modifier = Modifier.weight(1f),
                    )
                    Icon(
                        imageVector = RexIcons.Close,
                        contentDescription = "Dismiss warning",
                        tint = colors.statusWorking,
                        modifier = Modifier.size(18.dp).clickable { onDismissWarning(warn.code) },
                    )
                }
            }

            // Scrolling live transcript captions.
            Surface(
                shape = RoundedCornerShape(RexRadii.lg),
                color = colors.bgInput,
                border = BorderStroke(RexSizes.hairline, colors.border),
                modifier = Modifier.fillMaxWidth().heightIn(min = 110.dp, max = 200.dp),
            ) {
                if (voice.captions.isEmpty()) {
                    Box(
                        modifier = Modifier.fillMaxWidth().padding(20.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text =
                                if (voice.connected) {
                                    "Listening — live captions appear here."
                                } else {
                                    "Voice is off. Tap Talk here when ready — never auto-claims mic."
                                },
                            style = RexType.fsSm,
                            color = colors.textDim,
                        )
                    }
                } else {
                    LazyColumn(
                        state = captionsListState,
                        contentPadding = PaddingValues(12.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        items(items = voice.captions, key = { it.id }) { seg ->
                            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                Text(
                                    text =
                                        when (seg.role) {
                                            "user" -> "You"
                                            "system" -> "System"
                                            else -> "Bosun"
                                        },
                                    style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
                                    color =
                                        when (seg.role) {
                                            "user" -> colors.accent
                                            "system" -> colors.statusWorking
                                            else -> colors.statusDone
                                        },
                                )
                                Text(
                                    text = seg.text,
                                    style = RexType.fsSm,
                                    color = colors.text,
                                )
                            }
                        }
                    }
                }
            }

            // Arbitration status + PTT switch.
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                val activeText =
                    when {
                        !voice.connected && !voice.connecting -> "Standby · mic closed"
                        voice.connecting -> "Joining room bosun…"
                        voice.reconnecting -> "Reconnecting (${voice.reconnectCount})…"
                        voice.activeHere -> "Active on this phone"
                        voice.activeIdentity.isNotBlank() -> "Active on ${voice.activeIdentity}"
                        else -> "In room · nobody active"
                    }
                Text(text = activeText, style = RexType.fsXsMono, color = colors.textDim)
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text("PTT", style = RexType.fsXs, color = colors.textDim)
                    Switch(
                        checked = voice.pushToTalk,
                        onCheckedChange = onSetPtt,
                        colors =
                            SwitchDefaults.colors(
                                checkedThumbColor = colors.primaryText,
                                checkedTrackColor = colors.accent,
                                uncheckedThumbColor = colors.textDim,
                                uncheckedTrackColor = colors.bgElevated,
                            ),
                    )
                }
            }

            // Primary controls: Talk here / Hold to Talk (PTT) / Mute / Barge-in / Disconnect.
            if (voice.pushToTalk) {
                Box(
                    modifier =
                        Modifier.fillMaxWidth()
                            .height(54.dp)
                            .clip(RoundedCornerShape(RexRadii.lg))
                            .background(if (voice.pttHeld) colors.accent else colors.accentTint)
                            .border(1.dp, colors.accent, RoundedCornerShape(RexRadii.lg))
                            .pointerInput(Unit) {
                                detectTapGestures(
                                    onPress = {
                                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                        onPttHeld(true)
                                        tryAwaitRelease()
                                        haptics.performHapticFeedback(
                                            HapticFeedbackType.TextHandleMove,
                                        )
                                        onPttHeld(false)
                                    },
                                )
                            },
                    contentAlignment = Alignment.Center,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = RexIcons.Mic,
                            contentDescription = null,
                            tint = if (voice.pttHeld) colors.primaryText else colors.accent,
                        )
                        Text(
                            text =
                                if (voice.pttHeld) "Release to send turn" else "Hold to Talk (PTT)",
                            style = RexType.fsMdMedium,
                            color = if (voice.pttHeld) colors.primaryText else colors.accent,
                        )
                    }
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                if (!voice.connected && !voice.connecting) {
                    VoiceActionButton(
                        label = "Talk here",
                        icon = RexIcons.Mic,
                        fill = colors.primary,
                        fg = colors.primaryText,
                        stroke = Color.Transparent,
                        onClick = onTalkHere,
                        modifier = Modifier.weight(1.3f),
                    )
                    VoiceActionButton(
                        label = "Join muted",
                        icon = RexIcons.MicOff,
                        fill = colors.bgElevated,
                        fg = colors.textStrong,
                        stroke = colors.borderStrong,
                        onClick = onConnect,
                        modifier = Modifier.weight(1f),
                    )
                } else {
                    if (!voice.activeHere) {
                        VoiceActionButton(
                            label = "Talk here",
                            icon = RexIcons.PhoneInTalk,
                            fill = colors.primary,
                            fg = colors.primaryText,
                            stroke = Color.Transparent,
                            onClick = onTalkHere,
                            modifier = Modifier.weight(1.2f),
                        )
                    }
                    VoiceActionButton(
                        label = if (voice.userMuted) "Unmute" else "Mute",
                        icon = if (voice.userMuted) RexIcons.MicOff else RexIcons.Mic,
                        fill = if (voice.userMuted) colors.statusWorkingTint else colors.bgElevated,
                        fg = if (voice.userMuted) colors.statusWorking else colors.textStrong,
                        stroke = if (voice.userMuted) colors.statusWorking else colors.borderStrong,
                        onClick = onToggleMute,
                        modifier = Modifier.weight(1f),
                    )
                    // Barge-in cuts speaker playback ONLY — NEVER stops agent!
                    VoiceActionButton(
                        label = if (voice.speakerSilenced) "Unmute spk" else "Barge-in",
                        icon = if (voice.speakerSilenced) RexIcons.VolumeUp else RexIcons.VolumeOff,
                        fill = if (voice.speakerSilenced) colors.accentTint else colors.bgElevated,
                        fg = if (voice.speakerSilenced) colors.accent else colors.text,
                        stroke = colors.borderStrong,
                        onClick = onBargeIn,
                        modifier = Modifier.weight(1f),
                    )
                    VoiceActionButton(
                        label = "End",
                        icon = RexIcons.CallEnd,
                        fill = colors.statusErrorTint,
                        fg = colors.statusError,
                        stroke = colors.statusError.copy(alpha = 0.5f),
                        onClick = onDisconnect,
                        modifier = Modifier.weight(0.85f),
                    )
                }
            }

            HorizontalDivider(color = colors.border)

            // Completely separate guarded Stop agent (Esc) action (Invariant 10).
            Surface(
                onClick = { confirmStopAgent = true },
                shape = RoundedCornerShape(RexRadii.md),
                color = colors.bgElevated,
                border = BorderStroke(RexSizes.hairline, colors.statusError.copy(alpha = 0.40f)),
                modifier = Modifier.fillMaxWidth().height(44.dp),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Center,
                ) {
                    Icon(
                        imageVector = RexIcons.StopCircle,
                        contentDescription = null,
                        tint = colors.statusError,
                        modifier = Modifier.size(17.dp),
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text = "Stop agent (Esc)",
                        style = RexType.fsSmMedium,
                        color = colors.statusError,
                    )
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text = "· separate from speaker barge-in",
                        style = RexType.fs2xs,
                        color = colors.textDim,
                    )
                }
            }
        }
    }

    if (confirmStopAgent) {
        AlertDialog(
            onDismissRequest = { confirmStopAgent = false },
            containerColor = colors.bgPanel,
            titleContentColor = colors.textStrong,
            textContentColor = colors.text,
            title = { Text("Send Esc to stop agent?") },
            text = {
                Text(
                    "Sends a guarded Escape interrupt to the attached agent turn. " +
                        "Use Barge-in if you only want to silence spoken audio.",
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmStopAgent = false
                        onStopAgentEsc()
                    },
                ) {
                    Text("Send Esc", color = colors.statusError)
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmStopAgent = false }) {
                    Text("Cancel", color = colors.textDim)
                }
            },
        )
    }
}

@Composable
private fun VoicePlacePill(place: VoicePlace, other: String?) {
    val colors = RexThemeTokens.colors
    val color =
        when (place) {
            VoicePlace.ROOM,
            VoicePlace.PHONE -> colors.statusDone
            VoicePlace.STARTING -> colors.statusWorking
            VoicePlace.MAC -> colors.accent
            VoicePlace.OTHER -> colors.statusBlocked
            VoicePlace.OFF -> colors.textDim
        }
    val text = if (place == VoicePlace.OTHER && !other.isNullOrBlank()) other else place.wire
    Box(
        modifier =
            Modifier.clip(RoundedCornerShape(RexRadii.pill))
                .background(color.copy(alpha = 0.14f))
                .border(
                    RexSizes.hairline,
                    color.copy(alpha = 0.45f),
                    RoundedCornerShape(RexRadii.pill),
                )
                .padding(horizontal = 8.dp, vertical = 3.dp),
    ) {
        Text(text = text, style = RexType.fs2xsMono, color = color)
    }
}

@Composable
private fun AudioRouteBadge(route: AudioRouteKind) {
    val colors = RexThemeTokens.colors
    val icon =
        when (route) {
            AudioRouteKind.BLUETOOTH -> RexIcons.BluetoothAudio
            AudioRouteKind.WIRED -> RexIcons.Headphones
            AudioRouteKind.SPEAKER -> RexIcons.VolumeUp
            AudioRouteKind.EARPIECE -> RexIcons.PhoneInTalk
            AudioRouteKind.NONE -> RexIcons.VolumeOff
        }
    Row(
        modifier =
            Modifier.clip(RoundedCornerShape(RexRadii.pill))
                .background(colors.bgElevated)
                .border(RexSizes.hairline, colors.border, RoundedCornerShape(RexRadii.pill))
                .padding(horizontal = 8.dp, vertical = 3.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Icon(
            icon,
            contentDescription = null,
            tint = colors.textDim,
            modifier = Modifier.size(13.dp),
        )
        Text(text = route.label, style = RexType.fs2xs, color = colors.textDim)
    }
}

@Composable
private fun VoiceActionButton(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    fill: Color,
    fg: Color,
    stroke: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.md),
        color = fill,
        border = if (stroke != Color.Transparent) BorderStroke(RexSizes.hairline, stroke) else null,
        modifier = modifier.height(48.dp),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.Center,
        ) {
            Icon(icon, contentDescription = null, tint = fg, modifier = Modifier.size(17.dp))
            Spacer(Modifier.width(5.dp))
            Text(
                text = label,
                style = RexType.fsXs.copy(fontWeight = FontWeight.SemiBold),
                color = fg,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
