package dev.nathan.rex.ui.share

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.BlockSummary
import dev.nathan.rex.state.SharedPayload
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.AgentMarkBadge
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.StatusDot

/**
 * Something arrived from another app's share sheet: pick the session whose message box gets it.
 * Nothing is sent; the text lands in the draft and files upload as attachments.
 */
@Composable
fun SharePickerScreen(
    payload: SharedPayload,
    blocks: List<BlockSummary>,
    onPick: (blockId: String) -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors

    Column(
        modifier =
            modifier
                .fillMaxSize()
                .background(colors.bg)
                .statusBarsPadding()
                .navigationBarsPadding()
    ) {
        Row(
            modifier =
                Modifier.fillMaxWidth().height(RexSizes.headerHeight).padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            IconButton(onClick = onCancel, modifier = Modifier.size(RexSizes.touchTargetMin)) {
                Icon(
                    imageVector = RexIcons.Close,
                    contentDescription = "Cancel share",
                    tint = colors.textStrong,
                )
            }
            Text("Share to a session", style = RexType.fsXl, color = colors.textStrong)
        }

        Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            item(key = "share_payload") { PayloadCard(payload) }

            if (blocks.isEmpty()) {
                item(key = "share_empty") {
                    Text(
                        text = "No sessions yet. They show here once Rex reaches the bridge.",
                        style = RexType.fsSm,
                        color = colors.textDim,
                        modifier = Modifier.padding(RexSpacing.s3),
                    )
                }
            }

            items(blocks, key = { it.blockId }) { block ->
                SessionRow(block = block, onClick = { onPick(block.blockId) })
            }
        }
    }
}

@Composable
private fun PayloadCard(payload: SharedPayload) {
    val colors = RexThemeTokens.colors

    Surface(
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgElevated,
        border = BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Text(
                text = "Goes into the message box, unsent",
                style = RexType.fsXs,
                color = colors.textDim,
            )

            if (payload.text.isNotEmpty()) {
                Text(
                    text = payload.text,
                    style = RexType.fsSm,
                    color = colors.textStrong,
                    maxLines = 4,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            if (payload.uris.isNotEmpty()) {
                val files = if (payload.uris.size == 1) "1 file" else "${payload.uris.size} files"

                Text(text = "$files to upload", style = RexType.fsSm, color = colors.textStrong)
            }
        }
    }
}

@Composable
private fun SessionRow(block: BlockSummary, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors

    val where =
        listOf(block.sessionLabel, block.windowLabel)
            .filter { it.isNotBlank() }
            .distinct()
            .joinToString(" › ")

    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.fillMaxWidth().defaultMinSize(minHeight = RexSizes.touchTargetMin),
    ) {
        Row(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            AgentMarkBadge(agent = block.agent)

            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = block.title.ifBlank { block.windowLabel },
                        style = RexType.fsMdMedium,
                        color = colors.textStrong,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    StatusDot(state = block.state, size = 7.dp)
                }

                Text(
                    text = where,
                    style = RexType.fsXs,
                    color = colors.textDim,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
