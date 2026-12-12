package dev.nathan.rex.ui.detail

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.nathan.rex.state.AttachmentPhase
import dev.nathan.rex.state.AttachmentTarget
import dev.nathan.rex.state.ComposerAttachment
import dev.nathan.rex.state.ComposerAttachments
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.transport.formatBytes
import dev.nathan.rex.ui.components.RexIcons
import kotlinx.coroutines.flow.StateFlow

private val AttachButtonSize = 48.dp
private val ChipHeight = 40.dp
private val ChipNameMaxWidth = 168.dp
private val ChipActionSize = 36.dp

/**
 * Leading composer paperclip: a two-item menu over the system photo picker and the document picker.
 * Neither needs a storage permission; the picker grants read access per URI.
 */
@Composable
fun AttachFileButton(
    onAttach: (List<Uri>) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    var menuOpen by remember { mutableStateOf(false) }

    val photoPicker =
        rememberLauncherForActivityResult(
            ActivityResultContracts.PickMultipleVisualMedia(ComposerAttachments.MAX_PHOTO_PICKS),
        ) { uris ->
            onAttach(uris)
        }
    val filePicker =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
            onAttach(uris)
        }

    Box(modifier = modifier) {
        IconButton(
            onClick = { menuOpen = true },
            modifier = Modifier.size(AttachButtonSize),
        ) {
            Icon(
                imageVector = RexIcons.AttachFile,
                contentDescription = "Attach file",
                tint = colors.text,
                modifier = Modifier.size(21.dp),
            )
        }

        DropdownMenu(
            expanded = menuOpen,
            onDismissRequest = { menuOpen = false },
            containerColor = colors.bgElevated,
        ) {
            DropdownMenuItem(
                text = { Text("Photos", style = RexType.fsSm, color = colors.textStrong) },
                onClick = {
                    menuOpen = false
                    val request =
                        PickVisualMediaRequest(
                            ActivityResultContracts.PickVisualMedia.ImageAndVideo,
                        )
                    photoPicker.launch(request)
                },
            )
            DropdownMenuItem(
                text = { Text("Files", style = RexType.fsSm, color = colors.textStrong) },
                onClick = {
                    menuOpen = false
                    filePicker.launch(arrayOf("*/*"))
                },
            )
        }
    }
}

/**
 * Chips for [blockId]'s uploads. Collects the flow itself so per-chunk progress recomposes this row
 * only, not the detail screen around it.
 */
@Composable
fun AttachmentChipRow(
    attachmentsFlow: StateFlow<Map<String, List<ComposerAttachment>>>,
    blockId: String,
    onRetry: (String) -> Unit,
    onRemove: (String) -> Unit,
) {
    val byBlock by attachmentsFlow.collectAsStateWithLifecycle()
    val attachments = byBlock[blockId].orEmpty()
    if (attachments.isEmpty()) {
        return
    }

    Row(
        modifier =
            Modifier.fillMaxWidth()
                .horizontalScroll(rememberScrollState())
                .padding(start = 10.dp, end = 10.dp, top = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        attachments.forEach { chip ->
            AttachmentChip(
                chip = chip,
                onRetry = { onRetry(chip.id) },
                onRemove = { onRemove(chip.id) },
            )
        }
    }
}

@Composable
private fun AttachmentChip(
    chip: ComposerAttachment,
    onRetry: () -> Unit,
    onRemove: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val failed = chip.phase == AttachmentPhase.FAILED
    val borderColor = if (failed) colors.statusError.copy(alpha = 0.6f) else colors.border

    Surface(
        shape = RoundedCornerShape(RexRadii.md),
        color = if (failed) colors.statusErrorTint else colors.bgElevated,
        border = BorderStroke(RexSizes.hairline, borderColor),
        modifier = Modifier.height(ChipHeight),
    ) {
        Row(
            modifier = Modifier.padding(start = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            ChipStatusGlyph(chip)

            Column(modifier = Modifier.widthIn(max = ChipNameMaxWidth)) {
                Text(
                    text = chip.displayName,
                    style = RexType.fs2xs.copy(fontWeight = FontWeight.SemiBold),
                    color = colors.textStrong,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = chipSubtitle(chip),
                    style = RexType.fs2xs,
                    color = if (failed) colors.statusError else colors.textDim,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            Row(verticalAlignment = Alignment.CenterVertically) {
                if (failed && chip.retryable) {
                    ChipAction(
                        label = "Retry upload of ${chip.displayName}",
                        tint = colors.accent,
                        onClick = onRetry,
                    ) {
                        Icon(
                            imageVector = RexIcons.Refresh,
                            contentDescription = null,
                            modifier = Modifier.size(17.dp),
                        )
                    }
                }
                ChipAction(
                    label = removeLabel(chip),
                    tint = colors.textDim,
                    onClick = onRemove,
                ) {
                    Icon(
                        imageVector = RexIcons.Close,
                        contentDescription = null,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun ChipStatusGlyph(chip: ComposerAttachment) {
    val colors = RexThemeTokens.colors
    val glyphModifier = Modifier.size(16.dp)

    when (chip.phase) {
        AttachmentPhase.QUEUED -> {
            CircularProgressIndicator(
                progress = { 0f },
                modifier = glyphModifier,
                color = colors.accent,
                trackColor = colors.border,
                strokeWidth = 2.dp,
            )
        }

        AttachmentPhase.UPLOADING -> {
            val progress = chip.progress
            if (progress != null) {
                CircularProgressIndicator(
                    progress = { progress },
                    modifier = glyphModifier,
                    color = colors.accent,
                    trackColor = colors.border,
                    strokeWidth = 2.dp,
                )
            } else {
                CircularProgressIndicator(
                    modifier = glyphModifier,
                    color = colors.accent,
                    trackColor = colors.border,
                    strokeWidth = 2.dp,
                )
            }
        }

        AttachmentPhase.DONE -> {
            Icon(
                imageVector = RexIcons.Check,
                contentDescription = "Uploaded",
                tint = colors.statusDone,
                modifier = glyphModifier,
            )
        }

        AttachmentPhase.FAILED -> {
            Icon(
                imageVector = RexIcons.WarningAmber,
                contentDescription = "Upload failed",
                tint = colors.statusError,
                modifier = glyphModifier,
            )
        }
    }
}

@Composable
private fun ChipAction(
    label: String,
    tint: Color,
    onClick: () -> Unit,
    icon: @Composable () -> Unit,
) {
    IconButton(
        onClick = onClick,
        colors = IconButtonDefaults.iconButtonColors(contentColor = tint),
        modifier = Modifier.size(ChipActionSize).semantics { contentDescription = label },
    ) {
        icon()
    }
}

private fun chipSubtitle(chip: ComposerAttachment): String =
    when (chip.phase) {
        AttachmentPhase.QUEUED -> "Waiting…"
        AttachmentPhase.UPLOADING -> uploadingSubtitle(chip)
        AttachmentPhase.DONE ->
            when (chip.target) {
                AttachmentTarget.DRAFT -> "Added to message"
                AttachmentTarget.TERMINAL -> "Typed into the terminal"
            }
        AttachmentPhase.FAILED -> chip.error ?: "Upload failed"
    }

private fun uploadingSubtitle(chip: ComposerAttachment): String {
    val progress = chip.progress ?: return "${formatBytes(chip.bytesSent)} sent"
    val percent = (progress * 100f).toInt()
    return "$percent% of ${formatBytes(chip.sizeBytes ?: 0L)}"
}

private fun removeLabel(chip: ComposerAttachment): String =
    if (chip.isActive) "Cancel upload of ${chip.displayName}" else "Remove ${chip.displayName}"
