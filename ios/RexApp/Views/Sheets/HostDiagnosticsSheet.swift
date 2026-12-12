import SwiftUI

struct HostDiagnosticsSheet: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    let store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.hostInfo.hostName)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Text(statusLine)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
                Spacer()
                Button("Settings") {
                    dismiss()
                    store.settingsFocusSection = .hosts
                    store.showSettingsSheet = true
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.accent)
            }

            VStack(spacing: 8) {
                modeRow(
                    mode: .bridge,
                    title: "Bridge (`rex-bridge.v1`)",
                    subtitle: store.bridgeURL,
                    detail: "Transcripts, git diffs, guarded send, Bosun voice"
                )
                // Direct Rex mode omitted: disabled at runtime due to rev-37 bugs (`block_id` vs
                // `block_ids` claims every block; wrong flavor check) pending `RexWire` migration.
                modeRow(
                    mode: .demo,
                    title: "Offline Demo Fixtures",
                    subtitle: "Bundled shared/fixtures/demo-*.json",
                    detail: "8 sessions, all states, simulated voice & prompts"
                )
            }

            VStack(alignment: .leading, spacing: 5) {
                infoRow("Rex API revision", "\(store.hostInfo.rexApiRevision)")
                infoRow("Server version", store.hostInfo.rexServerVersion)
                infoRow("Snapshot revision", "#\(store.snapshotRevision)")
                infoRow(
                    "Saved unsent drafts", "\(store.draftStore.allDrafts().count) (never auto-sent)"
                )
            }
            .padding(12)
            .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.border, lineWidth: 1))

            HStack(spacing: 10) {
                Button {
                    Task {
                        await store.refreshState()
                        dismiss()
                    }
                } label: {
                    Text("Refresh")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(theme.primary, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                Button {
                    store.openTailscaleApp()
                } label: {
                    Text("Open Tailscale")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.accent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(theme.accentTint, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)
        }
        .padding(RexMetrics.space5)
        .background(theme.bg.ignoresSafeArea())
    }

    private func modeRow(
        mode: TransportMode,
        title: String,
        subtitle: String,
        detail: String
    ) -> some View {
        let active = store.transportMode == mode
        return Button {
            Task {
                await store.switchTransport(to: mode)
                dismiss()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(active ? theme.accent : theme.textDim)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Text(subtitle)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textDim)
                }
                Spacer()
            }
            .padding(11)
            .background(
                active ? theme.accentTint : theme.bgPanel, in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(active ? theme.accent : theme.border, lineWidth: active ? 1.4 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
            Spacer()
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(theme.textStrong)
        }
    }

    private var statusLine: String {
        switch store.connectionHealth {
        case .connected(let rtt):
            return "connected · \(store.transportMode.label)\(rtt.map { " · \($0)ms" } ?? "")"
        case .connecting:
            return "connecting…"
        case .reconnecting(let n):
            return "reconnecting (attempt \(n))"
        case .authDenied(let code, _):
            return "auth denied (\(code))"
        case .unreachable:
            return "unreachable"
        case .disconnected:
            return "disconnected"
        }
    }
}
