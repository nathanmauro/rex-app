import SwiftUI

struct AgentMark: View {
    @Environment(\.rexTheme) private var theme
    let agent: AgentKind
    var size: CGFloat = RexMetrics.agentMarkSize

    var body: some View {
        let fg = theme.agentColor(for: agent)
        let bg = theme.agentTint(for: agent)
        Text(agent.monogram)
            .font(
                .system(
                    size: agent == .shell ? size * 0.39 : size * 0.48,
                    weight: .bold,
                    design: .monospaced
                )
            )
            .foregroundStyle(fg)
            .frame(width: size, height: size)
            .background(bg, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .stroke(fg.opacity(0.28), lineWidth: RexMetrics.hairline)
            )
            .accessibilityHidden(true)
    }
}
