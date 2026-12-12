import AppKit
import RexCore
import RexCoreUI
import RexTerminalKit
import SwiftUI

/// Native macOS Settings view (`Cmd+,`), rendered both inside the `Settings` scene and modal sheet.
struct SettingsView: View {
    @Bindable var store: CockpitStore
    var showCloseButton: Bool = false

    @State private var bridgeDraft = ""
    @State private var fontFamilies: [String] = TerminalFontCatalog.availableFamilies()

    var body: some View {
        let theme = store.theme

        VStack(spacing: 0) {
            if showCloseButton {
                HStack {
                    Text(verbatim: "Settings")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Spacer()
                    Button("Done") {
                        store.dismissSettings()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 18)
                .frame(height: 46)
                .background(theme.bgPanel)

                Rectangle().fill(theme.border).frame(height: 1)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 13) {
                    appearanceSection(theme: theme)
                    terminalSection(theme: theme)
                    connectionSection(theme: theme)
                    voiceSection(theme: theme)
                }
                .padding(16)
            }
        }
        .background(theme.bg)
        .onAppear {
            bridgeDraft = store.bridgeURLString
            fontFamilies = TerminalFontCatalog.availableFamilies()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: NSFontCollection.didChangeNotification)
        ) {
            _ in
            fontFamilies = TerminalFontCatalog.availableFamilies()
        }
    }

    private func appearanceSection(theme: RexTheme) -> some View {
        settingsGroup("Appearance", theme: theme) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(RexThemeID.allCases) { id in
                    let candidate = RexTheme.resolve(id)
                    let selected = store.themeID == id

                    Button {
                        store.themeID = id
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 4) {
                                ForEach(Array(candidate.swatchColors.enumerated()), id: \.offset) {
                                    _, swatch in
                                    Circle()
                                        .fill(swatch)
                                        .frame(width: 12, height: 12)
                                        .overlay {
                                            Circle()
                                                .strokeBorder(
                                                    candidate.isLight
                                                        ? candidate.borderStrong
                                                        : Color.white.opacity(0.22),
                                                    lineWidth: 0.75
                                                )
                                        }
                                }
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(theme.accent)
                                }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: id.displayName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(candidate.textStrong)
                                Text(verbatim: id.subtitle)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(candidate.textDim)
                                    .lineLimit(1)
                            }
                        }
                        .padding(8)
                        .background(candidate.bgPanel)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    selected ? theme.accent : candidate.borderStrong,
                                    lineWidth: selected ? 1.5 : 1
                                )
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func terminalSection(theme: RexTheme) -> some View {
        let savedFamily = store.terminalFontFamily
        let savedAvailable = TerminalFontCatalog.isAvailable(family: savedFamily, in: fontFamilies)
        let previewNSFont = TerminalFontCatalog.resolveFont(
            family: savedFamily,
            size: min(15, store.terminalFontSize)
        )

        return settingsGroup("Terminal & Workspace", theme: theme) {
            VStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(verbatim: "Terminal Font")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.text)
                        Spacer()
                        Picker("Terminal Font", selection: $store.terminalFontFamily) {
                            if !savedAvailable {
                                Text(verbatim: "\(savedFamily) (missing)")
                                    .tag(savedFamily)
                                Divider()
                            }
                            ForEach(fontFamilies, id: \.self) { family in
                                Text(verbatim: family).tag(family)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 210, alignment: .trailing)
                    }

                    Text(verbatim: "\(savedFamily)  ·  abcdef 0123 -> =>")
                        .font(Font(previewNSFont))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.bgInput.opacity(0.65))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Divider()

                HStack {
                    Text(verbatim: "Font Size")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.text)
                    Spacer()
                    HStack(spacing: 8) {
                        Slider(
                            value: $store.terminalFontSize,
                            in: SwiftTermSurface.minFontSize...SwiftTermSurface.maxFontSize,
                            step: 0.5
                        )
                        Text(verbatim: String(format: "%.1f pt", store.terminalFontSize))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(theme.textStrong)
                            .frame(width: 50, alignment: .trailing)
                    }
                    .frame(width: 210)
                }

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Default Size Ownership")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.text)
                        Text(
                            verbatim:
                                "Rex panes only; Take is always explicit (Herdr opens in observe)."
                        )
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.textDim)
                    }
                    Spacer()
                    Picker("Ownership", selection: $store.defaultOwnershipIntent) {
                        Text(verbatim: "Watch").tag(TerminalOwnershipIntent.watch)
                        Text(verbatim: "Request").tag(TerminalOwnershipIntent.request)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 210)
                }

                Divider()

                HStack {
                    Text(verbatim: "Preferred Editor")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.text)
                    Spacer()
                    Picker("Editor", selection: $store.preferredEditor) {
                        ForEach(PreferredEditor.allCases) { editor in
                            Text(verbatim: editor.displayName).tag(editor)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 210, alignment: .trailing)
                }
            }
        }
    }

    private func connectionSection(theme: RexTheme) -> some View {
        settingsGroup("Bridge Connection", theme: theme) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("http://127.0.0.1:7460", text: $bridgeDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit {
                            store.applyBridgeURL(bridgeDraft)
                        }

                    Button("Apply") {
                        store.applyBridgeURL(bridgeDraft)
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 10) {
                    Text(
                        verbatim: store.isDemoMode
                            ? "Running on offline bundled demo fixtures."
                            : "Endpoint: \(store.activeEndpointDisplay)"
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)

                    Spacer()

                    Button(store.isDemoMode ? "Switch to Live" : "Switch to Demo") {
                        if store.isDemoMode {
                            store.switchToLiveMode()
                        } else {
                            store.switchToDemoMode()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private func voiceSection(theme: RexTheme) -> some View {
        @Bindable var voice = store.voiceCoordinator
        return settingsGroup("Bosun Voice (LiveKit)", theme: theme) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: "Device Identity")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.text)
                    Spacer()
                    TextField("mac-app", text: $voice.deviceId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 170)
                }

                Toggle(isOn: $voice.preferPTT) {
                    Text(verbatim: "Prefer Push-to-Talk")
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.text)
                }

                Text(
                    verbatim:
                        "Voice always starts Off on launch. No microphone or LiveKit session connects until you explicitly click Talk here or hold PTT."
                )
                .font(.system(size: 10.5))
                .foregroundStyle(theme.textDim)
            }
        }
    }

    private func settingsGroup<Content: View>(
        _ title: String,
        theme: RexTheme,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(theme.textDim)

            content()
                .padding(11)
                .background(theme.bgPanel)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                }
        }
    }
}
