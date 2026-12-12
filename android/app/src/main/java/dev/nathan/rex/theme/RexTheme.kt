package dev.nathan.rex.theme

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.nathan.rex.model.AgentKind
import dev.nathan.rex.model.BlockState
import dev.nathan.rex.model.ThemeId

@Immutable
data class RexColors(
    val themeId: ThemeId,
    val isDark: Boolean,
    val bg: Color,
    val bgPanel: Color,
    val bgElevated: Color,
    val bgHover: Color,
    val bgInput: Color,
    val border: Color,
    val borderStrong: Color,
    val text: Color,
    val textDim: Color,
    val textStrong: Color,
    val accent: Color,
    val accentTint: Color,
    val primary: Color,
    val primaryText: Color,
    val statusIdle: Color,
    val statusWorking: Color,
    val statusWorkingTint: Color,
    val statusBlocked: Color,
    val statusBlockedTint: Color,
    val statusError: Color,
    val statusErrorTint: Color,
    val statusDone: Color,
    val statusDoneTint: Color,
    val scrim: Color,
    val termBg: Color,
    val termFg: Color,
    val termCursor: Color,
    val termSelection: Color,
    val termFind: Color,
    val termFindCurrent: Color,
    val agentClaude: Color,
    val agentClaudeTint: Color,
    val agentCodex: Color,
    val agentCodexTint: Color,
    val agentAgy: Color,
    val agentAgyTint: Color,
    val agentShell: Color,
    val agentShellTint: Color,
    val ansi16: List<Color>,
) {
    fun statusColor(state: BlockState): Color =
        when (state) {
            BlockState.BLOCKED -> statusBlocked
            BlockState.ERROR -> statusError
            BlockState.WORKING -> statusWorking
            BlockState.DONE -> statusDone
            BlockState.IDLE -> statusIdle
        }

    fun statusTint(state: BlockState): Color =
        when (state) {
            BlockState.BLOCKED -> statusBlockedTint
            BlockState.ERROR -> statusErrorTint
            BlockState.WORKING -> statusWorkingTint
            BlockState.DONE -> statusDoneTint
            BlockState.IDLE -> bgElevated
        }

    fun agentColor(agent: AgentKind): Color =
        when (agent) {
            AgentKind.CLAUDE -> agentClaude
            AgentKind.CODEX -> agentCodex
            AgentKind.AGY -> agentAgy
            AgentKind.SHELL -> agentShell
        }

    fun agentTint(agent: AgentKind): Color =
        when (agent) {
            AgentKind.CLAUDE -> agentClaudeTint
            AgentKind.CODEX -> agentCodexTint
            AgentKind.AGY -> agentAgyTint
            AgentKind.SHELL -> agentShellTint
        }
}

private val CharcoalAnsi16 =
    listOf(
        Color(0xFF1F1F23), // 0 Black
        Color(0xFFE5534B), // 1 Red
        Color(0xFF9BBF7F), // 2 Green
        Color(0xFFD6B25E), // 3 Yellow
        Color(0xFF5B9DFF), // 4 Blue
        Color(0xFFB89BF2), // 5 Magenta
        Color(0xFF63C5CE), // 6 Cyan
        Color(0xFFD4D4D8), // 7 White
        Color(0xFF6A6A75), // 8 Bright Black
        Color(0xFFF0857A), // 9 Bright Red
        Color(0xFFB2D497), // 10 Bright Green
        Color(0xFFE6C87A), // 11 Bright Yellow
        Color(0xFF85B7FF), // 12 Bright Blue
        Color(0xFFCEB8F8), // 13 Bright Magenta
        Color(0xFF89DCE3), // 14 Bright Cyan
        Color(0xFFF4F4F5), // 15 Bright White
    )

private val TokyoNightAnsi16 =
    listOf(
        Color(0xFF15161E), // 0 Black
        Color(0xFFF7768E), // 1 Red
        Color(0xFF9ECE6A), // 2 Green
        Color(0xFFE0AF68), // 3 Yellow
        Color(0xFF7AA2F7), // 4 Blue
        Color(0xFFBB9AF7), // 5 Magenta
        Color(0xFF7DCFFF), // 6 Cyan
        Color(0xFFA9B1D6), // 7 White
        Color(0xFF565F89), // 8 Bright Black
        Color(0xFFFF899D), // 9 Bright Red
        Color(0xFFB9F27C), // 10 Bright Green
        Color(0xFFF2C97D), // 11 Bright Yellow
        Color(0xFF8DB0FF), // 12 Bright Blue
        Color(0xFFCAAEFB), // 13 Bright Magenta
        Color(0xFFA4DAFF), // 14 Bright Cyan
        Color(0xFFE2E8FF), // 15 Bright White
    )

private val LightAnsi16 =
    listOf(
        Color(0xFF242424), // 0 Black
        Color(0xFFB3261E), // 1 Red
        Color(0xFF22743A), // 2 Green
        Color(0xFF8A5300), // 3 Yellow
        Color(0xFF0B6E8A), // 4 Blue
        Color(0xFF6F42C1), // 5 Magenta
        Color(0xFF0F6F74), // 6 Cyan
        Color(0xFF5F5B56), // 7 White
        Color(0xFF4E4B47), // 8 Bright Black
        Color(0xFFC92D24), // 9 Bright Red
        Color(0xFF277D3F), // 10 Bright Green
        Color(0xFF9F6100), // 11 Bright Yellow
        Color(0xFF1A7391), // 12 Bright Blue
        Color(0xFF7F52D1), // 13 Bright Magenta
        Color(0xFF13767E), // 14 Bright Cyan
        Color(0xFF111111), // 15 Bright White
    )

val CharcoalColors =
    RexColors(
        themeId = ThemeId.CHARCOAL,
        isDark = true,
        bg = Color(0xFF0F0F11),
        bgPanel = Color(0xFF17171A),
        bgElevated = Color(0xFF1F1F23),
        bgHover = Color(0xFF29292E),
        bgInput = Color(0xFF141416),
        border = Color(0xFF29292E),
        borderStrong = Color(0xFF3A3A41),
        text = Color(0xFFD4D4D8),
        textDim = Color(0xFF93939C),
        textStrong = Color(0xFFF4F4F5),
        accent = Color(0xFF5B9DFF),
        accentTint = Color(0xFF5B9DFF).copy(alpha = 0.14f),
        primary = Color(0xFF4A8DF0),
        primaryText = Color(0xFF071222),
        statusIdle = Color(0xFF6A6A75),
        statusWorking = Color(0xFFD6B25E),
        statusWorkingTint = Color(0xFFD6B25E).copy(alpha = 0.14f),
        statusBlocked = Color(0xFFF0857A),
        statusBlockedTint = Color(0xFFF0857A).copy(alpha = 0.14f),
        statusError = Color(0xFFE5534B),
        statusErrorTint = Color(0xFFE5534B).copy(alpha = 0.16f),
        statusDone = Color(0xFF9BBF7F),
        statusDoneTint = Color(0xFF9BBF7F).copy(alpha = 0.14f),
        scrim = Color(0xFF000000).copy(alpha = 0.60f),
        termBg = Color(0xFF17171A),
        termFg = Color(0xFFD4D4D8),
        termCursor = Color(0xFFD4D4D8),
        termSelection = Color(0xFF3A3A41),
        termFind = Color(0xFF5C4C1C),
        termFindCurrent = Color(0xFFD6B25E),
        agentClaude = Color(0xFFD9926F),
        agentClaudeTint = Color(0xFFD9926F).copy(alpha = 0.16f),
        agentCodex = Color(0xFFC8C8D0),
        agentCodexTint = Color(0xFFC8C8D0).copy(alpha = 0.13f),
        agentAgy = Color(0xFFA894E6),
        agentAgyTint = Color(0xFFA894E6).copy(alpha = 0.15f),
        agentShell = Color(0xFF7E8291),
        agentShellTint = Color(0xFF7E8291).copy(alpha = 0.14f),
        ansi16 = CharcoalAnsi16,
    )

val OledColors =
    RexColors(
        themeId = ThemeId.OLED,
        isDark = true,
        bg = Color(0xFF000000),
        bgPanel = Color(0xFF000000),
        bgElevated = Color(0xFF0A0A0C),
        bgHover = Color(0xFF161619),
        bgInput = Color(0xFF050507),
        border = Color(0xFF242736),
        borderStrong = Color(0xFF4A5172),
        text = Color(0xFFD8DDF2),
        textDim = Color(0xFF9BA3C7),
        textStrong = Color(0xFFF4F6FF),
        accent = Color(0xFF7AA2F7),
        accentTint = Color(0xFF7AA2F7).copy(alpha = 0.14f),
        primary = Color(0xFF7AA2F7),
        primaryText = Color(0xFF070B14),
        statusIdle = Color(0xFF697196),
        statusWorking = Color(0xFFE0AF68),
        statusWorkingTint = Color(0xFFE0AF68).copy(alpha = 0.14f),
        statusBlocked = Color(0xFFFC7A92),
        statusBlockedTint = Color(0xFFFC7A92).copy(alpha = 0.14f),
        statusError = Color(0xFFF7596E),
        statusErrorTint = Color(0xFFF7596E).copy(alpha = 0.16f),
        statusDone = Color(0xFF9ECE6A),
        statusDoneTint = Color(0xFF9ECE6A).copy(alpha = 0.14f),
        scrim = Color(0xFF000000).copy(alpha = 0.72f),
        termBg = Color(0xFF000000),
        termFg = Color(0xFFD8DDF2),
        termCursor = Color(0xFFC0CAF5),
        termSelection = Color(0xFF2D3650),
        termFind = Color(0xFF5C4C1C),
        termFindCurrent = Color(0xFFE0AF68),
        agentClaude = Color(0xFFD9926F),
        agentClaudeTint = Color(0xFFD9926F).copy(alpha = 0.16f),
        agentCodex = Color(0xFFC8C8D0),
        agentCodexTint = Color(0xFFC8C8D0).copy(alpha = 0.13f),
        agentAgy = Color(0xFFA894E6),
        agentAgyTint = Color(0xFFA894E6).copy(alpha = 0.15f),
        agentShell = Color(0xFF7E8291),
        agentShellTint = Color(0xFF7E8291).copy(alpha = 0.14f),
        ansi16 = CharcoalAnsi16,
    )

val TokyoNightColors =
    RexColors(
        themeId = ThemeId.TOKYO_NIGHT,
        isDark = true,
        bg = Color(0xFF1A1B26),
        bgPanel = Color(0xFF1A1B26),
        bgElevated = Color(0xFF24283B),
        bgHover = Color(0xFF292E42),
        bgInput = Color(0xFF161722),
        border = Color(0xFF414868),
        borderStrong = Color(0xFF565F89),
        text = Color(0xFFC0CAF5),
        textDim = Color(0xFFA9B1D6),
        textStrong = Color(0xFFE2E8FF),
        accent = Color(0xFF7AA2F7),
        accentTint = Color(0xFF7AA2F7).copy(alpha = 0.13f),
        primary = Color(0xFF7AA2F7),
        primaryText = Color(0xFF1A1B26),
        statusIdle = Color(0xFF697196),
        statusWorking = Color(0xFFE0AF68),
        statusWorkingTint = Color(0xFFE0AF68).copy(alpha = 0.14f),
        statusBlocked = Color(0xFFFC7A92),
        statusBlockedTint = Color(0xFFFC7A92).copy(alpha = 0.14f),
        statusError = Color(0xFFF7768E),
        statusErrorTint = Color(0xFFF7768E).copy(alpha = 0.16f),
        statusDone = Color(0xFF9ECE6A),
        statusDoneTint = Color(0xFF9ECE6A).copy(alpha = 0.14f),
        scrim = Color(0xFF1A1B26).copy(alpha = 0.55f),
        termBg = Color(0xFF1A1B26),
        termFg = Color(0xFFC0CAF5),
        termCursor = Color(0xFFC0CAF5),
        termSelection = Color(0xFF2D3650),
        termFind = Color(0xFF4E4420),
        termFindCurrent = Color(0xFFE0AF68),
        agentClaude = Color(0xFFD9926F),
        agentClaudeTint = Color(0xFFD9926F).copy(alpha = 0.16f),
        agentCodex = Color(0xFFC8C8D0),
        agentCodexTint = Color(0xFFC8C8D0).copy(alpha = 0.13f),
        agentAgy = Color(0xFFA894E6),
        agentAgyTint = Color(0xFFA894E6).copy(alpha = 0.15f),
        agentShell = Color(0xFF7E8291),
        agentShellTint = Color(0xFF7E8291).copy(alpha = 0.14f),
        ansi16 = TokyoNightAnsi16,
    )

val LightColors =
    RexColors(
        themeId = ThemeId.LIGHT,
        isDark = false,
        bg = Color(0xFFF2F2F0),
        bgPanel = Color(0xFFFAFAF9),
        bgElevated = Color(0xFFEFEFED),
        bgHover = Color(0xFFE6E6E3),
        bgInput = Color(0xFFFFFFFF),
        border = Color(0xFFDCDCD8),
        borderStrong = Color(0xFFC4C4BF),
        text = Color(0xFF242424),
        textDim = Color(0xFF5F5B56),
        textStrong = Color(0xFF111111),
        accent = Color(0xFF1D63DC),
        accentTint = Color(0xFF1D63DC).copy(alpha = 0.10f),
        primary = Color(0xFF1D63DC),
        primaryText = Color(0xFFFAFAF9),
        statusIdle = Color(0xFF5F5B56),
        statusWorking = Color(0xFF8A5300),
        statusWorkingTint = Color(0xFF8A5300).copy(alpha = 0.12f),
        statusBlocked = Color(0xFFB3261E),
        statusBlockedTint = Color(0xFFB3261E).copy(alpha = 0.12f),
        statusError = Color(0xFF9E1C1C),
        statusErrorTint = Color(0xFF9E1C1C).copy(alpha = 0.13f),
        statusDone = Color(0xFF22743A),
        statusDoneTint = Color(0xFF22743A).copy(alpha = 0.12f),
        scrim = Color(0xFF141414).copy(alpha = 0.35f),
        termBg = Color(0xFFFAFAF9),
        termFg = Color(0xFF242424),
        termCursor = Color(0xFF242424),
        termSelection = Color(0xFFDEDAD3),
        termFind = Color(0xFFF2DF9B),
        termFindCurrent = Color(0xFF8A5300),
        agentClaude = Color(0xFFA8501F),
        agentClaudeTint = Color(0xFFA8501F).copy(alpha = 0.12f),
        agentCodex = Color(0xFF3F3F47),
        agentCodexTint = Color(0xFF3F3F47).copy(alpha = 0.10f),
        agentAgy = Color(0xFF5B42B0),
        agentAgyTint = Color(0xFF5B42B0).copy(alpha = 0.12f),
        agentShell = Color(0xFF5F5B56),
        agentShellTint = Color(0xFF5F5B56).copy(alpha = 0.10f),
        ansi16 = LightAnsi16,
    )

fun rexColorsFor(themeId: ThemeId): RexColors =
    when (themeId) {
        ThemeId.CHARCOAL -> CharcoalColors
        ThemeId.OLED -> OledColors
        ThemeId.TOKYO_NIGHT -> TokyoNightColors
        ThemeId.LIGHT -> LightColors
    }

object RexSpacing {
    val s1 = 4.dp
    val s2 = 8.dp
    val s3 = 12.dp
    val s4 = 16.dp
    val s5 = 20.dp
    val s6 = 24.dp
}

object RexRadii {
    val sm = 6.dp
    val md = 8.dp
    val lg = 12.dp
    val xl = 16.dp
    val pill = 999.dp
}

object RexSizes {
    val headerHeight = 52.dp
    val touchTargetMin = 44.dp
    val promptRowHeight = 48.dp
    val inlinePromptBarHeight = 52.dp
    val terminalRightGutter = 44.dp
    val agentMarkSize = 28.dp
    val statusDotSize = 8.dp
    val hairline = 1.dp
    val voiceCapsuleHeight = 48.dp
}

object RexMotion {
    const val DUR_FAST_MS = 120
    const val DUR_BASE_MS = 180
    const val DUR_BREATHE_MS = 2_000
}

object RexType {
    val fs2xs =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 11.sp,
            lineHeight = 14.sp,
            fontWeight = FontWeight.Medium,
        )
    val fs2xsMono = fs2xs.copy(fontFamily = FontFamily.Monospace)
    val fsXs =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 12.sp,
            lineHeight = 16.sp,
            fontWeight = FontWeight.Medium,
        )
    val fsXsMono = fsXs.copy(fontFamily = FontFamily.Monospace, fontWeight = FontWeight.Normal)
    val fsSm =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 13.sp,
            lineHeight = 18.sp,
            fontWeight = FontWeight.Normal,
        )
    val fsSmMedium = fsSm.copy(fontWeight = FontWeight.Medium)
    val fsSmMono = fsSm.copy(fontFamily = FontFamily.Monospace)
    val fsMd =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 14.sp,
            lineHeight = 20.sp,
            fontWeight = FontWeight.Normal,
        )
    val fsMdMedium = fsMd.copy(fontWeight = FontWeight.Medium)
    val fsChat =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 15.sp,
            lineHeight = 22.sp,
            fontWeight = FontWeight.Normal,
        )
    val fsLg =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 16.sp,
            lineHeight = 22.sp,
            fontWeight = FontWeight.SemiBold,
        )
    val fsXl =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 18.sp,
            lineHeight = 24.sp,
            fontWeight = FontWeight.SemiBold,
        )
    val fsInput =
        TextStyle(
            fontFamily = FontFamily.SansSerif,
            fontSize = 16.sp,
            lineHeight = 22.sp,
            fontWeight = FontWeight.Normal,
        )
}

private val RexMaterialTypography =
    Typography(
        titleLarge = RexType.fsXl,
        titleMedium = RexType.fsLg,
        titleSmall = RexType.fsMdMedium,
        bodyLarge = RexType.fsChat,
        bodyMedium = RexType.fsMd,
        bodySmall = RexType.fsSm,
        labelLarge = RexType.fsMdMedium,
        labelMedium = RexType.fsXs,
        labelSmall = RexType.fs2xs,
    )

val LocalRexColors = staticCompositionLocalOf { CharcoalColors }

object RexThemeTokens {
    val colors: RexColors
        @Composable @ReadOnlyComposable get() = LocalRexColors.current
}

@Composable
fun RexTheme(themeId: ThemeId, content: @Composable () -> Unit) {
    val colors = rexColorsFor(themeId)
    val materialScheme =
        if (colors.isDark) {
            darkColorScheme(
                primary = colors.primary,
                onPrimary = colors.primaryText,
                primaryContainer = colors.accentTint,
                onPrimaryContainer = colors.accent,
                secondary = colors.statusWorking,
                onSecondary = colors.primaryText,
                background = colors.bg,
                onBackground = colors.text,
                surface = colors.bgPanel,
                onSurface = colors.text,
                surfaceVariant = colors.bgElevated,
                onSurfaceVariant = colors.textDim,
                outline = colors.border,
                outlineVariant = colors.borderStrong,
                error = colors.statusError,
                onError = colors.textStrong,
                scrim = colors.scrim,
            )
        } else {
            lightColorScheme(
                primary = colors.primary,
                onPrimary = colors.primaryText,
                primaryContainer = colors.accentTint,
                onPrimaryContainer = colors.accent,
                secondary = colors.statusWorking,
                onSecondary = colors.primaryText,
                background = colors.bg,
                onBackground = colors.text,
                surface = colors.bgPanel,
                onSurface = colors.text,
                surfaceVariant = colors.bgElevated,
                onSurfaceVariant = colors.textDim,
                outline = colors.border,
                outlineVariant = colors.borderStrong,
                error = colors.statusError,
                onError = colors.primaryText,
                scrim = colors.scrim,
            )
        }

    CompositionLocalProvider(LocalRexColors provides colors) {
        MaterialTheme(
            colorScheme = materialScheme,
            typography = RexMaterialTypography,
            content = content,
        )
    }
}
