package dev.nathan.rex.ui.detail

import android.net.Uri
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.RexIcons

/**
 * The Terminal tab's dock while the keyboard types straight into the terminal. There is no text
 * box: the terminal above is where the typing shows. What is left is the way to raise the keyboard,
 * and the things a message box used to carry: files, dictation, and the way back to it.
 */
@Composable
internal fun TerminalTypeDock(
    blockId: String,
    keyboard: TerminalKeyboardController,
    keyboardUp: Boolean,
    suggestions: Boolean,
    isDictating: Boolean,
    dictationPartial: String,
    heldModifiers: String?,
    onBytes: (blockId: String, bytes: String) -> Unit,
    onPaste: (blockId: String, text: String) -> Unit,
    onKeyboardUpChanged: (Boolean) -> Unit,
    onToggleSuggestions: () -> Unit,
    onUseMessageBox: () -> Unit,
    onHoldDictateStart: () -> Unit,
    onHoldDictateStop: () -> Unit,
    attachmentSlot: @Composable () -> Unit,
    /** Null hides the paperclip (no `block-files` support, or the pane takes no input). */
    onAttachFiles: ((List<Uri>) -> Unit)?,
) {
    val colors = RexThemeTokens.colors
    val haptics = LocalHapticFeedback.current

    Column(
        modifier =
            Modifier.fillMaxWidth()
                .background(colors.bgPanel)
                .border(RexSizes.hairline, colors.border),
    ) {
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
                    text =
                        dictationPartial.ifBlank { "Dictating: typed into the terminal, unsent…" },
                    style = RexType.fsXs,
                    color = colors.textStrong,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        attachmentSlot()

        // The keyboard's own view: it draws nothing, but a view with no size cannot take focus,
        // so it sits where no sibling can squeeze it.
        TerminalKeyboardHost(
            blockId = blockId,
            controller = keyboard,
            suggestions = suggestions,
            onBytes = onBytes,
            onPaste = onPaste,
            onActiveChanged = onKeyboardUpChanged,
        )

        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            if (onAttachFiles != null) {
                AttachFileButton(onAttach = onAttachFiles)
            }

            val status =
                when {
                    heldModifiers != null -> "$heldModifiers held · type a key…"
                    keyboardUp -> "Typing in terminal"
                    else -> "Tap to type"
                }

            Surface(
                onClick = { if (keyboardUp) keyboard.hide() else keyboard.show() },
                shape = RoundedCornerShape(RexRadii.lg),
                color = colors.bgInput,
                border =
                    androidx.compose.foundation.BorderStroke(
                        RexSizes.hairline,
                        if (keyboardUp || heldModifiers != null) colors.accent
                        else colors.borderStrong,
                    ),
                modifier =
                    Modifier.weight(1f)
                        .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                        .semantics { contentDescription = status },
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(
                        imageVector = RexIcons.Keyboard,
                        contentDescription = null,
                        tint = if (keyboardUp) colors.accent else colors.textDim,
                        modifier = Modifier.size(18.dp),
                    )

                    Text(
                        text = status,
                        style = RexType.fsSm,
                        color = if (keyboardUp) colors.textStrong else colors.textDim,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            // Words (suggestions, glide, voice) for talking to an agent; keys for shell commands.
            DockTextChip(
                text = if (suggestions) "words" else "keys",
                label =
                    if (suggestions) {
                        "Keyboard suggests words. Tap for plain keys."
                    } else {
                        "Keyboard sends plain keys. Tap for word suggestions."
                    },
                onClick = onToggleSuggestions,
            )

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
                        .semantics { contentDescription = "Hold to dictate into the terminal" }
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

            DockTextChip(
                text = "box",
                label = "Use the message box instead of typing into the terminal",
                onClick = onUseMessageBox,
            )
        }
    }
}

/** A round dock button the size of the mic. */
@Composable
internal fun DockIconButton(icon: ImageVector, label: String, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors

    Surface(
        onClick = onClick,
        shape = CircleShape,
        color = colors.bgElevated,
        border = androidx.compose.foundation.BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.size(RexSizes.touchTargetMin),
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = icon,
                contentDescription = label,
                tint = colors.text,
                modifier = Modifier.size(18.dp),
            )
        }
    }
}

/** A small labelled switch in the dock; [label] is what a screen reader says. */
@Composable
internal fun DockTextChip(text: String, label: String, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors

    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.pill),
        color = colors.bgElevated,
        border = androidx.compose.foundation.BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.semantics { contentDescription = label },
    ) {
        Text(
            text = text,
            style = RexType.fs2xsMono,
            color = colors.text,
            modifier = Modifier.padding(horizontal = 9.dp, vertical = 6.dp),
        )
    }
}
