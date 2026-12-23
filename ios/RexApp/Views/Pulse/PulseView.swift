import SwiftUI

struct PulseView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore
    let isRegular: Bool

    @State private var interruptConfirmBlock: BlockSummary?

    var body: some View {
        VStack(spacing: 0) {
            FilterRailView(store: store)
                .padding(.bottom, 2)

            connectionBanner

            if store.pulseSections.isEmpty {
                emptyState
            } else {
                List {
                    ForEach(store.pulseSections) { section in
                        let isCollapsed = store.collapsedSections.contains(section.kind)

                        Section {
                            if !isCollapsed {
                                ForEach(section.blocks) { block in
                                    SessionCardView(
                                        block: block,
                                        isSelected: isRegular
                                            && store.selectedBlockID == block.blockId,
                                        showsSourceBadge: store.showsSourceBadges,
                                        referenceDate: store.timestampReferenceDate,
                                        isAnsweringPrompt: store.isAnsweringPromptByBlockID[
                                            block.blockId
                                        ] == true,
                                        onOpen: {
                                            store.openBlock(
                                                block.blockId, tab: nil, pushCompact: true)
                                        },
                                        onAnswerPrompt: { prompt, option, confirmed in
                                            Task {
                                                await store.answerPrompt(
                                                    blockId: block.blockId,
                                                    prompt: prompt,
                                                    option: option,
                                                    confirmed: confirmed
                                                )
                                            }
                                        }
                                    )
                                    .listRowInsets(
                                        EdgeInsets(
                                            top: 5,
                                            leading: RexMetrics.space4,
                                            bottom: 5,
                                            trailing: RexMetrics.space4
                                        )
                                    )
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                        Button {
                                            Task {
                                                await store.setBlockMeta(
                                                    blockId: block.blockId,
                                                    pinned: !block.pinned
                                                )
                                            }
                                        } label: {
                                            Label(
                                                block.pinned ? "Unpin" : "Pin",
                                                systemImage: block.pinned ? "pin.slash" : "pin"
                                            )
                                        }
                                        .tint(theme.accent)

                                        if block.unread {
                                            Button {
                                                Task {
                                                    await store.setBlockMeta(
                                                        blockId: block.blockId,
                                                        unread: false
                                                    )
                                                }
                                            } label: {
                                                Label("Read", systemImage: "checkmark.circle")
                                            }
                                            .tint(theme.statusDone)
                                        }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button {
                                            if block.state == .working {
                                                interruptConfirmBlock = block
                                            } else {
                                                Task {
                                                    await store.sendNamedKey(
                                                        blockId: block.blockId,
                                                        key: .ctrlC
                                                    )
                                                }
                                            }
                                        } label: {
                                            Label("Interrupt", systemImage: "stop.circle")
                                        }
                                        .tint(theme.statusError)

                                        Button {
                                            store.voice.placeState.mode = .session
                                            store.voice.placeState.attachedBlockId = block.blockId
                                            store.voice.placeState.attachedSessionId =
                                                block.sessionId
                                            store.showVoiceSheet = true
                                        } label: {
                                            Label("Voice", systemImage: "waveform")
                                        }
                                        .tint(theme.statusDone)
                                    }
                                }
                            }
                        } header: {
                            sectionHeader(section: section, collapsed: isCollapsed)
                                .textCase(nil)
                                .listRowInsets(
                                    EdgeInsets(
                                        top: 10,
                                        leading: RexMetrics.space4,
                                        bottom: 4,
                                        trailing: RexMetrics.space4
                                    )
                                )
                        }
                    }

                    // Bottom breathing room for the floating Voice Capsule.
                    Color.clear
                        .frame(height: 82)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(theme.bg)
                .refreshable {
                    await store.refreshState()
                }
            }
        }
        .background(theme.bg)
        .confirmationDialog(
            "Interrupt working pane?",
            isPresented: Binding(
                get: { interruptConfirmBlock != nil },
                set: { if !$0 { interruptConfirmBlock = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Send ^C", role: .destructive) {
                if let block = interruptConfirmBlock {
                    Task { await store.sendNamedKey(blockId: block.blockId, key: .ctrlC) }
                }
                interruptConfirmBlock = nil
            }
            Button("Cancel", role: .cancel) {
                interruptConfirmBlock = nil
            }
        } message: {
            Text(interruptConfirmBlock?.title ?? "")
        }
    }

    private func sectionHeader(section: PulseSectionGroup, collapsed: Bool) -> some View {
        Button {
            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                store.toggleSection(section.kind)
            }
        } label: {
            HStack(spacing: 6) {
                if let dotState = section.kind.stateForColor {
                    Circle()
                        .fill(theme.statusColor(for: dotState))
                        .frame(width: 6, height: 6)
                } else {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(theme.accent)
                }

                Text(section.kind.title.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(theme.textDim)

                Text("\(section.blocks.count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.textDim.opacity(0.85))

                Spacer()

                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textDim)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch store.connectionHealth {
        case .authDenied(let code, let message):
            bannerCard(
                color: theme.statusError,
                tint: theme.statusErrorTint,
                icon: "lock.shield.fill",
                title: "Tailscale auth denied (\(code))",
                message: message
            ) {
                Button("Open Tailscale") { store.openTailscaleApp() }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                Button("Offline Demo") {
                    Task { await store.switchTransport(to: .demo) }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.accent)
            }
        case .unreachable(let message):
            bannerCard(
                color: theme.statusWorking,
                tint: theme.statusWorkingTint,
                icon: "wifi.exclamationmark",
                title: "Host unreachable",
                message: message
            ) {
                Button("Open Tailscale") { store.openTailscaleApp() }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                // Direct Rex fallback omitted: disabled pending `RexWire` rev-37 migration.
                Button("Demo") {
                    Task { await store.switchTransport(to: .demo) }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.statusWorking)
            }
        default:
            EmptyView()
        }
    }

    private func bannerCard<Actions: View>(
        color: Color,
        tint: Color,
        icon: String,
        title: String,
        message: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(color)
            }
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(theme.text)
                .lineLimit(2)
            HStack(spacing: 14) {
                actions()
            }
            .padding(.top, 2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint, in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd))
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                .stroke(color.opacity(0.45), lineWidth: 1)
        )
        .padding(.horizontal, RexMetrics.space4)
        .padding(.vertical, 6)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(
                systemName: store.hasActiveFilters
                    ? "line.3.horizontal.decrease.circle" : "terminal"
            )
            .font(.system(size: 32, weight: .light))
            .foregroundStyle(theme.textDim)
            Text(store.hasActiveFilters ? "No panes match these filters" : "No active panes")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.textStrong)
            if store.hasActiveFilters {
                Button("Clear filters") {
                    store.clearFilters()
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(theme.primary, in: Capsule())
            } else {
                Button("New Session") {
                    store.newWorkspaceTargetSessionID = nil
                    store.showNewWorkspaceSheet = true
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(theme.primary, in: Capsule())
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
