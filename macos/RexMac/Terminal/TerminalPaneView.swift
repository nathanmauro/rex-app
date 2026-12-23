import AppKit
import RexCore
import RexCoreUI
import RexTerminalKit
import SwiftUI

/// Center terminal workspace pane combining `TerminalHeaderBar`, the server-authoritative
/// `TerminalGridContainerView`, and floating overlays (`Jump to latest ↓` pill & fixed-height
/// bottom-docked `TerminalPromptOverlay`) that never reduce PTY height.
struct TerminalPaneView: View {
    @Bindable var store: CockpitStore

    @State private var isLineagePopoverPresented = false

    var body: some View {
        let theme = store.theme

        VStack(spacing: 0) {
            if let block = store.selectedBlock, let controller = store.activeTerminalController {
                TerminalHeaderBar(
                    block: block,
                    hostName: store.hostName,
                    lineage: store.lineage(for: block.blockId),
                    preferredEditor: store.preferredEditor,
                    intent: controller.intent,
                    role: controller.role,
                    fidelity: controller.fidelity,
                    grid: controller.grid,
                    ownerDisplayName: controller.ownerDisplayName,
                    sidebarCollapsed: store.sidebarCollapsed,
                    lensCollapsed: !store.isLensShown,
                    theme: theme,
                    isLineagePopoverPresented: $isLineagePopoverPresented,
                    onToggleSidebar: { store.toggleSidebar() },
                    onSelectIntent: { store.setOwnershipIntent($0, for: block.blockId) },
                    onFitHere: { store.fitHere(blockId: block.blockId) },
                    onResync: { store.resyncActiveTerminal() },
                    onSplitRight: { store.splitBlock(block.blockId, direction: "right") },
                    onSplitDown: { store.splitBlock(block.blockId, direction: "down") },
                    onShowInRexApp: { store.showInRexApp(blockId: block.blockId) },
                    onToggleSidecar: { store.toggleSidecarMode() },
                    onToggleLensRack: { store.toggleLensCollapsed() },
                    onSelectEditor: { store.preferredEditor = $0 },
                    onOpenInEditor: { editor in
                        editor.openDirectory(block.cwd)
                    },
                    onRevealInFinder: {
                        PreferredEditor.revealDirectory(block.cwd)
                    },
                    onCopyWorktreePath: {
                        PreferredEditor.copyToPasteboard(block.cwd)
                        store.showToast("Copied \(block.cwd)")
                    },
                    onOpenChangesTab: {
                        store.openLens(.changes)
                    },
                    onOpenLineageTab: {
                        store.openLens(.lineage)
                    },
                    onOpenTranscriptTab: {
                        store.openLens(.transcript)
                    },
                    onRefreshLineage: {
                        store.refreshLineage(for: block.blockId)
                    },
                    onSelectEpoch: { epoch in
                        store.openLineageEpoch(epoch)
                    },
                    onReturnFocusHome: {
                        store.focusCoordinator.returnFocusHome(reason: "header-action")
                    }
                )
                .onChange(of: isLineagePopoverPresented) { _, presented in
                    if presented {
                        store.ensureLineageLoaded(for: block.blockId)
                    }
                }

                // ZStack keeps floating overlays from ever shrinking PTY height (zero SIGWINCH).
                ZStack {
                    TerminalGridRepresentable(
                        surface: controller.surface,
                        hairlineColor: NSColor(theme.border),
                        showsGuestHairlines: controller.role != .driver,
                        isExternalLiveResizing: store.isSplitDragging,
                        isObscured: store.isTerminalObscured,
                        focusCoordinator: store.focusCoordinator,
                        onCapacityChanged: { capacity in
                            store.handleTerminalCapacityChanged(capacity, for: block.blockId)
                        },
                        onLiveResizeChanged: { active in
                            controller.setLiveResizing(active)
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let reason = controller.closedReason {
                        VStack {
                            Spacer()
                            HStack {
                                closedBadge(reason: reason, theme: theme)
                                Spacer()
                            }
                        }
                        .padding(14)
                        .allowsHitTesting(false)
                    } else if let exitCode = controller.endedExitCode {
                        VStack {
                            Spacer()
                            HStack {
                                exitBadge(exitCode: exitCode, theme: theme)
                                Spacer()
                            }
                        }
                        .padding(14)
                        .allowsHitTesting(false)
                    }

                    if controller.isUserScrolledBack,
                        store.hasMoreHistoryByBlock[block.blockId] == true
                    {
                        VStack {
                            loadEarlierPill(theme: theme) {
                                store.loadEarlierHistory(for: block.blockId)
                                store.focusCoordinator.returnFocusHome(reason: "load-earlier")
                            }
                            Spacer()
                        }
                        .padding(.top, 10)
                    }

                    if controller.isUserScrolledBack {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                jumpToLatestPill(theme: theme) {
                                    controller.scrollToBottom()
                                    store.focusCoordinator.returnFocusHome(reason: "jump-latest")
                                }
                            }
                        }
                        .padding(.trailing, 16)
                        .padding(
                            .bottom,
                            block.state == .blocked && block.prompt != nil ? 210 : 16
                        )
                    }

                    if block.state == .blocked, let prompt = block.prompt {
                        VStack {
                            Spacer(minLength: 0)
                            TerminalPromptOverlay(
                                prompt: prompt,
                                theme: theme,
                                isSubmitting: store.submittingPromptBlockId == block.blockId,
                                onAnswer: { option, confirmed in
                                    store.answerPrompt(
                                        blockId: block.blockId,
                                        prompt: prompt,
                                        option: option,
                                        confirmed: confirmed
                                    )
                                },
                                onDismissFocus: {
                                    store.focusCoordinator.returnFocusHome(reason: "prompt-answer")
                                }
                            )
                            .frame(maxWidth: 560)
                            .padding(.horizontal, 18)
                            .padding(.bottom, 16)
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                // Follows the server `.theme` too, so the padding never frames the grid in a box.
                .background(controller.terminalBackground.color)
                .clipped()
            } else {
                emptyTerminalState(theme: theme)
            }
        }
        .background(store.activeTerminalController?.terminalBackground.color ?? theme.termBg)
        .onChange(of: store.selectedBlockId) { _, _ in
            isLineagePopoverPresented = false
        }
    }

    private func loadEarlierPill(
        theme: RexTheme,
        action: @escaping () -> Void
    ) -> some View {
        NonFocusingButton(
            help: "Load earlier terminal history",
            action: action
        ) { hovered in
            HStack(spacing: 5) {
                Text(verbatim: "↑")
                    .font(.system(size: 11, weight: .bold))
                Text(verbatim: "Load earlier")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(theme.textStrong)
            .padding(.horizontal, 10)
            .frame(height: 25)
            .background(hovered ? theme.bgHover : theme.bgElevated.opacity(0.95))
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(theme.borderStrong, lineWidth: 1)
            }
            .shadow(color: .black.opacity(theme.isLight ? 0.12 : 0.35), radius: 8, y: 3)
        }
    }

    private func jumpToLatestPill(
        theme: RexTheme,
        action: @escaping () -> Void
    ) -> some View {
        NonFocusingButton(
            help: "Scroll back to live terminal output",
            action: action
        ) { hovered in
            HStack(spacing: 5) {
                Text(verbatim: "Jump to latest")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(verbatim: "↓")
                    .font(.system(size: 11.5, weight: .bold))
            }
            .foregroundStyle(theme.textStrong)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(hovered ? theme.bgHover : theme.bgElevated.opacity(0.95))
            .clipShape(Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(theme.accent.opacity(hovered ? 0.9 : 0.55), lineWidth: 1)
            }
            .shadow(color: .black.opacity(theme.isLight ? 0.14 : 0.4), radius: 10, y: 4)
        }
    }

    private func exitBadge(exitCode: Int, theme: RexTheme) -> some View {
        let isClean = exitCode == 0
        let fg = isClean ? theme.statusDone : theme.statusError
        let bg = isClean ? theme.statusDoneTint : theme.statusErrorTint
        return HStack(spacing: 6) {
            Circle()
                .fill(fg)
                .frame(width: 6, height: 6)
            Text(verbatim: "Process exited (\(exitCode))")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(fg)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(bg)
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .strokeBorder(fg.opacity(0.4), lineWidth: 1)
        }
    }

    private func closedBadge(reason: String, theme: RexTheme) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(theme.textDim)
                .frame(width: 6, height: 6)
            Text(verbatim: "Pane closed")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.textDim)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(theme.bgElevated.opacity(0.95))
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .strokeBorder(theme.border, lineWidth: 1)
        }
        .help("The server closed this pane (\(reason)); it will not reconnect.")
    }

    private func emptyTerminalState(theme: RexTheme) -> some View {
        VStack(spacing: 0) {
            HStack {
                if store.sidebarCollapsed {
                    Spacer().frame(width: 68)
                    NonFocusingButton(
                        help: "Show Sidebar (⌃⌘S)",
                        action: { store.toggleSidebar() }
                    ) { hovered in
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                            .frame(width: 25, height: 24)
                            .background(hovered ? theme.bgHover : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                Spacer()
                NonFocusingButton(
                    help: "Sidecar Mode — Hide Terminal (⌘⇧L)",
                    action: { store.toggleSidecarMode() }
                ) { hovered in
                    Image(systemName: "rectangle.righthalf.inset.filled")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                        .frame(width: 25, height: 24)
                        .background(hovered ? theme.bgHover : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                if !store.isLensShown {
                    NonFocusingButton(
                        help: "Show Lens Rack (⌘\\)",
                        action: { store.toggleLensCollapsed() }
                    ) { hovered in
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                            .frame(width: 25, height: 24)
                            .background(hovered ? theme.bgHover : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: TerminalHeaderBar.height)
            .background(theme.bgPanel)
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.border).frame(height: 1)
            }

            Spacer()

            VStack(spacing: 12) {
                Image(systemName: "terminal")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(theme.textDim)

                Text(verbatim: "No session selected")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(theme.textStrong)

                Text(verbatim: "Select a pane from the sidebar or press ⌘N to start a new session.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textDim)

                HStack(spacing: 10) {
                    NonFocusingButton(action: { store.presentNewSessionSheet() }) { hovered in
                        Label("New Session", systemImage: "plus")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.primaryText)
                            .padding(.horizontal, 14)
                            .frame(height: 30)
                            .background(theme.primary.opacity(hovered ? 0.9 : 1.0))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if !store.isDemoMode {
                        NonFocusingButton(action: { store.switchToDemoMode() }) { hovered in
                            Text(verbatim: "Open Demo Workspace")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(theme.textStrong)
                                .padding(.horizontal, 14)
                                .frame(height: 30)
                                .background(hovered ? theme.bgHover : theme.bgElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(theme.borderStrong, lineWidth: 1)
                                }
                        }
                    }
                }
                .padding(.top, 4)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TerminalGridRepresentable: NSViewRepresentable {
    let surface: SwiftTermSurface
    let hairlineColor: NSColor
    let showsGuestHairlines: Bool
    let isExternalLiveResizing: Bool
    let isObscured: Bool
    let focusCoordinator: FocusCoordinator
    let onCapacityChanged: (TerminalGrid) -> Void
    let onLiveResizeChanged: (Bool) -> Void

    func makeNSView(context: Context) -> TerminalGridContainerView {
        let container = TerminalGridContainerView()
        container.setHairlineColor(hairlineColor)
        container.setShowsGuestHairlines(showsGuestHairlines)
        container.onCapacityChanged = onCapacityChanged
        container.onLiveResizeChanged = onLiveResizeChanged
        container.onBackgroundClick = {
            focusCoordinator.returnFocusHome(reason: "terminal-bg-click")
        }
        container.notifyExternalLiveResize(isExternalLiveResizing)
        container.notifyObscured(isObscured)
        container.attach(surface: surface)
        focusCoordinator.registerHomeResponder(surface.platformView)
        return container
    }

    func updateNSView(_ nsView: TerminalGridContainerView, context: Context) {
        nsView.setHairlineColor(hairlineColor)
        nsView.setShowsGuestHairlines(showsGuestHairlines)
        nsView.onCapacityChanged = onCapacityChanged
        nsView.onLiveResizeChanged = onLiveResizeChanged
        // Each source toggles only its own bit (§5 #1), so these never clear a window resize.
        nsView.notifyExternalLiveResize(isExternalLiveResizing)
        nsView.notifyObscured(isObscured)
        nsView.attach(surface: surface)
        focusCoordinator.registerHomeResponder(surface.platformView)
    }
}
