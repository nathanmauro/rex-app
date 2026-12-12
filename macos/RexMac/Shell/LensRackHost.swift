import RexCore
import RexCoreUI
import RexVoice
import SwiftUI

private struct RexTrafficLightInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var rexTrafficLightInset: CGFloat {
        get { self[RexTrafficLightInsetKey.self] }
        set { self[RexTrafficLightInsetKey.self] = newValue }
    }
}

/// Clean integration seam for the right-hand Lens Rack pane (`macos/RexMac/Lens/LensRackView.swift`).
///
/// To swap in `mac-lens`'s `LensRackView` during integration, replace the single
/// `LensRackSlotPlaceholderView(...)` call in `makeBody()` below with `LensRackView(...)`
/// passing the exact callbacks exposed here.
struct LensRackHost: View {
    @Bindable var store: CockpitStore
    let isExpanded: Bool
    var showsSidebarRestoreButton: Bool = false
    let canAcceptWebViewFocus: () -> Bool
    let onReturnFocusToTerminal: () -> Void
    let onToggleExpand: () -> Void
    let onToggleCollapse: () -> Void
    var onToggleSidebar: (() -> Void)? = nil
    var onToggleSidecar: (() -> Void)? = nil
    var onToggleFollowFocus: (() -> Void)? = nil
    let onJumpToPTY: (String) -> Void
    let onOpenURL: (URL) -> Void

    @Environment(\.rexTrafficLightInset) private var trafficLightInset

    var body: some View {
        LensRackView(
            store: store.lensStore,
            block: store.selectedBlock,
            theme: store.theme,
            isExpanded: isExpanded,
            isSidecarMode: store.isSidecarMode,
            isFollowFocusEnabled: store.isFollowFocusEnabled,
            showsSidebarRestoreButton: showsSidebarRestoreButton,
            voiceCoordinator: store.voiceCoordinator,
            canAcceptWebViewFocus: canAcceptWebViewFocus,
            onToggleExpand: onToggleExpand,
            onToggleCollapse: onToggleCollapse,
            onToggleSidebar: onToggleSidebar,
            onToggleSidecar: onToggleSidecar,
            onToggleFollowFocus: onToggleFollowFocus,
            onJumpToPTY: onJumpToPTY,
            onReturnFocusToTerminal: onReturnFocusToTerminal,
            onOpenURL: onOpenURL,
            onWebViewMouseDown: {
                _ = store.focusCoordinator.mintTokenFromCurrentEvent(target: .webView)
            },
            leadingTrafficLightInset: trafficLightInset,
            referenceDate: store.isDemoMode ? store.referenceDate : nil
        )
    }
}

/// Standalone right-pane Lens Rack placeholder modeled after Reference Screenshot 2:
/// `[icon Changes  ×] [+] ... [⤢] [◫]` 38pt tab bar with non-focus-stealing controls.
struct LensRackSlotPlaceholderView: View {
    let block: BlockSummary?
    let lineage: LineageResponse?
    let tabs: [ShellLensTab]
    let activeTab: ShellLensTab?
    let theme: RexTheme
    let isExpanded: Bool
    let voiceCoordinator: VoiceCoordinator
    let canAcceptWebViewFocus: () -> Bool

    let onSelectTab: (ShellLensTab) -> Void
    let onCloseTab: (ShellLensTab) -> Void
    let onAddBuiltinLens: (ShellLensKind) -> Void
    let onToggleExpand: () -> Void
    let onToggleCollapse: () -> Void
    let onJumpToPTY: (String) -> Void
    let onReturnFocusToTerminal: () -> Void
    let onOpenURL: (URL) -> Void

    @State private var showAddLensPopover = false
    @Environment(\.rexTrafficLightInset) private var trafficLightInset

    var body: some View {
        VStack(spacing: 0) {
            tabBar

            slotContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.bg)
        }
        .background(theme.bg)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            if trafficLightInset > 0 {
                Spacer()
                    .frame(width: trafficLightInset)
            }

            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        tabPill(tab)
                    }

                    NonFocusingButton(
                        help: "Add lens tab",
                        action: { showAddLensPopover.toggle() }
                    ) { hovered in
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                hovered || showAddLensPopover ? theme.textStrong : theme.textDim
                            )
                            .frame(width: 25, height: 24)
                            .background(hovered || showAddLensPopover ? theme.bgHover : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .popover(isPresented: $showAddLensPopover, arrowEdge: .bottom) {
                        addLensMenu
                    }
                    .onChange(of: showAddLensPopover) { _, presented in
                        if !presented {
                            onReturnFocusToTerminal()
                        }
                    }
                }
                .padding(.vertical, 5)
            }
            .scrollIndicators(.hidden)

            Spacer(minLength: 4)

            NonFocusingButton(
                help: isExpanded ? "Restore Split View (⌘E)" : "Expand Lens Overlay (⌘E)",
                action: onToggleExpand
            ) { hovered in
                Image(
                    systemName: isExpanded
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right"
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(
                    isExpanded ? theme.accent : (hovered ? theme.textStrong : theme.textDim)
                )
                .frame(width: 26, height: 24)
                .background(isExpanded ? theme.accentTint : (hovered ? theme.bgHover : .clear))
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            NonFocusingButton(
                help: "Hide Lens Rack (⌘\\)",
                action: onToggleCollapse
            ) { hovered in
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                    .frame(width: 26, height: 24)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: TerminalHeaderBar.height)
        .background(theme.bgPanel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
        }
    }

    private func tabPill(_ tab: ShellLensTab) -> some View {
        let isActive = activeTab == tab

        return HStack(spacing: 6) {
            NonFocusingButton(
                middleClick: { onCloseTab(tab) },
                action: { onSelectTab(tab) }
            ) { _ in
                HStack(spacing: 5) {
                    if case .epoch = tab {
                        Circle()
                            .fill(theme.statusDone)
                            .frame(width: 6, height: 6)
                    } else {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
                    }

                    Text(verbatim: tab.title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
                        .lineLimit(1)
                }
            }

            NonFocusingButton(
                help: "Close \(tab.title) tab (⌘W)",
                action: { onCloseTab(tab) }
            ) { hovered in
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(hovered ? theme.textStrong : theme.textDim.opacity(0.75))
                    .frame(width: 16, height: 16)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .frame(height: 26)
        .background(isActive ? theme.bgElevated : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isActive ? theme.borderStrong : theme.border.opacity(0.45), lineWidth: 1)
        }
    }

    private var addLensMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "OPEN LENS")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(theme.textDim)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 4)

            ForEach(ShellLensKind.allCases) { kind in
                let isOpen = tabs.contains(.builtin(kind))
                NonFocusingButton(action: {
                    showAddLensPopover = false
                    onAddBuiltinLens(kind)
                }) { hovered in
                    HStack(spacing: 10) {
                        Image(systemName: kind.symbolName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isOpen ? theme.accent : theme.text)
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: kind.title)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(theme.textStrong)
                            Text(verbatim: kind.shortDescription)
                                .font(.system(size: 10.5))
                                .foregroundStyle(theme.textDim)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        if isOpen {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
        .padding(6)
        .frame(width: 300)
        .background(theme.bgPanel)
    }

    @ViewBuilder
    private var slotContent: some View {
        if let tab = activeTab {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    if let block {
                        contextBanner(block: block, tab: tab)
                    }

                    previewCard(for: tab)
                }
                .padding(16)
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(theme.textDim)
                Text(verbatim: "No open lens tabs")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                Text(
                    verbatim:
                        "Click + in the tab bar to open Changes, Lineage, Transcript, Commands, or Bosun."
                )
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func contextBanner(block: BlockSummary, tab: ShellLensTab) -> some View {
        HStack(spacing: 10) {
            if let branch = block.branch, !branch.isEmpty, tab == .builtin(.changes) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textDim)
                    Text(verbatim: "Branch")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textStrong)
                    Text(verbatim: "+\(block.diffAdded)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.statusDone)
                    Text(verbatim: "-\(block.diffRemoved)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.statusBlocked)
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(theme.bgElevated)
                .clipShape(Capsule())
                .overlay {
                    Capsule().strokeBorder(theme.border, lineWidth: 1)
                }

                Text(verbatim: "\(branch)\(block.dirty ? "*" : "") ⊶ origin/main")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(theme.bgElevated)
                    .clipShape(Capsule())
                    .overlay {
                        Capsule().strokeBorder(theme.border, lineWidth: 1)
                    }
            } else {
                Image(systemName: tab.symbolName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.accent)
                Text(verbatim: tab.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                Text(verbatim: "· \(block.title)")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
            }

            Spacer()

            NonFocusingButton(
                help: "Return focus to terminal",
                action: { onJumpToPTY(block.blockId) }
            ) { hovered in
                HStack(spacing: 4) {
                    Text(verbatim: "Jump PTY")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(hovered ? theme.bgHover : theme.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                }
            }
        }
    }

    private func previewCard(for tab: ShellLensTab) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .builtin(.lineage) = tab, let epochs = lineage?.previousAgents, !epochs.isEmpty
            {
                Text(verbatim: "Recorded epochs (\(epochs.count))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(theme.textDim)

                ForEach(epochs) { epoch in
                    HStack(spacing: 9) {
                        Circle()
                            .fill(epoch.current ? theme.statusDone : theme.statusIdle)
                            .frame(width: 7, height: 7)
                        Text(verbatim: epoch.title ?? epoch.sessionId)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.textStrong)
                        Spacer()
                        Text(verbatim: epoch.source)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                    .padding(.vertical, 4)
                }

                Rectangle().fill(theme.border).frame(height: 1)
            } else if case .builtin(.bosun) = tab {
                HStack(spacing: 8) {
                    Text(verbatim: "Voice state:")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textDim)
                    Text(
                        verbatim:
                            "\(voiceCoordinator.placeState.place.label) · \(voiceCoordinator.placeState.mode.label)"
                    )
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textStrong)
                }
                if let latest = voiceCoordinator.captions.last {
                    Text(verbatim: latest.text)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.text)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.bgInput)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                Rectangle().fill(theme.border).frame(height: 1)
            } else if let block, !block.lastWords.isEmpty {
                Text(verbatim: block.lastWords)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.text)
                Rectangle().fill(theme.border).frame(height: 1)
            }

            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textDim)
                Text(
                    verbatim:
                        "Lens Rack slot wired (`LensRackHost`). Ready for `mac-lens` `LensRackView` swap."
                )
                .font(.system(size: 11))
                .foregroundStyle(theme.textDim)
            }

            if isExpanded {
                Text(
                    verbatim:
                        "Expanded overlay active (⌘E) — terminal underneath remains mounted at exact size with zero SIGWINCH."
                )
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(theme.accent)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        }
    }
}
