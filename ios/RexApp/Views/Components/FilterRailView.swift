import SwiftUI

struct FilterRailView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: RexMetrics.space2) {
                if store.hasActiveFilters {
                    chipButton(
                        title: "Clear",
                        count: nil,
                        isSelected: false,
                        accentColor: theme.statusBlocked,
                        leadingDot: nil
                    ) {
                        withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                            store.clearFilters()
                        }
                    }
                }

                // State chips (single-select)
                ForEach(PulseStateFilter.allCases) { filter in
                    let count = countFor(filter)
                    chipButton(
                        title: filter.label,
                        count: count > 0 && filter != .all ? count : (filter == .all ? count : nil),
                        isSelected: store.stateFilter == filter,
                        accentColor: colorFor(filter),
                        leadingDot: nil
                    ) {
                        withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                            store.stateFilter = filter
                        }
                    }
                }

                if store.showsBackendFilter {
                    railDivider

                    ForEach(BackendFilter.allCases) { backend in
                        chipButton(
                            title: backend.label,
                            count: nil,
                            isSelected: store.backendFilter == backend,
                            accentColor: theme.accent,
                            leadingDot: nil
                        ) {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                store.backendFilter = backend
                            }
                        }
                    }
                }

                railDivider

                // Agent chips (multi-select)
                ForEach(AgentKind.allCases) { agent in
                    chipButton(
                        title: agent.displayName,
                        count: nil,
                        isSelected: store.selectedAgents.contains(agent),
                        accentColor: theme.agentColor(for: agent),
                        leadingDot: theme.agentColor(for: agent)
                    ) {
                        withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                            store.toggleAgentFilter(agent)
                        }
                    }
                }

                if !store.sessions.isEmpty {
                    railDivider

                    // Session chips (multi-select)
                    ForEach(store.sessions) { session in
                        chipButton(
                            title: session.label,
                            count: nil,
                            isSelected: store.selectedSessionIDs.contains(session.sessionId),
                            accentColor: theme.accent,
                            leadingDot: nil
                        ) {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                store.toggleSessionFilter(session.sessionId)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, RexMetrics.space4)
        }
        .frame(height: RexMetrics.touchTargetMin)
    }

    private var railDivider: some View {
        Rectangle()
            .fill(theme.border)
            .frame(width: 1, height: 18)
    }

    private func chipButton(
        title: String,
        count: Int?,
        isSelected: Bool,
        accentColor: Color,
        leadingDot: Color?,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let leadingDot {
                    Circle()
                        .fill(leadingDot)
                        .frame(width: 6, height: 6)
                }

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? accentColor : theme.text)
                    .lineLimit(1)

                if let count {
                    Text("\(count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? accentColor : theme.textDim)
                }
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .background(
                isSelected ? accentColor.opacity(theme.isLight ? 0.13 : 0.16) : theme.bgPanel,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(
                        isSelected ? accentColor.opacity(0.6) : theme.border,
                        lineWidth: RexMetrics.hairline
                    )
            )
            .frame(minHeight: RexMetrics.touchTargetMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func countFor(_ filter: PulseStateFilter) -> Int {
        switch filter {
        case .all: store.counts.all
        case .needsYou: store.counts.needsYou
        case .working: store.counts.working
        case .done: store.counts.done
        case .idle: store.counts.idle
        case .pinned: store.counts.pinned
        }
    }

    private func colorFor(_ filter: PulseStateFilter) -> Color {
        switch filter {
        case .all: theme.accent
        case .needsYou: theme.statusBlocked
        case .working: theme.statusWorking
        case .done: theme.statusDone
        case .idle: theme.statusIdle
        case .pinned: theme.accent
        }
    }
}
