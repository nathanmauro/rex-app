import SwiftUI

struct SpacesView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore
    let isRegular: Bool

    private var visibleSessions: [SessionGroup] {
        let base = store.filteredSessions
        if let filter = store.spacesSessionFilter, !filter.isEmpty {
            return base.filter { $0.sessionId == filter }
        }
        return base
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: RexMetrics.space4) {
                HStack {
                    Text("\(visibleSessions.count) sessions · \(store.blocks.count) panes")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim)

                    if store.spacesSessionFilter != nil {
                        Button("Show all") {
                            store.spacesSessionFilter = nil
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.accent)
                    }

                    Spacer()

                    Button {
                        store.newWorkspaceTargetSessionID = nil
                        store.showNewWorkspaceSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .bold))
                            Text("Session")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.accentTint, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                ForEach(visibleSessions) { session in
                    sessionCard(session)
                }

                Color.clear.frame(height: 82)
            }
            .padding(.horizontal, RexMetrics.space4)
            .padding(.top, 8)
        }
        .background(theme.bg)
        .refreshable {
            await store.refreshState()
        }
    }

    private func sessionCard(_ session: SessionGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.accent)

                Text(session.label)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textStrong)

                if store.showsSourceBadges || session.isHerdr {
                    Text(session.sourceBadgeLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(session.isHerdr ? theme.accent : theme.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            session.isHerdr ? theme.accentTint : theme.bgElevated,
                            in: Capsule()
                        )
                }

                Spacer()

                Button {
                    store.newWorkspaceTargetSessionID = session.sessionId
                    store.showNewWorkspaceSheet = true
                } label: {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 34, height: 30)
                        .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New window in \(session.label)")
            }

            if session.windows.isEmpty {
                Text("Empty session (0 windows)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .padding(.vertical, 8)
            } else {
                ForEach(session.windows) { window in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("\(window.index + 1)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(theme.textDim)
                                .frame(width: 18, height: 18)
                                .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 4))

                            Text(window.label)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.text)

                            if session.activeWindowId == window.windowId {
                                Text("active")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(theme.accent)
                            }

                            Spacer()

                            Text(
                                "\(window.panes.count) \(window.panes.count == 1 ? "pane" : "panes")"
                            )
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                        }

                        PaneMapView(
                            panes: window.panes,
                            selectedBlockID: isRegular ? store.selectedBlockID : nil
                        ) { blockId in
                            store.openBlock(blockId, tab: nil, pushCompact: true)
                        }
                    }
                }
            }
        }
        .padding(RexMetrics.space3)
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
