import SwiftUI

/// Interactive tiled/floating pane-rect preview using normalized `[x, y, w, h]` bounds
/// from Rex `layers[]`, colored by live OSC 7501 status. Tap any pane to open it directly.
struct PaneMapView: View {
    @Environment(\.rexTheme) private var theme

    let panes: [PaneRect]
    let selectedBlockID: String?
    let onTapPane: (String) -> Void

    private let gap: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            let tiled = panes.filter { !$0.isFloating }
            let floating = panes.filter(\.isFloating)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                    .fill(theme.bgInput)

                ForEach(tiled) { pane in
                    paneTile(pane, in: geo.size)
                }

                ForEach(floating) { pane in
                    paneTile(pane, in: geo.size)
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                }
            }
        }
        .frame(height: mapHeight)
        .clipShape(RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                .stroke(theme.border, lineWidth: RexMetrics.hairline)
        )
    }

    private var mapHeight: CGFloat {
        let hasVerticalSplit = panes.contains { $0.h < 0.85 }
        return hasVerticalSplit ? 148 : 108
    }

    private func paneTile(_ pane: PaneRect, in size: CGSize) -> some View {
        let usableW = max(20, size.width - gap * 2)
        let usableH = max(20, size.height - gap * 2)
        let rx = gap + CGFloat(pane.x) * usableW
        let ry = gap + CGFloat(pane.y) * usableH
        let rw = max(36, CGFloat(pane.w) * usableW - gap)
        let rh = max(32, CGFloat(pane.h) * usableH - gap)
        let isSelected = selectedBlockID == pane.blockId
        let statusColor = theme.statusColor(for: pane.state)

        return Button {
            onTapPane(pane.blockId)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(pane.agent.monogram)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.agentColor(for: pane.agent))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            theme.agentTint(for: pane.agent),
                            in: RoundedRectangle(cornerRadius: 4)
                        )

                    Spacer(minLength: 2)

                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                }

                Spacer(minLength: 0)

                Text(pane.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(rh > 70 ? 2 : 1)
                    .multilineTextAlignment(.leading)

                if rh > 50 {
                    Text(pane.state.shortLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                }
            }
            .padding(7)
            .frame(width: rw, height: rh, alignment: .topLeading)
            .background(
                isSelected ? theme.accentTint : theme.statusTint(for: pane.state).opacity(0.62),
                in: RoundedRectangle(cornerRadius: RexMetrics.radiusSm, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusSm, style: .continuous)
                    .stroke(
                        isSelected
                            ? theme.accent
                            : (pane.focused
                                ? statusColor.opacity(0.85) : statusColor.opacity(0.38)),
                        lineWidth: isSelected ? 1.8 : (pane.focused ? 1.3 : 1.0)
                    )
            )
        }
        .buttonStyle(.plain)
        .position(x: rx + rw / 2 + gap / 2, y: ry + rh / 2 + gap / 2)
        .accessibilityLabel("\(pane.title), \(pane.agent.displayName), \(pane.state.label)")
    }
}
