package dev.nathan.rex.ui.search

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
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.nathan.rex.model.DetailTab
import dev.nathan.rex.model.RosterSearchHit
import dev.nathan.rex.model.SearchScope
import dev.nathan.rex.model.TranscriptSearchHit
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.ui.components.AgentMarkBadge
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.ui.components.StatusDot

@Composable
fun SearchScreen(
    uiState: RexUiState,
    onBack: () -> Unit,
    onQueryChange: (String) -> Unit,
    onScopeChange: (SearchScope) -> Unit,
    onOpenBlock: (String, DetailTab?) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    val focusRequester = remember { FocusRequester() }

    LaunchedEffect(Unit) {
        runCatching { focusRequester.requestFocus() }
    }

    Column(
        modifier =
            modifier
                .fillMaxSize()
                .background(colors.bg)
                .statusBarsPadding()
                .navigationBarsPadding()
                .imePadding(),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().height(56.dp).padding(horizontal = RexSpacing.s2),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            IconButton(
                onClick = onBack,
                modifier = Modifier.size(RexSizes.touchTargetMin),
            ) {
                Icon(
                    imageVector = RexIcons.ArrowBack,
                    contentDescription = "Back",
                    tint = colors.textStrong,
                )
            }

            Row(
                modifier =
                    Modifier.weight(1f)
                        .height(42.dp)
                        .clip(RoundedCornerShape(RexRadii.md))
                        .background(colors.bgInput)
                        .border(
                            RexSizes.hairline,
                            colors.borderStrong,
                            RoundedCornerShape(RexRadii.md),
                        )
                        .padding(horizontal = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                    if (uiState.searchQuery.isEmpty()) {
                        Text(
                            text = "Search panes, branches, ports, transcripts…",
                            style = RexType.fsInput,
                            color = colors.textDim,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    BasicTextField(
                        value = uiState.searchQuery,
                        onValueChange = onQueryChange,
                        textStyle = RexType.fsInput.copy(color = colors.textStrong),
                        cursorBrush = SolidColor(colors.accent),
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth().focusRequester(focusRequester),
                    )
                }
                if (uiState.searchQuery.isNotEmpty()) {
                    Icon(
                        imageVector = RexIcons.Close,
                        contentDescription = "Clear search",
                        tint = colors.textDim,
                        modifier =
                            Modifier.size(28.dp).clickable { onQueryChange("") }.padding(4.dp),
                    )
                }
            }
        }

        Row(
            modifier =
                Modifier.fillMaxWidth()
                    .padding(horizontal = RexSpacing.s4, vertical = RexSpacing.s1),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
        ) {
            val scopeOptions =
                if (uiState.supportsTranscriptSearch) {
                    listOf(
                        SearchScope.ALL to "All",
                        SearchScope.ROSTER to "Sessions",
                        SearchScope.TRANSCRIPTS to "Transcripts",
                    )
                } else {
                    listOf(SearchScope.ROSTER to "Sessions")
                }
            SegmentedPill(
                items = scopeOptions,
                selected =
                    if (uiState.supportsTranscriptSearch) uiState.searchScope
                    else SearchScope.ROSTER,
                onSelect = onScopeChange,
                compact = true,
                modifier = Modifier.weight(1f),
            )
            if (uiState.searchElapsedMs > 0L && uiState.searchQuery.isNotBlank()) {
                Text(
                    text =
                        buildString {
                            append("${uiState.searchElapsedMs}ms")
                            if (uiState.searchCapped) append(" · capped")
                        },
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                )
            }
        }

        if (uiState.isSearching) {
            LinearProgressIndicator(
                modifier = Modifier.fillMaxWidth().height(2.dp),
                color = colors.accent,
                trackColor = colors.border,
            )
        } else {
            Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))
        }

        if (uiState.searchQuery.isBlank()) {
            Column(
                modifier = Modifier.fillMaxWidth().padding(28.dp),
                verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                Text(
                    "Quick filter suggestions",
                    style = RexType.fsSmMedium,
                    color = colors.textStrong,
                )
                Text(
                    text =
                        "Try searching for a branch name, port (`3000`, `7460`), error symbol (`VtGrid`), or transcript phrase (`watchdog`, `idempotency`).",
                    style = RexType.fsMd,
                    color = colors.textDim,
                )
            }
        } else if (
            !uiState.isSearching && uiState.rosterHits.isEmpty() && uiState.transcriptHits.isEmpty()
        ) {
            Box(
                modifier = Modifier.fillMaxWidth().padding(40.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = "No matches for “${uiState.searchQuery}”",
                    style = RexType.fsMd,
                    color = colors.textDim,
                )
            }
        } else {
            LazyColumn(
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(RexSpacing.s4),
                verticalArrangement = Arrangement.spacedBy(RexSpacing.s2),
            ) {
                if (uiState.rosterHits.isNotEmpty()) {
                    item(key = "hdr_roster") {
                        Text(
                            text = "SESSIONS (${uiState.rosterHits.size})",
                            style = RexType.fs2xs,
                            color = colors.textDim,
                            modifier = Modifier.padding(bottom = 2.dp),
                        )
                    }
                    items(items = uiState.rosterHits, key = { "r:${it.blockId}" }) { hit ->
                        RosterHitRow(
                            hit = hit,
                            query = uiState.searchQuery,
                            onClick = { onOpenBlock(hit.blockId, null) },
                        )
                    }
                }

                if (uiState.transcriptHits.isNotEmpty()) {
                    item(key = "hdr_transcripts") {
                        Spacer(Modifier.height(RexSpacing.s2))
                        Text(
                            text = "TRANSCRIPTS (${uiState.transcriptHits.size})",
                            style = RexType.fs2xs,
                            color = colors.textDim,
                            modifier = Modifier.padding(bottom = 2.dp),
                        )
                    }
                    items(
                        items = uiState.transcriptHits,
                        key = { "t:${it.blockId}:${it.turnId}:${it.matchStart}" },
                    ) { hit ->
                        TranscriptHitRow(
                            hit = hit,
                            onClick = { onOpenBlock(hit.blockId, DetailTab.STREAM) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun RosterHitRow(
    hit: RosterSearchHit,
    query: String,
    onClick: () -> Unit,
) {
    val colors = RexThemeTokens.colors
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
            AgentMarkBadge(agent = hit.agent)
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = hit.title,
                        style = RexType.fsMdMedium,
                        color = colors.textStrong,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    StatusDot(state = hit.state, size = 7.dp)
                }
                Text(
                    text =
                        highlightSubstring(
                            hit.snippet,
                            query,
                            colors.termFindCurrent,
                            colors.termFind,
                        ),
                    style = RexType.fsXs,
                    color = colors.textDim,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Box(
                modifier =
                    Modifier.clip(RoundedCornerShape(RexRadii.pill))
                        .background(colors.bgElevated)
                        .padding(horizontal = 7.dp, vertical = 2.dp),
            ) {
                Text(text = hit.matchField, style = RexType.fs2xsMono, color = colors.textDim)
            }
        }
    }
}

@Composable
private fun TranscriptHitRow(
    hit: TranscriptSearchHit,
    onClick: () -> Unit,
) {
    val colors = RexThemeTokens.colors
    val highlighted =
        remember(hit.snippet, hit.matchStart, hit.matchLength, colors.themeId) {
            val start = hit.matchStart.coerceIn(0, hit.snippet.length)
            val end = (start + hit.matchLength).coerceIn(start, hit.snippet.length)
            buildAnnotatedString {
                append(hit.snippet)
                if (end > start) {
                    addStyle(
                        SpanStyle(
                            color = colors.textStrong,
                            background = colors.termFind,
                            fontWeight = FontWeight.SemiBold,
                        ),
                        start,
                        end,
                    )
                }
            }
        }

    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s3),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                AgentMarkBadge(agent = hit.agent, size = 20.dp)
                Text(
                    text = hit.title,
                    style = RexType.fsSmMedium,
                    color = colors.textStrong,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Text(text = hit.role, style = RexType.fs2xsMono, color = colors.textDim)
            }
            Text(
                text = highlighted,
                style = RexType.fsSm,
                color = colors.text,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

private fun highlightSubstring(
    text: String,
    query: String,
    highlightFg: androidx.compose.ui.graphics.Color,
    highlightBg: androidx.compose.ui.graphics.Color,
) = buildAnnotatedString {
    append(text)
    val q = query.trim()
    if (q.isEmpty()) return@buildAnnotatedString
    val idx = text.lowercase().indexOf(q.lowercase())
    if (idx >= 0) {
        addStyle(
            SpanStyle(
                color = highlightFg,
                background = highlightBg,
                fontWeight = FontWeight.SemiBold,
            ),
            idx,
            (idx + q.length).coerceAtMost(text.length),
        )
    }
}
