import RexCore
import RexCoreUI
import SwiftUI

/// Centered floating command palette (`Cmd+J`) searching panes/sessions and quick actions.
/// Supports `↑`/`↓` navigation, `Return` execution, and `Esc` dismissal returning focus home.
struct QuickJumpPanel: View {
    @Bindable var store: CockpitStore

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var isSearchFieldFocused: Bool

    private enum EntryKind {
        case block(BlockSummary)
        case action(
            id: String,
            title: String,
            subtitle: String,
            symbol: String,
            shortcut: String?,
            run: @MainActor () -> Void
        )
    }

    private struct Entry: Identifiable {
        let id: String
        let kind: EntryKind
        let searchBlob: String
    }

    private var entries: [Entry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let blockEntries = store.blocks.map { block in
            Entry(
                id: "block:\(block.blockId)",
                kind: .block(block),
                searchBlob: [
                    block.title,
                    block.sessionLabel,
                    block.windowLabel,
                    block.agent.displayName,
                    block.branch ?? "",
                    block.repo ?? "",
                    block.lastWords,
                ]
                .joined(separator: " ")
                .lowercased()
            )
        }

        let quickActions = buildQuickActions()

        guard !trimmed.isEmpty else {
            return blockEntries + quickActions
        }

        let tokens = trimmed.split(separator: " ").map(String.init)
        let matchedBlocks = blockEntries.filter { entry in
            tokens.allSatisfy { entry.searchBlob.contains($0) }
        }
        let matchedActions = quickActions.filter { entry in
            tokens.allSatisfy { entry.searchBlob.contains($0) }
        }
        return matchedBlocks + matchedActions
    }

    var body: some View {
        let theme = store.theme
        let items = entries

        ZStack(alignment: .top) {
            theme.scrim
                .ignoresSafeArea()
                .onTapGesture {
                    store.dismissQuickJump()
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.textDim)

                    TextField("Jump to session, branch, or command…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14.5))
                        .foregroundStyle(theme.textStrong)
                        .focused($isSearchFieldFocused)
                        .onSubmit {
                            executeSelected(in: items)
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.textDim)
                        }
                        .buttonStyle(.plain)
                    }

                    Text(verbatim: "ESC")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(theme.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(theme.border, lineWidth: 1)
                        }
                }
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(theme.bgPanel)

                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)

                if items.isEmpty {
                    VStack(spacing: 6) {
                        Text(verbatim: "No matching sessions or actions")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.textDim)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 110)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(items.enumerated()), id: \.element.id) {
                                    index, item in
                                    row(
                                        item: item, isSelected: index == selectedIndex, theme: theme
                                    )
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        execute(item)
                                    }
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 360)
                        .onChange(of: selectedIndex) { _, next in
                            if items.indices.contains(next) {
                                proxy.scrollTo(items[next].id, anchor: .center)
                            }
                        }
                    }
                }

                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)

                HStack(spacing: 14) {
                    hintBadge("↑↓", label: "Move", theme: theme)
                    hintBadge("↵", label: "Open", theme: theme)
                    hintBadge("⌘⇧F", label: "Search transcripts", theme: theme)
                    Spacer()
                    Text(verbatim: "\(items.count) results")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(theme.bgInput)
            }
            .frame(width: 560)
            .background(theme.bgPanel)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(theme.borderStrong, lineWidth: 1)
            }
            .shadow(color: .black.opacity(theme.isLight ? 0.22 : 0.65), radius: 32, y: 14)
            .padding(.top, 92)
        }
        .onAppear {
            selectedIndex = 0
            isSearchFieldFocused = true
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            let count = items.count
            guard count > 0 else { return .ignored }
            selectedIndex = (selectedIndex + 1) % count
            return .handled
        }
        .onKeyPress(.upArrow) {
            let count = items.count
            guard count > 0 else { return .ignored }
            selectedIndex = (selectedIndex - 1 + count) % count
            return .handled
        }
        .onKeyPress(.escape) {
            store.dismissQuickJump()
            return .handled
        }
    }

    @ViewBuilder
    private func row(item: Entry, isSelected: Bool, theme: RexTheme) -> some View {
        switch item.kind {
        case .block(let block):
            HStack(spacing: 10) {
                AgentBadgeView(
                    agent: block.agent,
                    theme: theme,
                    size: 22,
                    cornerRadius: 6,
                    statusColor: theme.statusColor(for: block.state)
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: block.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)

                    let branchPart = block.branch.map { "\($0)\(block.dirty ? "*" : "") · " } ?? ""
                    Text(verbatim: "\(branchPart)\(block.sessionLabel) › \(block.windowLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if block.blockId == store.selectedBlockId {
                    Text(verbatim: "Current")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.accentTint)
                        .clipShape(Capsule())
                } else {
                    Text(verbatim: block.state.shortLabel)
                        .font(.system(size: 10.5))
                        .foregroundStyle(theme.statusColor(for: block.state))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(isSelected ? theme.accentTint : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.accent.opacity(0.45), lineWidth: 1)
                }
            }

        case .action(_, let title, let subtitle, let symbol, let shortcut, _):
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? theme.accent : theme.textDim)
                    .frame(width: 22, height: 22)
                    .background(theme.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                    Text(verbatim: subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let shortcut {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(isSelected ? theme.accentTint : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.accent.opacity(0.45), lineWidth: 1)
                }
            }
        }
    }

    private func hintBadge(_ keys: String, label: String, theme: RexTheme) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: keys)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.text)
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(theme.textDim)
        }
    }

    private func executeSelected(in items: [Entry]) {
        guard !items.isEmpty else {
            return
        }
        let clamped = max(0, min(selectedIndex, items.count - 1))
        execute(items[clamped])
    }

    private func execute(_ entry: Entry) {
        switch entry.kind {
        case .block(let block):
            store.selectBlock(block.blockId)
            store.dismissQuickJump()
        case .action(_, _, _, _, _, let run):
            store.isQuickJumpPresented = false
            run()
        }
    }

    private func buildQuickActions() -> [Entry] {
        var actions: [Entry] = [
            makeAction(
                id: "new-session",
                title: "New Session…",
                subtitle: "Create a Claude, Codex, Agy, or Shell session",
                symbol: "plus.square",
                shortcut: "⌘N"
            ) { store.presentNewSessionSheet() },
            makeAction(
                id: "cross-search",
                title: "Search Across Sessions & Transcripts…",
                subtitle: "Server-backed roster and transcript search",
                symbol: "text.magnifyingglass",
                shortcut: "⌘⇧F"
            ) { store.presentSearch() },
            makeAction(
                id: "toggle-expand",
                title: store.isLensExpanded ? "Restore Split Lens View" : "Expand Lens Full-Width",
                subtitle: "Zero-reflow overlay over center terminal",
                symbol: "arrow.up.left.and.arrow.down.right",
                shortcut: "⌘E"
            ) {
                store.toggleLensExpanded()
                store.focusCoordinator.returnFocusHome(reason: "quickjump-expand")
            },
            makeAction(
                id: "toggle-lens",
                title: store.isLensShown ? "Hide Lens Rack" : "Show Lens Rack",
                subtitle: "Toggle right companion panel",
                symbol: "sidebar.right",
                shortcut: "⌘\\"
            ) { store.toggleLensCollapsed() },
            makeAction(
                id: "toggle-sidebar",
                title: store.sidebarCollapsed ? "Show Sidebar" : "Hide Sidebar",
                subtitle: "Toggle left sessions sidebar",
                symbol: "sidebar.left",
                shortcut: "⌃⌘S"
            ) { store.toggleSidebar() },
            makeAction(
                id: "resync-term",
                title: "Resync Active Terminal",
                subtitle: "Re-seed VT snapshot from server",
                symbol: "arrow.clockwise",
                shortcut: "⌘⇧R"
            ) {
                store.resyncActiveTerminal()
                store.focusCoordinator.returnFocusHome(reason: "quickjump-resync")
            },
            makeAction(
                id: "undo-close",
                title: "Undo Close Pane",
                subtitle: "Restore recently closed pane or session",
                symbol: "arrow.uturn.backward",
                shortcut: "⌘⇧T"
            ) {
                store.undoClose()
                store.focusCoordinator.returnFocusHome(reason: "quickjump-undo")
            },
            makeAction(
                id: "settings",
                title: "Open Settings…",
                subtitle: "Theme, font size, ownership, bridge URL, Bosun voice",
                symbol: "gearshape",
                shortcut: "⌘,"
            ) { store.presentSettings() },
        ]

        for kind in ShellLensKind.allCases {
            actions.append(
                makeAction(
                    id: "lens-\(kind.rawValue)",
                    title: "Open \(kind.title) Lens",
                    subtitle: kind.shortDescription,
                    symbol: kind.symbolName,
                    shortcut: nil
                ) {
                    store.openLens(kind)
                    store.focusCoordinator.returnFocusHome(reason: "quickjump-lens")
                }
            )
        }

        for themeID in RexThemeID.allCases {
            actions.append(
                makeAction(
                    id: "theme-\(themeID.rawValue)",
                    title: "Theme: \(themeID.displayName)",
                    subtitle: themeID.subtitle,
                    symbol: "paintpalette",
                    shortcut: store.themeID == themeID ? "Active" : nil
                ) {
                    store.themeID = themeID
                    store.focusCoordinator.returnFocusHome(reason: "quickjump-theme")
                }
            )
        }

        return actions
    }

    private func makeAction(
        id: String,
        title: String,
        subtitle: String,
        symbol: String,
        shortcut: String?,
        run: @escaping @MainActor () -> Void
    ) -> Entry {
        Entry(
            id: "action:\(id)",
            kind: .action(
                id: id,
                title: title,
                subtitle: subtitle,
                symbol: symbol,
                shortcut: shortcut,
                run: run
            ),
            searchBlob: "\(title) \(subtitle) action command".lowercased()
        )
    }
}
