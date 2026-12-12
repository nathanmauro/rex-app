import SwiftUI

struct RootView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @Bindable var store: AppStore

    @AppStorage(KeyBarPrefs.shownKey) private var keyBarShown = true

    private var isRegular: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if isRegular {
                    regularSplitLayout
                } else {
                    compactStackLayout
                }
            }
            .background(theme.bg.ignoresSafeArea())

            // Persistent floating Voice Capsule — sits clear of composer Send & quick keys.
            // Relocates to a compact pill inside `detailHeader` whenever a docked prompt card is
            // visible on Stream/Terminal so it never overlaps prompt actions or the quick-key rail.
            if showFloatingVoiceCapsule {
                VoiceCapsuleView(voice: store.voice) {
                    store.showVoiceSheet = true
                }
                .padding(.trailing, RexMetrics.space4)
                .padding(.bottom, capsuleBottomInset)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            toastOverlay
        }
        .onAppear {
            store.updateLayoutSizeClass(isRegular)
        }
        .onChange(of: horizontalSizeClass) { _, _ in
            store.updateLayoutSizeClass(isRegular)
        }
        .sheet(isPresented: $store.showSearchSheet) {
            SearchSheetView(store: store)
                .environment(\.rexTheme, theme)
                .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(isPresented: $store.showVoiceSheet) {
            VoiceSheetView(store: store)
                .environment(\.rexTheme, theme)
                .preferredColorScheme(theme.isLight ? .light : .dark)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showSettingsSheet) {
            SettingsSheetView(store: store)
                .environment(\.rexTheme, theme)
                .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(isPresented: $store.showHostSheet) {
            HostDiagnosticsSheet(store: store)
                .environment(\.rexTheme, theme)
                .preferredColorScheme(theme.isLight ? .light : .dark)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $store.showNewWorkspaceSheet) {
            NewWorkspaceSheet(store: store)
                .environment(\.rexTheme, theme)
                .preferredColorScheme(theme.isLight ? .light : .dark)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    private var hasVisibleDockedPrompt: Bool {
        guard store.activeTab != .inspect else {
            return false
        }
        if isRegular {
            return store.selectedBlock?.prompt != nil
        }
        if store.isShowingDetailInCompact {
            return store.currentDisplayBlock?.prompt != nil
        }
        return false
    }

    private var showFloatingVoiceCapsule: Bool {
        !hasVisibleDockedPrompt
    }

    /// Clearance between the composer's top edge and the capsule: a 20pt gap, plus the key bar
    /// when it is showing above the composer.
    private static let capsuleGapAboveComposer: CGFloat = 20

    private var capsuleBottomInset: CGFloat {
        let showingDetail = isRegular ? store.selectedBlock != nil : store.isShowingDetailInCompact
        if showingDetail {
            // The composer grows with a long draft, attachment chips and banners; a fixed inset
            // left the capsule sitting on top of them. The fallbacks are a one-line composer.
            let dock = store.composerDockHeight
            let keyBar = keyBarShown ? TerminalKeyBar.height : 0

            switch store.activeTab {
            case .terminal, .stream:
                return (dock > 0 ? dock : 58) + Self.capsuleGapAboveComposer + keyBar
            case .inspect:
                return 16
            }
        }
        return isRegular ? 18 : 14
    }

    // MARK: - iPadOS Regular Split View (`380pt` sidebar + live Session Detail)

    private var regularSplitLayout: some View {
        NavigationSplitView {
            sidebarContent(isRegular: true)
                .toolbar(.hidden, for: .navigationBar)
                .navigationSplitViewColumnWidth(
                    min: 330,
                    ideal: RexMetrics.sidebarWidth,
                    max: 430
                )
        } detail: {
            if let block = store.selectedBlock {
                SessionDetailView(store: store, block: block, showBackButton: false)
                    .id(block.blockId)
                    .toolbar(.hidden, for: .navigationBar)
            } else {
                emptyDetailPlaceholder
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    // MARK: - iPhone Compact One-Thumb Stack

    private var compactStackLayout: some View {
        NavigationStack(path: $store.compactPath) {
            sidebarContent(isRegular: false)
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: String.self) { blockId in
                    if let block = store.blocks.first(where: { $0.blockId == blockId }) {
                        SessionDetailView(store: store, block: block, showBackButton: true)
                            .id(block.blockId)
                            .toolbar(.hidden, for: .navigationBar)
                    } else {
                        emptyDetailPlaceholder
                    }
                }
        }
    }

    // MARK: - Sidebar / Home Shell (Pulse | Spaces)

    private func sidebarContent(isRegular: Bool) -> some View {
        VStack(spacing: 0) {
            // Compact 52pt Top Bar
            HStack(spacing: 6) {
                ConnectionPill(
                    hostName: store.hostInfo.hostName,
                    mode: store.transportMode,
                    health: store.connectionHealth
                ) {
                    store.showHostSheet = true
                }

                Spacer(minLength: 4)

                // Signature `? N` Attention Jump chip
                Button {
                    store.jumpToNextAttention()
                } label: {
                    HStack(spacing: 4) {
                        Text("?")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                        Text("\(store.attentionCount)")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(
                        store.attentionCount > 0 ? theme.statusBlocked : theme.textDim
                    )
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(
                        store.attentionCount > 0 ? theme.statusBlockedTint : theme.bgPanel,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .stroke(
                                store.attentionCount > 0
                                    ? theme.statusBlocked.opacity(0.6) : theme.border,
                                lineWidth: 1
                            )
                    )
                    .frame(minHeight: RexMetrics.touchTargetMin)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to next waiting agent, \(store.attentionCount) waiting")

                Button {
                    store.showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .frame(width: 38, height: RexMetrics.touchTargetMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search sessions and transcripts")

                Button {
                    store.settingsFocusSection = nil
                    store.showSettingsSheet = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 36, height: RexMetrics.touchTargetMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, RexMetrics.space4)
            .frame(height: RexMetrics.headerHeight)
            .background(theme.bg)

            // Clean `Inbox | Spaces` switcher row + quick `+` session button
            HStack(spacing: 10) {
                homeModeSwitcher

                Spacer()

                Button {
                    store.newWorkspaceTargetSessionID = nil
                    store.showNewWorkspaceSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .frame(width: 32, height: 32)
                        .background(theme.bgPanel, in: Circle())
                        .overlay(Circle().stroke(theme.border, lineWidth: RexMetrics.hairline))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Session")
            }
            .padding(.horizontal, RexMetrics.space4)
            .padding(.bottom, 6)
            .background(theme.bg)

            Rectangle()
                .fill(theme.border)
                .frame(height: RexMetrics.hairline)

            if store.homeMode == .pulse {
                PulseView(store: store, isRegular: isRegular)
            } else {
                SpacesView(store: store, isRegular: isRegular)
            }
        }
        .background(theme.bg)
    }

    private var homeModeSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(HomeViewMode.allCases) { mode in
                let active = store.homeMode == mode
                Button {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        store.homeMode = mode
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode == .pulse ? "tray.full" : "square.grid.2x2")
                            .font(.system(size: 11, weight: .semibold))
                        Text(mode.label)
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                    }
                    .foregroundStyle(active ? theme.textStrong : theme.textDim)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(
                        active ? theme.bgElevated : Color.clear,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(theme.bgPanel, in: Capsule())
        .overlay(Capsule().stroke(theme.border, lineWidth: RexMetrics.hairline))
    }

    private var emptyDetailPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 36, weight: .ultraLight))
                .foregroundStyle(theme.textDim)
            Text("Select a pane")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(theme.textStrong)
            Text("Pick a session from Pulse or tap a tiled pane in Spaces.")
                .font(.system(size: 13))
                .foregroundStyle(theme.textDim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bg)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let err = store.lastErrorToast {
            Text(err)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.statusError)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.bgElevated, in: Capsule())
                .overlay(Capsule().stroke(theme.statusError.opacity(0.6), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        } else if let ok = store.lastStatusToast {
            Text(ok)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textStrong)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(theme.bgElevated, in: Capsule())
                .overlay(Capsule().stroke(theme.borderStrong, lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
