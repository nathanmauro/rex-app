import SwiftUI

struct SettingsSheetView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var bridgeURLDraft = ""
    @State private var directURLDraft = ""
    @State private var deviceIDDraft = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RexMetrics.space5) {
                    // MARK: - Transport & Host Profiles
                    settingsSection("HOSTS & TRANSPORT", icon: "server.rack") {
                        HStack(spacing: 6) {
                            // Direct mode excluded: disabled due to rev-37 `own_block` (`block_id`
                            // vs `block_ids`) and flavor-check bugs pending `RexWire` migration.
                            ForEach(TransportMode.allCases.filter { $0 != .direct }) { mode in
                                let active = store.transportMode == mode
                                Button {
                                    applyURLs()
                                    Task { await store.switchTransport(to: mode) }
                                } label: {
                                    Text(mode.label)
                                        .font(
                                            .system(size: 13, weight: active ? .semibold : .medium)
                                        )
                                        .foregroundStyle(active ? theme.primaryText : theme.text)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(
                                            active ? theme.primary : theme.bgElevated,
                                            in: RoundedRectangle(cornerRadius: 8)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        labeledField("Bridge URL (`rex-bridge.v1`)", text: $bridgeURLDraft)
                        HStack(spacing: 8) {
                            quickPresetButton("Loopback :7460") {
                                bridgeURLDraft = "http://127.0.0.1:7460"
                            }
                            // Only builds with REX_DEFAULT_BRIDGE_URL in Local.xcconfig have one.
                            if !HostDefaults.tailnetBridgeURL.isEmpty {
                                quickPresetButton("Tailnet :8460") {
                                    bridgeURLDraft = HostDefaults.tailnetBridgeURL
                                }
                            }
                        }

                        Text(
                            "Direct Rex mode is temporarily unavailable pending the RexWire rev-37 migration."
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textDim)

                        HStack(spacing: 10) {
                            Button {
                                applyURLs()
                                Task { await store.switchTransport(to: store.transportMode) }
                                store.showToast("Saved host endpoints")
                            } label: {
                                Text("Save & Reconnect")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(theme.primaryText)
                                    .padding(.horizontal, 14)
                                    .frame(height: 38)
                                    .background(
                                        theme.primary, in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.openTailscaleApp()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "network.badge.shield.half.filled")
                                    Text("Open Tailscale")
                                }
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, 12)
                                .frame(height: 38)
                                .background(theme.accentTint, in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    // MARK: - Appearance (4 exact themes)
                    settingsSection("THEME", icon: "paintpalette") {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10),
                            ],
                            spacing: 10
                        ) {
                            ForEach(RexThemeID.allCases) { id in
                                themeSwatchCard(id)
                            }
                        }
                    }

                    // MARK: - Bosun Voice Identity & Defaults
                    settingsSection("BOSUN VOICE", icon: "waveform") {
                        labeledField("Device identity", text: $deviceIDDraft)
                            .onChange(of: deviceIDDraft) { _, val in
                                store.voice.deviceId = val.trimmingCharacters(in: .whitespaces)
                            }

                        let validID = BosunRealtimeClient.isValidDeviceID(deviceIDDraft)
                        HStack(spacing: 6) {
                            Image(
                                systemName: validID
                                    ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(validID ? theme.statusDone : theme.statusError)
                            Text(
                                validID
                                    ? "Matches Bosun server allowlist"
                                    : "Use ipad-app, pixel-app, mac-app, or test-<slug>"
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(validID ? theme.textDim : theme.statusError)
                        }

                        HStack(spacing: 8) {
                            quickPresetButton("ipad-app") {
                                deviceIDDraft = "ipad-app"
                                store.voice.deviceKind = "ipad"
                            }
                            quickPresetButton("test-ios-rex") {
                                deviceIDDraft = "test-ios-rex"
                                store.voice.deviceKind = "ipad"
                            }
                        }

                        Toggle(
                            isOn: Binding(
                                get: { store.voice.preferPTT },
                                set: { store.voice.preferPTT = $0 }
                            )
                        ) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Prefer Push-to-Talk")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(theme.textStrong)
                                Text("Default voice launch stays muted until held.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.textDim)
                            }
                        }
                        .tint(theme.accent)

                        HStack {
                            Text("LiveKit Swift SDK")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textDim)
                            Spacer()
                            Text(
                                store.voice.liveKitSDKAvailable
                                    ? "2.20.1 linked" : "Guarded (HTTP/SSE + Demo)"
                            )
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(
                                store.voice.liveKitSDKAvailable
                                    ? theme.statusDone : theme.statusWorking
                            )
                        }
                    }

                    // MARK: - About
                    settingsSection("ABOUT REX", icon: "info.circle") {
                        HStack {
                            Text("Bundle ID")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textDim)
                            Spacer()
                            Text("dev.nathan.rex")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(theme.textStrong)
                        }
                        HStack {
                            Text("Protocol")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textDim)
                            Spacer()
                            Text("rex-bridge.v1 · rex rev 37")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(theme.textStrong)
                        }
                    }
                }
                .padding(RexMetrics.space4)
            }
            .background(theme.bg.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        applyURLs()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            bridgeURLDraft = store.bridgeURL
            directURLDraft = store.directRexURL
            deviceIDDraft = store.voice.deviceId
        }
    }

    private func applyURLs() {
        let trimmedBridge = bridgeURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBridge.isEmpty {
            store.bridgeURL = trimmedBridge
        }
        let trimmedDirect = directURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDirect.isEmpty {
            store.directRexURL = trimmedDirect
        }
    }

    private func settingsSection<Content: View>(
        _ title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                Text(title)
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(theme.textDim)
            }
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                theme.bgPanel,
                in: RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
                    .stroke(theme.border, lineWidth: RexMetrics.hairline)
            )
        }
    }

    private func labeledField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textDim)
            TextField("", text: text)
                .font(.system(size: 16, design: .monospaced))
                .foregroundStyle(theme.textStrong)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.border, lineWidth: 1))
        }
    }

    private func quickPresetButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.textDim)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(theme.bgElevated, in: Capsule())
                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func themeSwatchCard(_ id: RexThemeID) -> some View {
        let preview = RexTheme.resolve(id)
        let selected = store.themeID == id
        return Button {
            withAnimation(.easeOut(duration: RexMetrics.durBase)) {
                store.themeID = id
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(preview.accent).frame(width: 11, height: 11)
                    Circle().fill(preview.statusWorking).frame(width: 11, height: 11)
                    Circle().fill(preview.statusBlocked).frame(width: 11, height: 11)
                    Circle().fill(preview.statusDone).frame(width: 11, height: 11)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(preview.accent)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(id.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(preview.textStrong)
                    Text(id.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(preview.textDim)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                preview.bg,
                in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                    .stroke(
                        selected ? preview.accent : preview.border,
                        lineWidth: selected ? 2 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }
}
