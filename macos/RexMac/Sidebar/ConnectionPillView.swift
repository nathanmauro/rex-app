import RexCore
import RexCoreUI
import SwiftUI

/// Compact connection status pill (`my-mac` + status dot + RTT or `Demo` badge) with click/hover
/// diagnostics popover.
struct ConnectionPillView: View {
    let hostName: String
    let hostInfo: HostInfo?
    let health: ConnectionHealth
    let isDemoMode: Bool
    let endpoint: String
    let theme: RexTheme
    let onReconnect: () -> Void
    let onToggleDemo: () -> Void
    let onOpenSettings: () -> Void
    let onReturnFocusHome: () -> Void

    @State private var showDiagnostics = false

    var body: some View {
        NonFocusingButton(
            help: diagnosticsSummary,
            action: {
                showDiagnostics.toggle()
                if !showDiagnostics {
                    onReturnFocusHome()
                }
            }
        ) { hovered in
            HStack(spacing: 6) {
                StatusDotView(
                    color: dotColor,
                    size: 6.5,
                    breathing: isTransitioning
                )

                Text(verbatim: hostName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isDemoMode {
                    Text(verbatim: "Demo")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(theme.accentTint)
                        .clipShape(Capsule())
                } else if case .connected(let rtt) = health, let rtt {
                    Text(verbatim: "\(rtt)ms")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(hovered || showDiagnostics ? theme.bgHover : theme.bgElevated)
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        showDiagnostics ? theme.borderStrong : theme.border,
                        lineWidth: 1
                    )
            }
        }
        .popover(isPresented: $showDiagnostics, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    StatusDotView(color: dotColor, size: 8, breathing: isTransitioning)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: hostName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                        Text(verbatim: statusText)
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textDim)
                    }
                    Spacer()
                }

                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 5) {
                    diagRow(label: "Mode", value: isDemoMode ? "Demo (offline)" : "Live bridge")
                    diagRow(label: "Endpoint", value: endpoint)
                    if let hostInfo {
                        diagRow(label: "Rex server", value: hostInfo.rexServerVersion)
                        diagRow(label: "API rev", value: "\(hostInfo.rexApiRevision)")
                    }
                }

                HStack(spacing: 6) {
                    if !isDemoMode {
                        NonFocusingButton(action: {
                            showDiagnostics = false
                            onReconnect()
                            onReturnFocusHome()
                        }) { hovered in
                            Text(verbatim: "Reconnect")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.textStrong)
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background(hovered ? theme.bgHover : theme.bgElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(theme.borderStrong, lineWidth: 1)
                                }
                        }
                    }

                    NonFocusingButton(action: {
                        showDiagnostics = false
                        onToggleDemo()
                        onReturnFocusHome()
                    }) { hovered in
                        Text(verbatim: isDemoMode ? "Connect Live" : "Demo Mode")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 28)
                            .background(hovered ? theme.accentTint : theme.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(theme.accent.opacity(0.45), lineWidth: 1)
                            }
                    }

                    NonFocusingButton(
                        help: "Settings (⌘,)",
                        action: {
                            showDiagnostics = false
                            onOpenSettings()
                        }
                    ) { hovered in
                        Image(systemName: "gearshape")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                            .frame(width: 28, height: 28)
                            .background(hovered ? theme.bgHover : theme.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(theme.border, lineWidth: 1)
                            }
                    }
                }
            }
            .padding(12)
            .frame(width: 272)
            .background(theme.bgPanel)
        }
        .onChange(of: showDiagnostics) { _, presented in
            if !presented {
                onReturnFocusHome()
            }
        }
    }

    private func diagRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: 11))
                .foregroundStyle(theme.textDim)
                .frame(width: 68, alignment: .leading)
            Text(verbatim: value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var isTransitioning: Bool {
        switch health {
        case .connecting, .reconnecting:
            return true
        default:
            return false
        }
    }

    private var dotColor: Color {
        if isDemoMode {
            return theme.accent
        }
        switch health {
        case .connected:
            return theme.statusDone
        case .connecting, .reconnecting:
            return theme.statusWorking
        case .disconnected:
            return theme.statusIdle
        case .authDenied, .unreachable:
            return theme.statusError
        }
    }

    private var statusText: String {
        if isDemoMode {
            return "Offline demo fixtures active"
        }
        switch health {
        case .connected(let rtt):
            if let rtt {
                return "Connected · \(rtt) ms RTT"
            }
            return "Connected"
        case .connecting:
            return "Connecting to bridge…"
        case .reconnecting(let attempt):
            return "Reconnecting (attempt \(attempt))…"
        case .disconnected:
            return "Disconnected"
        case .authDenied(_, let message):
            return "Auth denied: \(message)"
        case .unreachable(let message):
            return "Bridge unreachable: \(message)"
        }
    }

    private var diagnosticsSummary: String {
        "\(hostName) · \(statusText) — click for diagnostics"
    }
}
