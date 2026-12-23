import RexCore
import RexCoreUI
import SwiftUI

/// Left sidebar hosting connection diagnostics, `Shelves` vs `Spaces` view switcher, filter chips,
/// compact session rows, `+ New Session` trigger, and the bottom-pinned Bosun voice pill.
struct SidebarView: View {
    @Bindable var store: CockpitStore

    @State private var idleShelfCollapsed = false
    @State private var collapsedSessionIds: Set<String> = []

    var body: some View {
        let theme = store.theme

        VStack(spacing: 0) {
            topTitleStrip(theme: theme)

            controlsRow(theme: theme)

            if let banner = store.bridgeOfflineBanner {
                offlineBanner(message: banner, theme: theme)
            }

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            // Plain VStack: the session list is small, and LazyVStack rendered nothing (not even
            // the empty fallback) in a window that was off-Space when it first laid out.
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        switch store.sidebarMode {
                        case .shelves:
                            shelvesBody(theme: theme)
                        case .spaces:
                            spacesBody(theme: theme)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                }
                .scrollIndicators(.hidden)
                .onChange(of: store.selectedBlockId, initial: true) { _, target in
                    guard let target else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .onChange(of: store.blocks.count) { oldCount, newCount in
                    guard oldCount == 0, newCount > 0, let target = store.selectedBlockId else {
                        return
                    }
                    DispatchQueue.main.async {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            bottomDock(theme: theme)
        }
        .background(theme.bg)
    }

    private func topTitleStrip(theme: RexTheme) -> some View {
        HStack(spacing: 6) {
            // Clearance for macOS hidden-titlebar traffic lights (close / minimize / zoom).
            Spacer()
                .frame(width: 68)

            ConnectionPillView(
                hostName: store.hostName,
                hostInfo: store.snapshot?.host,
                health: store.connectionHealth,
                isDemoMode: store.isDemoMode,
                endpoint: store.activeEndpointDisplay,
                theme: theme,
                onReconnect: { store.reconnectBridge() },
                onToggleDemo: {
                    if store.isDemoMode {
                        store.switchToLiveMode()
                    } else {
                        store.switchToDemoMode()
                    }
                },
                onOpenSettings: { store.presentSettings() },
                onReturnFocusHome: {
                    store.focusCoordinator.returnFocusHome(reason: "connection-pill")
                }
            )

            Spacer(minLength: 2)

            NonFocusingButton(
                help: "Quick Jump (⌘J)",
                action: { store.presentQuickJump() }
            ) { hovered in
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                    .frame(width: 24, height: 24)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(.trailing, 8)
        .frame(height: TerminalHeaderBar.height)
        .background(theme.bgPanel)
    }

    private func controlsRow(theme: RexTheme) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                modeToggleSegment(.shelves, title: "Shelves", theme: theme)
                modeToggleSegment(.spaces, title: "Spaces", theme: theme)
            }
            .padding(2)
            .background(theme.bgInput)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            }

            if store.showsBackendFilter {
                HStack(spacing: 4) {
                    ForEach(SidebarBackendFilter.allCases) { backend in
                        backendFilterSegment(backend, theme: theme)
                    }
                    Spacer(minLength: 0)
                }
            }

            if store.sidebarMode == .shelves {
                HStack(spacing: 4) {
                    filterChip(
                        .all,
                        label: "All",
                        count: store.counts.all,
                        tint: theme.accent,
                        theme: theme
                    )
                    filterChip(
                        .needsYou,
                        label: "Needs you",
                        count: store.counts.needsYou,
                        tint: theme.statusBlocked,
                        theme: theme
                    )
                    filterChip(
                        .working,
                        label: "Working",
                        count: store.counts.working,
                        tint: theme.statusWorking,
                        theme: theme
                    )
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .background(theme.bgPanel)
    }

    private func modeToggleSegment(
        _ mode: SidebarViewMode,
        title: String,
        theme: RexTheme
    ) -> some View {
        let active = store.sidebarMode == mode
        return NonFocusingButton(
            action: {
                store.sidebarMode = mode
                store.focusCoordinator.returnFocusHome(reason: "sidebar-mode")
            }
        ) { hovered in
            Text(verbatim: title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundStyle(
                    active ? theme.textStrong : (hovered ? theme.text : theme.textDim)
                )
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .background(
                    active ? theme.bgElevated : (hovered ? theme.bgHover.opacity(0.5) : .clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay {
                    if active {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(theme.borderStrong, lineWidth: 0.75)
                    }
                }
        }
    }

    private func backendFilterSegment(
        _ filter: SidebarBackendFilter,
        theme: RexTheme
    ) -> some View {
        let active = store.backendFilter == filter
        return NonFocusingButton(
            action: {
                store.backendFilter = filter
                store.focusCoordinator.returnFocusHome(reason: "sidebar-backend-filter")
            }
        ) { hovered in
            Text(verbatim: filter.title)
                .font(.system(size: 10, weight: active ? .semibold : .medium))
                .foregroundStyle(
                    active ? theme.textStrong : (hovered ? theme.text : theme.textDim)
                )
                .padding(.horizontal, 8)
                .frame(height: 19)
                .background(
                    active
                        ? (filter == .herdr ? theme.accentTint : theme.bgElevated)
                        : (hovered ? theme.bgHover.opacity(0.6) : .clear)
                )
                .clipShape(Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(
                            active
                                ? (filter == .herdr
                                    ? theme.accent.opacity(0.45) : theme.borderStrong)
                                : theme.border.opacity(0.7),
                            lineWidth: 0.75
                        )
                }
        }
    }

    private func filterChip(
        _ filter: SidebarFilterChip,
        label: String,
        count: Int,
        tint: Color,
        theme: RexTheme
    ) -> some View {
        let active = store.sidebarFilter == filter
        return NonFocusingButton(
            action: {
                store.sidebarFilter = filter
                store.focusCoordinator.returnFocusHome(reason: "sidebar-filter")
            }
        ) { hovered in
            HStack(spacing: 4) {
                Text(verbatim: label)
                    .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                if count > 0, filter != .all {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(active ? tint : theme.textDim)
                }
            }
            .foregroundStyle(
                active ? theme.textStrong : (hovered ? theme.text : theme.textDim)
            )
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                active
                    ? tint.opacity(theme.isLight ? 0.14 : 0.18)
                    : (hovered ? theme.bgHover : .clear)
            )
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(
                        active ? tint.opacity(0.45) : theme.border,
                        lineWidth: 1
                    )
            }
        }
    }

    private func offlineBanner(message: String, theme: RexTheme) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.statusWorking)
                Text(verbatim: message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(2)
            }

            Text(verbatim: "Open terminals stay live during bridge reconnects.")
                .font(.system(size: 10))
                .foregroundStyle(theme.textDim)

            HStack(spacing: 6) {
                NonFocusingButton(action: { store.reconnectBridge() }) { hovered in
                    Text(verbatim: "Retry")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(hovered ? theme.bgHover : theme.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                NonFocusingButton(action: { store.switchToDemoMode() }) { hovered in
                    Text(verbatim: "Use Demo")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(hovered ? theme.accentTint : theme.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.statusWorkingTint.opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(theme.statusWorking.opacity(0.3)).frame(height: 1)
        }
    }

    @ViewBuilder
    private func shelvesBody(theme: RexTheme) -> some View {
        let sections = store.shelfSections
        if sections.isEmpty {
            VStack(spacing: 6) {
                Text(verbatim: "No matching panes")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textDim)
                if store.sidebarFilter != .all || store.backendFilter != .all {
                    NonFocusingButton(action: {
                        store.sidebarFilter = .all
                        store.backendFilter = .all
                    }) { hovered in
                        Text(verbatim: "Show all panes")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(hovered ? theme.accentTint : .clear)
                            .clipShape(Capsule())
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 28)
        } else {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 3) {
                    shelfHeader(section: section, theme: theme)

                    if section.kind != .idle || !idleShelfCollapsed {
                        ForEach(section.blocks) { block in
                            rowView(for: block, theme: theme)
                        }
                    }
                }
            }
        }
    }

    private func shelfHeader(section: CockpitShelfSection, theme: RexTheme) -> some View {
        let content = HStack(spacing: 6) {
            if section.kind == .working {
                StatusDotView(color: theme.statusWorking, size: 6, breathing: true)
            } else if section.kind == .idle {
                Image(systemName: idleShelfCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(theme.textDim)
                    .frame(width: 10)
            }

            Text(verbatim: section.kind.headerTitle)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(
                    section.kind == .needsYou ? theme.statusBlocked : theme.textDim
                )

            if section.kind == .needsYou {
                Text(verbatim: "\(section.blocks.count)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.statusBlocked)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(theme.statusBlockedTint)
                    .clipShape(Capsule())
            } else {
                Text(verbatim: "\(section.blocks.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textDim.opacity(0.75))
            }

            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)

        return Group {
            if section.kind == .idle {
                NonFocusingButton(action: {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        idleShelfCollapsed.toggle()
                    }
                    store.focusCoordinator.returnFocusHome(reason: "toggle-idle-shelf")
                }) { _ in
                    content
                }
            } else {
                content
            }
        }
    }

    @ViewBuilder
    private func spacesBody(theme: RexTheme) -> some View {
        let sessions = store.filteredSessions
        if sessions.isEmpty {
            Text(verbatim: "No active sessions")
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
                .frame(maxWidth: .infinity)
                .padding(.top, 28)
        } else {
            ForEach(sessions) { session in
                let isCollapsed = collapsedSessionIds.contains(session.sessionId)
                let paneCount = session.windows.reduce(0) { $0 + $1.panes.count }

                VStack(alignment: .leading, spacing: 3) {
                    NonFocusingButton(action: {
                        withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                            if isCollapsed {
                                collapsedSessionIds.remove(session.sessionId)
                            } else {
                                collapsedSessionIds.insert(session.sessionId)
                            }
                        }
                        store.focusCoordinator.returnFocusHome(reason: "toggle-space-group")
                    }) { hovered in
                        HStack(spacing: 6) {
                            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(theme.textDim)
                                .frame(width: 10)
                                .opacity(paneCount > 0 ? 1 : 0)

                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 10.5))
                                .foregroundStyle(theme.textDim)

                            Text(verbatim: session.label)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(theme.textStrong)
                                .lineLimit(1)

                            if session.isHerdr || store.showsRowSourceBadges {
                                Text(verbatim: session.sourceBadgeLabel)
                                    .font(
                                        .system(size: 8.5, weight: .semibold, design: .monospaced)
                                    )
                                    .foregroundStyle(session.isHerdr ? theme.accent : theme.textDim)
                                    .padding(.horizontal, 4)
                                    .frame(height: 14)
                                    .background(
                                        session.isHerdr ? theme.accentTint : theme.bgElevated
                                    )
                                    .clipShape(
                                        RoundedRectangle(cornerRadius: 3, style: .continuous))
                            }

                            Spacer()

                            Text(verbatim: "\(paneCount)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(theme.textDim)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(hovered ? theme.bgHover.opacity(0.6) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .contextMenu {
                        Button("New Window in \(session.label)") {
                            store.createWindow(in: session)
                        }
                        Divider()
                        Button("Destroy Session…", role: .destructive) {
                            store.requestDestroySession(session)
                        }
                    }

                    if !isCollapsed, paneCount > 0 {
                        ForEach(session.windows) { window in
                            VStack(alignment: .leading, spacing: 2) {
                                if session.windows.count > 1, window.panes.count > 1 {
                                    Text(verbatim: window.label)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(theme.textDim.opacity(0.85))
                                        .lineLimit(1)
                                        .padding(.leading, 20)
                                        .padding(.top, 3)
                                }

                                ForEach(window.panes) { pane in
                                    if let block = store.block(for: pane.blockId) {
                                        rowView(
                                            for: block,
                                            theme: theme,
                                            suppressMatchingBadge: session.sourceBadgeLabel
                                        )
                                        .padding(.leading, 8)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func rowView(
        for block: BlockSummary,
        theme: RexTheme,
        suppressMatchingBadge: String? = nil
    ) -> some View {
        let baseShow = block.isHerdr || store.showsRowSourceBadges
        let showsBadge =
            baseShow
            && (suppressMatchingBadge == nil || block.sourceBadgeLabel != suppressMatchingBadge)
        return SidebarSessionRow(
            block: block,
            isSelected: store.selectedBlockId == block.blockId,
            showsSourceBadge: showsBadge,
            preferredEditor: store.preferredEditor,
            referenceDate: store.referenceDate,
            theme: theme,
            onSelect: {
                store.selectBlock(block.blockId)
                store.focusCoordinator.returnFocusHome(reason: "sidebar-select")
            },
            onRename: { store.requestRenameBlock(block) },
            onSplitRight: { store.splitBlock(block.blockId, direction: "right") },
            onSplitDown: { store.splitBlock(block.blockId, direction: "down") },
            onTogglePin: { store.togglePin(blockId: block.blockId) },
            onToggleMute: { store.toggleMute(blockId: block.blockId) },
            onOpenInEditor: { _ = store.preferredEditor.openDirectory(block.cwd) },
            onShowInRexApp: { store.showInRexApp(blockId: block.blockId) },
            onClosePane: { store.requestCloseBlock(block) },
            onDestroySession: {
                if let session = store.sessions.first(where: { $0.sessionId == block.sessionId }) {
                    store.requestDestroySession(session)
                }
            }
        )
        .id(block.blockId)
    }

    private func bottomDock(theme: RexTheme) -> some View {
        VStack(spacing: 7) {
            NonFocusingButton(
                help: "New Session (⌘N)",
                action: { store.presentNewSessionSheet() }
            ) { hovered in
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(verbatim: "New Session")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Text(verbatim: "⌘N")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
                .foregroundStyle(hovered ? theme.textStrong : theme.text)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(hovered ? theme.bgHover : theme.bgElevated.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                }
            }

            BosunVoicePillView(
                voice: store.voiceCoordinator,
                selectedBlock: store.selectedBlock,
                theme: theme,
                isDemoMode: store.isDemoMode,
                isPopoverPresented: $store.isVoicePopoverPresented,
                onReturnFocusHome: {
                    store.focusCoordinator.returnFocusHome(reason: "voice-pill")
                },
                onOpenBosunLens: {
                    store.openLens(.bosun)
                }
            )
        }
        .padding(8)
        .background(theme.bgPanel)
    }
}
