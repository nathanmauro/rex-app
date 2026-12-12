package dev.nathan.rex.ui.settings

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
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
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import dev.nathan.rex.BuildConfig
import dev.nathan.rex.model.DEFAULT_BOSUN_DIRECT_URL
import dev.nathan.rex.model.DEFAULT_BOSUN_KIND
import dev.nathan.rex.model.DEFAULT_BRIDGE_EMULATOR_URL
import dev.nathan.rex.model.DEFAULT_BRIDGE_TAILNET_URL
import dev.nathan.rex.model.DEFAULT_DIRECT_REX_URL
import dev.nathan.rex.model.PulseRules
import dev.nathan.rex.model.ThemeId
import dev.nathan.rex.model.TransportMode
import dev.nathan.rex.state.RexUiState
import dev.nathan.rex.theme.RexRadii
import dev.nathan.rex.theme.RexSizes
import dev.nathan.rex.theme.RexSpacing
import dev.nathan.rex.theme.RexThemeTokens
import dev.nathan.rex.theme.RexType
import dev.nathan.rex.theme.rexColorsFor
import dev.nathan.rex.ui.components.RexIcons
import dev.nathan.rex.ui.components.SegmentedPill
import dev.nathan.rex.watch.PromptWatchService
import kotlin.math.roundToInt

// Shape hints for builds without host defaults in local.properties.
private const val BRIDGE_URL_EXAMPLE = "https://<your-mac>.<tailnet>.ts.net:8460"
private const val DIRECT_REX_URL_EXAMPLE = "https://<rex-node>.<tailnet>.ts.net"
private const val BOSUN_URL_EXAMPLE = "https://<your-mac>.<tailnet>.ts.net:8496"

@Composable
fun SettingsScreen(
    uiState: RexUiState,
    onBack: () -> Unit,
    onSelectTransport: (TransportMode) -> Unit,
    onSaveHostUrls: (bridge: String, direct: String, bosun: String) -> Unit,
    onTestConnection: () -> Unit,
    onOpenTailscale: () -> Unit,
    onSelectTheme: (ThemeId) -> Unit,
    onUpdateFontSp: (Float) -> Unit,
    onToggleWrap: () -> Unit,
    onSaveBosunDeviceId: (String) -> Boolean,
    onSetPttDefault: (Boolean) -> Unit,
    onSetPromptWatch: (Boolean) -> Unit,
    onSetLiveChip: (Boolean) -> Unit,
    onSetOpenOnTerminal: (Boolean) -> Unit,
    onSetDirectTyping: (Boolean) -> Unit,
    onSetAutoFit: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = RexThemeTokens.colors
    var bridgeDraft by remember(uiState.bridgeUrl) { mutableStateOf(uiState.bridgeUrl) }
    var directDraft by remember(uiState.directRexUrl) { mutableStateOf(uiState.directRexUrl) }
    var bosunDraft by remember(uiState.bosunDirectUrl) { mutableStateOf(uiState.bosunDirectUrl) }
    var deviceDraft by remember(uiState.bosunDeviceId) { mutableStateOf(uiState.bosunDeviceId) }
    val deviceValid = remember(deviceDraft) { PulseRules.isValidBosunDevice(deviceDraft) }

    Column(
        modifier =
            modifier
                .fillMaxSize()
                .background(colors.bg)
                .statusBarsPadding()
                .navigationBarsPadding(),
    ) {
        Row(
            modifier =
                Modifier.fillMaxWidth().height(RexSizes.headerHeight).padding(horizontal = 4.dp),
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
            Text("Settings & Hosts", style = RexType.fsXl, color = colors.textStrong)
        }

        Box(Modifier.fillMaxWidth().height(RexSizes.hairline).background(colors.border))

        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(RexSpacing.s4),
            verticalArrangement = Arrangement.spacedBy(RexSpacing.s4),
        ) {
            // Section 1: Theme live swatch picker.
            item(key = "settings_theme") {
                SettingsSectionCard(
                    title = "Theme",
                    subtitle =
                        "Non-blue amber agent states preserve blue strictly for focus & user actions.",
                ) {
                    Column(verticalArrangement = Arrangement.spacedBy(RexSpacing.s2)) {
                        val rows = ThemeId.entries.chunked(2)
                        for (pair in rows) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                            ) {
                                for (tid in pair) {
                                    ThemeSwatchCard(
                                        themeId = tid,
                                        selected = uiState.themeId == tid,
                                        onClick = { onSelectTheme(tid) },
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Section 2: Hosts & Transport.
            item(key = "settings_hosts") {
                SettingsSectionCard(
                    title = "Hosts & Transport",
                    subtitle =
                        "Bridge unlocks chat transcripts, git diffs, search & Bosun voice proxy. Direct Rex talks straight to tsnet rev 37.",
                ) {
                    SegmentedPill(
                        items =
                            listOf(
                                TransportMode.BRIDGE to "Bridge",
                                TransportMode.DIRECT to "Direct Rex",
                                TransportMode.DEMO to "Demo",
                            ),
                        selected = uiState.transportMode,
                        onSelect = onSelectTransport,
                        modifier = Modifier.fillMaxWidth(),
                    )

                    SettingsTextField(
                        label = "Bridge URL",
                        value = bridgeDraft,
                        onValueChange = { bridgeDraft = it },
                        placeholder = DEFAULT_BRIDGE_TAILNET_URL.ifBlank { BRIDGE_URL_EXAMPLE },
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        // Builds without rex.bridgeUrl in local.properties have no preset.
                        if (DEFAULT_BRIDGE_TAILNET_URL.isNotBlank()) {
                            PresetChip("Tailnet :8460") {
                                bridgeDraft = DEFAULT_BRIDGE_TAILNET_URL
                                onSaveHostUrls(DEFAULT_BRIDGE_TAILNET_URL, directDraft, bosunDraft)
                            }
                        }
                        PresetChip("Emulator 10.0.2.2") {
                            bridgeDraft = DEFAULT_BRIDGE_EMULATOR_URL
                            onSaveHostUrls(DEFAULT_BRIDGE_EMULATOR_URL, directDraft, bosunDraft)
                        }
                    }

                    SettingsTextField(
                        label = "Direct Rex URL (tsnet)",
                        value = directDraft,
                        onValueChange = { directDraft = it },
                        placeholder = DEFAULT_DIRECT_REX_URL.ifBlank { DIRECT_REX_URL_EXAMPLE },
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(RexSpacing.s2),
                    ) {
                        Button(
                            onClick = { onSaveHostUrls(bridgeDraft, directDraft, bosunDraft) },
                            colors =
                                ButtonDefaults.buttonColors(
                                    containerColor = colors.primary,
                                    contentColor = colors.primaryText,
                                ),
                            shape = RoundedCornerShape(RexRadii.md),
                            modifier =
                                Modifier.weight(1f)
                                    .defaultMinSize(minHeight = RexSizes.touchTargetMin),
                        ) {
                            Text("Save & Connect", style = RexType.fsSmMedium)
                        }
                        OutlinedButton(
                            onClick = onTestConnection,
                            enabled = !uiState.isTestingHealth,
                            border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                            shape = RoundedCornerShape(RexRadii.md),
                            modifier = Modifier.defaultMinSize(minHeight = RexSizes.touchTargetMin),
                        ) {
                            Text(
                                text = if (uiState.isTestingHealth) "Testing…" else "Test",
                                style = RexType.fsSmMedium,
                                color = colors.textStrong,
                            )
                        }
                    }

                    uiState.healthCheckResult?.let { res ->
                        Box(
                            modifier =
                                Modifier.fillMaxWidth()
                                    .clip(RoundedCornerShape(RexRadii.sm))
                                    .background(
                                        if (res.ok) colors.statusDoneTint
                                        else colors.statusErrorTint,
                                    )
                                    .padding(horizontal = 10.dp, vertical = 7.dp),
                        ) {
                            Text(
                                text = res.summary,
                                style = RexType.fsXsMono,
                                color = if (res.ok) colors.statusDone else colors.statusError,
                            )
                        }
                    }

                    Surface(
                        onClick = onOpenTailscale,
                        shape = RoundedCornerShape(RexRadii.md),
                        color = colors.bgElevated,
                        border = BorderStroke(RexSizes.hairline, colors.borderStrong),
                        modifier = Modifier.fillMaxWidth().height(44.dp),
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(
                                "Open Tailscale",
                                style = RexType.fsSmMedium,
                                color = colors.textStrong,
                            )
                            Icon(
                                imageVector = RexIcons.OpenInNew,
                                contentDescription = null,
                                tint = colors.accent,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                }
            }

            // Section 3: Voice (Bosun LiveKit v2).
            item(key = "settings_voice") {
                SettingsSectionCard(
                    title = "Voice (Bosun LiveKit v2)",
                    subtitle =
                        "Starts silently — never auto-claims bosun.active on launch or resume. No TURN relay; relies on Tailscale UDP 50100–50200 / TCP 7881.",
                ) {
                    SettingsTextField(
                        label = "Device Identity (kind: $DEFAULT_BOSUN_KIND)",
                        value = deviceDraft,
                        onValueChange = { deviceDraft = it },
                        placeholder = "pixel-app",
                        errorText =
                            if (!deviceValid) {
                                "Must match (pixel|ipad|mac)-(web|flick|app) or test-[a-z0-9-]{1,24}"
                            } else {
                                null
                            },
                    )
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        PresetChip("pixel-app") {
                            deviceDraft = "pixel-app"
                            onSaveBosunDeviceId("pixel-app")
                        }
                        PresetChip("test-android-rex") {
                            deviceDraft = "test-android-rex"
                            onSaveBosunDeviceId("test-android-rex")
                        }
                        Spacer(Modifier.weight(1f))
                        if (deviceDraft.trim() != uiState.bosunDeviceId && deviceValid) {
                            PresetChip("Apply") { onSaveBosunDeviceId(deviceDraft) }
                        }
                    }

                    SettingsTextField(
                        label = "Direct Bosun URL (fallback)",
                        value = bosunDraft,
                        onValueChange = { bosunDraft = it },
                        placeholder = DEFAULT_BOSUN_DIRECT_URL.ifBlank { BOSUN_URL_EXAMPLE },
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth().defaultMinSize(minHeight = 44.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = "Push-to-Talk by default",
                                style = RexType.fsMdMedium,
                                color = colors.textStrong,
                            )
                            Text(
                                text = "Hold capsule or talk bar instead of open mic.",
                                style = RexType.fsXs,
                                color = colors.textDim,
                            )
                        }
                        Switch(
                            checked = uiState.pushToTalkDefault,
                            onCheckedChange = onSetPttDefault,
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
            }

            // Prompt notifications.
            item(key = "settings_prompt_watch") {
                SettingsSectionCard(
                    title = "Prompt notifications",
                    subtitle =
                        "Keeps a link to the bridge with Rex closed. A waiting prompt becomes a notification you can answer or reply to. Bridge mode only.",
                ) {
                    PromptWatchRow(
                        enabled = uiState.promptWatchEnabled,
                        onSetEnabled = onSetPromptWatch,
                    )

                    // Live Updates arrived with Android 16; older phones have no chip to offer.
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.BAKLAVA) {
                        SettingsSwitchRow(
                            title = "Agent status chip",
                            hint =
                                "A status-bar chip counts agents waiting on you or busy, like \"2 wait\" or \"3 busy\".",
                            checked = uiState.liveChipEnabled,
                            onCheckedChange = onSetLiveChip,
                        )
                    }
                }
            }

            // Section 4: Terminal Defaults.
            item(key = "settings_terminal") {
                SettingsSectionCard(
                    title = "Terminal Engine",
                    subtitle =
                        "100% native ANSI VT (zero WebView). Always opens in Watch mode to protect Mac pane size.",
                ) {
                    SettingsSwitchRow(
                        title = "Open sessions on the terminal",
                        hint = "Off, a session with a transcript opens on the Stream view.",
                        checked = uiState.openOnTerminal,
                        onCheckedChange = onSetOpenOnTerminal,
                    )

                    SettingsSwitchRow(
                        title = "Type straight into the terminal",
                        hint =
                            "The keyboard sends each key as you type it, so the agent's own autocomplete shows. Off, the Terminal tab uses the message box.",
                        checked = uiState.terminalDirectTyping,
                        onCheckedChange = onSetDirectTyping,
                    )

                    SettingsSwitchRow(
                        title = "Fit the terminal while typing",
                        hint =
                            "Raising the keyboard takes the session and fits it to the phone. Leaving the tab, the session or the app gives the Mac its size back.",
                        checked = uiState.terminalAutoFit,
                        onCheckedChange = onSetAutoFit,
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(
                            "Default font size",
                            style = RexType.fsSmMedium,
                            color = colors.textStrong,
                        )
                        Text(
                            text = "${uiState.terminalFontSp.roundToInt()} sp",
                            style = RexType.fsSmMono,
                            color = colors.accent,
                        )
                    }
                    Slider(
                        value = uiState.terminalFontSp,
                        onValueChange = onUpdateFontSp,
                        valueRange = 8f..22f,
                        colors =
                            SliderDefaults.colors(
                                thumbColor = colors.accent,
                                activeTrackColor = colors.accent,
                                inactiveTrackColor = colors.bgElevated,
                            ),
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth().defaultMinSize(minHeight = 44.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(
                            "Wrap long lines",
                            style = RexType.fsSmMedium,
                            color = colors.textStrong,
                        )
                        Switch(
                            checked = uiState.terminalWrapLines,
                            onCheckedChange = { onToggleWrap() },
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
            }

            // Build & protocol footer.
            item(key = "settings_about") {
                Text(
                    text =
                        "Rex for Android v${BuildConfig.VERSION_NAME} · dev.nathan.rex · " +
                            "rex-bridge.v1 / Direct rev ${uiState.connection.rexApiRevision} · " +
                            "LiveKit 2.31.0",
                    style = RexType.fs2xsMono,
                    color = colors.textDim,
                    modifier = Modifier.padding(horizontal = 4.dp, vertical = 8.dp),
                )
            }
        }
    }
}

/**
 * The switch asks for the notification permission when it is turned on without it: the watch cannot
 * run, or show anything, until Android allows it.
 */
@Composable
private fun PromptWatchRow(enabled: Boolean, onSetEnabled: (Boolean) -> Unit) {
    val colors = RexThemeTokens.colors
    val context = LocalContext.current
    var allowed by remember { mutableStateOf(PromptWatchService.canPostNotifications(context)) }

    val askPermission =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            allowed = granted
            onSetEnabled(true)
        }

    val hint =
        when {
            enabled && !allowed -> "Off until Android allows notifications. Tap to allow."
            enabled -> "On. Answers from a locked phone ask for the unlock first."
            else -> "Off. Prompts only show inside Rex."
        }

    Row(
        modifier = Modifier.fillMaxWidth().defaultMinSize(minHeight = 44.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = "Notify me about waiting prompts",
                style = RexType.fsMdMedium,
                color = colors.textStrong,
            )
            Text(text = hint, style = RexType.fsXs, color = colors.textDim)
        }
        Switch(
            checked = enabled && allowed,
            onCheckedChange = { wanted ->
                val needsPermission =
                    wanted && !allowed && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU

                if (needsPermission) {
                    askPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else {
                    onSetEnabled(wanted)
                }
            },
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

@Composable
private fun SettingsSwitchRow(
    title: String,
    hint: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    val colors = RexThemeTokens.colors

    Row(
        modifier = Modifier.fillMaxWidth().defaultMinSize(minHeight = 44.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(text = title, style = RexType.fsMdMedium, color = colors.textStrong)
            Text(text = hint, style = RexType.fsXs, color = colors.textDim)
        }
        Switch(
            checked = checked,
            onCheckedChange = onCheckedChange,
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

@Composable
private fun SettingsSectionCard(
    title: String,
    subtitle: String,
    content: @Composable () -> Unit,
) {
    val colors = RexThemeTokens.colors
    Surface(
        shape = RoundedCornerShape(RexRadii.lg),
        color = colors.bgPanel,
        border = BorderStroke(RexSizes.hairline, colors.border),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(RexSpacing.s4),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(text = title, style = RexType.fsLg, color = colors.textStrong)
                Text(text = subtitle, style = RexType.fsXs, color = colors.textDim)
            }
            content()
        }
    }
}

@Composable
private fun ThemeSwatchCard(
    themeId: ThemeId,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val activeColors = RexThemeTokens.colors
    val preview = remember(themeId) { rexColorsFor(themeId) }

    Column(
        modifier =
            modifier
                .clip(RoundedCornerShape(RexRadii.lg))
                .background(preview.bg)
                .border(
                    width = if (selected) 2.dp else 1.dp,
                    color = if (selected) activeColors.accent else preview.borderStrong,
                    shape = RoundedCornerShape(RexRadii.lg),
                )
                .clickable(onClick = onClick)
                .padding(10.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        // Mini card preview inside swatch.
        Column(
            modifier =
                Modifier.fillMaxWidth()
                    .clip(RoundedCornerShape(RexRadii.sm))
                    .background(preview.bgPanel)
                    .border(0.75.dp, preview.border, RoundedCornerShape(RexRadii.sm))
                    .padding(7.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Box(Modifier.size(6.dp).clip(CircleShape).background(preview.statusBlocked))
                Box(Modifier.size(6.dp).clip(CircleShape).background(preview.statusWorking))
                Box(Modifier.size(6.dp).clip(CircleShape).background(preview.statusDone))
                Spacer(Modifier.weight(1f))
                Box(
                    Modifier.size(width = 16.dp, height = 6.dp)
                        .clip(RoundedCornerShape(3.dp))
                        .background(preview.accent),
                )
            }
            Box(
                Modifier.fillMaxWidth(0.72f)
                    .height(4.dp)
                    .clip(RoundedCornerShape(2.dp))
                    .background(preview.textStrong.copy(alpha = 0.7f)),
            )
            Box(
                Modifier.fillMaxWidth(0.50f)
                    .height(3.dp)
                    .clip(RoundedCornerShape(2.dp))
                    .background(preview.textDim.copy(alpha = 0.6f)),
            )
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = themeId.displayName,
                style = RexType.fsXs.copy(fontWeight = FontWeight.SemiBold),
                color = preview.textStrong,
            )
            if (selected) {
                Icon(
                    imageVector = RexIcons.Check,
                    contentDescription = "Selected",
                    tint = activeColors.accent,
                    modifier = Modifier.size(15.dp),
                )
            }
        }
    }
}

@Composable
private fun SettingsTextField(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    errorText: String? = null,
) {
    val colors = RexThemeTokens.colors
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(text = label, style = RexType.fsXs, color = colors.textDim)
        Box(
            modifier =
                Modifier.fillMaxWidth()
                    .defaultMinSize(minHeight = RexSizes.touchTargetMin)
                    .clip(RoundedCornerShape(RexRadii.md))
                    .background(colors.bgInput)
                    .border(
                        RexSizes.hairline,
                        if (errorText != null) colors.statusError else colors.borderStrong,
                        RoundedCornerShape(RexRadii.md),
                    )
                    .padding(horizontal = 12.dp, vertical = 10.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (value.isEmpty()) {
                Text(text = placeholder, style = RexType.fsInput, color = colors.textDim)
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
        if (errorText != null) {
            Text(text = errorText, style = RexType.fs2xs, color = colors.statusError)
        }
    }
}

@Composable
private fun PresetChip(label: String, onClick: () -> Unit) {
    val colors = RexThemeTokens.colors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(RexRadii.pill),
        color = colors.bgElevated,
        border = BorderStroke(RexSizes.hairline, colors.borderStrong),
        modifier = Modifier.defaultMinSize(minHeight = 32.dp),
    ) {
        Box(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text = label, style = RexType.fs2xsMono, color = colors.text)
        }
    }
}
