import SwiftUI

struct ConnectionPill: View {
    @Environment(\.rexTheme) private var theme

    let hostName: String
    let mode: TransportMode
    let health: ConnectionHealth
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)

                Text(hostName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let rttText {
                    Text(rttText)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                Text(mode.label)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(mode == .demo ? theme.statusWorking : theme.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        mode == .demo ? theme.statusWorkingTint : theme.accentTint,
                        in: Capsule()
                    )
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(theme.bgPanel, in: Capsule())
            .overlay(Capsule().stroke(theme.border, lineWidth: RexMetrics.hairline))
            .frame(minHeight: RexMetrics.touchTargetMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Host connection: \(mode == .demo ? "Demo" : hostName), \(mode.label)")
    }

    private var dotColor: Color {
        switch health {
        case .connected:
            return mode == .demo ? theme.statusWorking : theme.statusDone
        case .connecting, .reconnecting:
            return theme.statusWorking
        case .authDenied, .unreachable:
            return theme.statusError
        case .disconnected:
            return theme.statusIdle
        }
    }

    private var rttText: String? {
        switch health {
        case .connected(let rtt):
            if mode == .demo { return nil }
            return rtt.map { "\($0)ms" }
        case .reconnecting(let attempt):
            return "#\(attempt)"
        case .authDenied:
            return "403"
        case .unreachable:
            return "offline"
        case .connecting:
            return "…"
        case .disconnected:
            return nil
        }
    }
}
