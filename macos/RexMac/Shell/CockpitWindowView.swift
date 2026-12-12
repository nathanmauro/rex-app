import AppKit
import RexCore
import RexCoreUI
import SwiftUI

/// Root unified macOS cockpit layout hosting:
/// - Left collapsible, resizable Sidebar (`262pt` default, `210...380pt`)
/// - Center Terminal Pane, which absorbs every window resize
/// - Right collapsible, resizable Lens Rack (`480pt` default, `>= 320pt`)
///
/// Widths come from the pure `CockpitLayout.solve`; each divider moves only its own pane.
///
/// INVARIANT O3:
/// When the lens is expanded (`Cmd+E` / `⤢`), the same `LensRackHost` widens into an overlay over
/// the workspace while the underlying `TerminalPaneView` keeps its exact frame, producing ZERO
/// `setFrameSize` calls and ZERO `SIGWINCH` reflows.
struct CockpitWindowView: View {
    @Bindable var store: CockpitStore
    var initialWindowSize: CGSize? = nil

    var body: some View {
        let theme = store.theme

        ZStack {
            GeometryReader { outer in
                let layout = store.layout(forWindowWidth: outer.size.width)

                HStack(spacing: 0) {
                    if layout.showsSidebarDivider {
                        SidebarView(store: store)
                            .frame(width: layout.sidebarWidth)
                            .frame(maxHeight: .infinity)

                        SplitResizeHandle(
                            theme: theme,
                            onDragBegan: {
                                store.beginSidebarDrag()
                            },
                            onDragChanged: { translation in
                                store.updateSidebarDrag(translation: translation)
                            },
                            onDragEnded: {
                                store.endSplitDrag()
                                store.focusCoordinator.returnFocusHome(reason: "sidebar-resize")
                            },
                            onDoubleClick: {
                                store.resetSidebarWidth()
                                store.focusCoordinator.returnFocusHome(reason: "sidebar-reset")
                            }
                        )
                    }

                    // Center + Right workspace ZStack enforcing Invariant O3.
                    workspaceArea(layout: layout, height: outer.size.height, theme: theme)
                        .frame(width: layout.workspaceWidth, height: outer.size.height)
                }
                .onAppear {
                    store.layoutWindowWidth = outer.size.width
                }
                .onChange(of: outer.size.width) { _, width in
                    store.layoutWindowWidth = width
                }
            }
            .ignoresSafeArea(.container, edges: .top)
            .background(theme.bg)

            if store.isQuickJumpPresented {
                QuickJumpPanel(store: store)
                    .transition(.opacity)
                    .zIndex(30)
            }

            if let toast = store.toast {
                VStack {
                    Spacer()
                    toastBanner(toast: toast, theme: theme)
                        .padding(.bottom, 18)
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(40)
            }
        }
        .preferredColorScheme(theme.isLight ? .light : .dark)
        .environment(\.rexTheme, theme)
        .background(
            WindowChromeConfigurator(
                theme: theme,
                isDemo: store.isDemoMode,
                isSidecarMode: store.isSidecarMode,
                sidebarWidth: store.sidebarWidth,
                sidebarCollapsed: store.sidebarCollapsed,
                lensWidth: store.lensWidth,
                initialWindowSize: initialWindowSize,
                onVisibilityChanged: { visible in
                    store.setWindowVisible(visible)
                },
                onRegisterVisibilityProbe: { probe in
                    store.liveWindowVisibilityProbe = probe
                },
                onRegisterSidecarTransition: { handler in
                    store.onRequestWindowSidecarTransition = handler
                }
            )
        )
        .animation(.easeOut(duration: RexMetrics.durFast), value: store.lensMode)
        .animation(.easeOut(duration: RexMetrics.durFast), value: store.isQuickJumpPresented)
        .animation(.easeOut(duration: RexMetrics.durFast), value: store.toast?.id)
        .sheet(
            isPresented: $store.isSearchPresented,
            onDismiss: {
                store.focusCoordinator.returnFocusHome(reason: "search-sheet-dismiss")
            }
        ) {
            CrossSessionSearchSheet(store: store)
                .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(
            isPresented: $store.isNewSessionPresented,
            onDismiss: {
                store.focusCoordinator.returnFocusHome(reason: "new-session-dismiss")
            }
        ) {
            NewSessionSheet(store: store)
                .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(
            isPresented: $store.isSettingsPresented,
            onDismiss: {
                store.focusCoordinator.returnFocusHome(reason: "settings-dismiss")
            }
        ) {
            SettingsView(store: store, showCloseButton: true)
                .frame(width: RexMacApp.settingsSize.width, height: RexMacApp.settingsSize.height)
                .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(
            item: $store.renamingBlock,
            onDismiss: {
                store.focusCoordinator.returnFocusHome(reason: "rename-dismiss")
            }
        ) { block in
            RenameSheet(
                currentTitle: block.title,
                theme: theme,
                onCancel: { store.renamingBlock = nil },
                onSave: { nextTitle in
                    store.renamingBlock = nil
                    store.renameBlock(block.blockId, to: nextTitle)
                }
            )
            .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .sheet(
            item: $store.pendingDestructiveAction,
            onDismiss: {
                store.focusCoordinator.returnFocusHome(reason: "confirm-dismiss")
            }
        ) { action in
            ConfirmActionSheet(
                action: action,
                theme: theme,
                onCancel: { store.pendingDestructiveAction = nil },
                onConfirm: { store.confirmPendingDestructiveAction() }
            )
            .preferredColorScheme(theme.isLight ? .light : .dark)
        }
        .onExitCommand {
            if store.isQuickJumpPresented {
                store.dismissQuickJump()
            } else if store.isLensExpanded {
                store.toggleLensExpanded()
            } else if store.isVoicePopoverPresented {
                store.isVoicePopoverPresented = false
                store.focusCoordinator.returnFocusHome(reason: "esc-voice")
            } else {
                store.focusCoordinator.returnFocusHome(reason: "esc-key")
            }
        }
        .task {
            await store.boot()
        }
    }

    @ViewBuilder
    private func workspaceArea(layout: CockpitLayout, height: CGFloat, theme: RexTheme)
        -> some View
    {
        let isSidecar = store.isSidecarMode
        let isExpanded = !isSidecar && store.isLensExpanded
        let showsRack = isSidecar || isExpanded || layout.lensWidth > 0

        ZStack(alignment: .topTrailing) {
            if store.isTerminalMounted {
                // Base split layer: the terminal frame depends only on `layout`, never on whether
                // the lens overlay is expanded.
                HStack(spacing: 0) {
                    TerminalPaneView(store: store)
                        .frame(width: layout.terminalWidth, height: height)
                        .opacity(isExpanded ? 0.0 : 1.0)
                        .allowsHitTesting(!isExpanded)

                    if layout.showsLensDivider {
                        SplitResizeHandle(
                            theme: theme,
                            onDragBegan: {
                                store.beginLensDrag(effectiveWidth: layout.lensWidth)
                            },
                            onDragChanged: { translation in
                                store.updateLensDrag(
                                    translation: translation,
                                    maxWidth: layout.maxLensWidth
                                )
                            },
                            onDragEnded: {
                                store.endSplitDrag()
                                store.focusCoordinator.returnFocusHome(reason: "lens-resize")
                            },
                            onDoubleClick: {
                                store.resetLensWidth()
                                store.focusCoordinator.returnFocusHome(reason: "lens-reset")
                            }
                        )
                        .opacity(isExpanded ? 0.0 : 1.0)
                        .allowsHitTesting(!isExpanded)

                        Color.clear
                            .frame(width: layout.lensWidth, height: height)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: layout.workspaceWidth, height: height, alignment: .leading)
            }

            // ONE persistent rack: docked, expanded, and sidecar differ only in width and zIndex,
            // so toggles never remount WebViews or lose native lens state.
            if showsRack {
                makeLensRackHost(isExpanded: isExpanded, layout: layout)
                    .environment(
                        \.rexTrafficLightInset,
                        layout.lensLeadingTrafficLightInset(isExpanded: isExpanded)
                    )
                    .environment(\.rexSplitDragging, store.isSplitDragging)
                    .frame(
                        width: (isSidecar || isExpanded) ? layout.workspaceWidth : layout.lensWidth,
                        height: height
                    )
                    .background(theme.bg)
                    .zIndex(isExpanded ? 10 : 1)
            }
        }
    }

    private func makeLensRackHost(isExpanded: Bool, layout: CockpitLayout) -> some View {
        LensRackHost(
            store: store,
            isExpanded: isExpanded,
            showsSidebarRestoreButton: store.isSidecarMode && !layout.showsSidebarDivider,
            canAcceptWebViewFocus: {
                store.focusCoordinator.canAcceptWebViewFocus()
            },
            onReturnFocusToTerminal: {
                store.focusCoordinator.returnFocusHome(reason: "lens-rack")
            },
            onToggleExpand: {
                store.toggleLensExpanded()
            },
            onToggleCollapse: {
                store.toggleLensCollapsed()
            },
            onToggleSidebar: {
                store.toggleSidebar()
            },
            onToggleSidecar: {
                store.toggleSidecarMode()
            },
            onToggleFollowFocus: {
                store.toggleFollowFocus()
            },
            onJumpToPTY: { blockId in
                store.jumpToPTY(blockId: blockId)
            },
            onOpenURL: { url in
                store.openExternalURL(url)
            }
        )
    }

    private func toastBanner(toast: ToastMessage, theme: RexTheme) -> some View {
        HStack(spacing: 7) {
            Image(
                systemName: toast.isError
                    ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
            )
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(toast.isError ? theme.statusError : theme.statusDone)

            Text(verbatim: toast.text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textStrong)
                .lineLimit(1)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(theme.bgElevated.opacity(0.96))
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    toast.isError ? theme.statusError.opacity(0.5) : theme.borderStrong,
                    lineWidth: 1
                )
        }
        .shadow(color: .black.opacity(theme.isLight ? 0.14 : 0.45), radius: 14, y: 5)
    }
}

/// Configures the hosting `NSWindow` and reports its visibility.
///
/// One-time chrome is applied when the view joins a window; the background is re-applied only
/// when the theme id changes. Appearance comes from `.preferredColorScheme` alone (a second
/// writer here could loop layout invalidation).
private struct WindowChromeConfigurator: NSViewRepresentable {
    let theme: RexTheme
    let isDemo: Bool
    let isSidecarMode: Bool
    let sidebarWidth: CGFloat
    let sidebarCollapsed: Bool
    let lensWidth: CGFloat
    let initialWindowSize: CGSize?
    let onVisibilityChanged: (Bool) -> Void
    let onRegisterVisibilityProbe: ((() -> Bool)?) -> Void
    let onRegisterSidecarTransition: (((Bool, CGFloat?) -> Void)?) -> Void

    func makeNSView(context: Context) -> WindowChromeView {
        let view = WindowChromeView()
        view.isDemo = isDemo
        view.isSidecarMode = isSidecarMode
        view.sidebarWidth = sidebarWidth
        view.sidebarCollapsed = sidebarCollapsed
        view.lensWidth = lensWidth
        view.initialWindowSize = initialWindowSize
        view.onVisibilityChanged = onVisibilityChanged
        view.onRegisterVisibilityProbe = onRegisterVisibilityProbe
        view.onRegisterSidecarTransition = onRegisterSidecarTransition
        view.apply(theme: theme)
        return view
    }

    func updateNSView(_ nsView: WindowChromeView, context: Context) {
        nsView.sidebarWidth = sidebarWidth
        nsView.sidebarCollapsed = sidebarCollapsed
        nsView.lensWidth = lensWidth
        nsView.onVisibilityChanged = onVisibilityChanged
        nsView.onRegisterVisibilityProbe = onRegisterVisibilityProbe
        nsView.onRegisterSidecarTransition = onRegisterSidecarTransition
        nsView.applySidecarMinWidth(isSidecarMode: isSidecarMode)
        nsView.apply(theme: theme)
    }

    static func dismantleNSView(_ nsView: WindowChromeView, coordinator: ()) {
        nsView.onRegisterVisibilityProbe?(nil)
        nsView.onRegisterSidecarTransition?(nil)
        nsView.stopObserving()
    }
}

final class WindowChromeView: NSView {
    var isDemo = false
    var isSidecarMode = false
    var sidebarWidth: CGFloat = CockpitLayout.defaultSidebarWidth
    var sidebarCollapsed = false
    var lensWidth: CGFloat = CockpitLayout.defaultLensWidth
    var initialWindowSize: CGSize?
    var onVisibilityChanged: ((Bool) -> Void)?
    var onRegisterVisibilityProbe: (((() -> Bool)?) -> Void)?
    var onRegisterSidecarTransition: ((((Bool, CGFloat?) -> Void)?) -> Void)?

    private var appliedThemeID: RexThemeID?
    private var appliedSidecarMinWidth: CGFloat?
    private var pendingTheme: RexTheme?
    private weak var observedWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var hasReportedVisible = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, window !== observedWindow else {
            return
        }
        configureOnce(window)
        observe(window)
        onRegisterVisibilityProbe? { [weak window] in
            guard let window else {
                return false
            }
            return Self.computeVisible(window)
        }
        onRegisterSidecarTransition? { [weak self] entering, restoreWidth in
            self?.performSidecarTransition(entering: entering, restoreWidth: restoreWidth)
        }
        if let pendingTheme {
            apply(theme: pendingTheme)
        }
        // Defer the initial occlusion check until after SwiftUI finishes ordering the window
        // front; synchronous checks in `viewDidMoveToWindow` read `occlusionState == []`.
        DispatchQueue.main.async { [weak self] in
            self?.reportVisibility()
        }
    }

    func applySidecarMinWidth(isSidecarMode nextSidecar: Bool) {
        isSidecarMode = nextSidecar
        guard let window else {
            return
        }
        let targetMin = nextSidecar ? CockpitLayout.sidecarMinWidth : CockpitLayout.windowMinWidth
        guard appliedSidecarMinWidth != targetMin || abs(window.minSize.width - targetMin) > 0.5
        else {
            return
        }
        appliedSidecarMinWidth = targetMin
        window.minSize = NSSize(width: targetMin, height: CockpitLayout.windowMinHeight)
    }

    func performSidecarTransition(entering: Bool, restoreWidth: CGFloat?) {
        guard let window else {
            return
        }
        var frame = window.frame
        let visibleFrame = window.screen?.visibleFrame

        if entering {
            applySidecarMinWidth(isSidecarMode: true)
            let targetWidth = CockpitLayout.sidecarTargetWidth(
                sidebarWidth: sidebarWidth,
                sidebarCollapsed: sidebarCollapsed,
                lensWidth: lensWidth
            )
            let clampedWidth = visibleFrame.map { min($0.width, targetWidth) } ?? targetWidth
            frame.size.width = max(CockpitLayout.sidecarMinWidth, clampedWidth)
            window.setFrame(frame, display: true, animate: true)
            return
        }

        let targetWidth = CockpitLayout.restoredCockpitWidth(savedWidth: restoreWidth)
        if let visibleFrame {
            let clampedWidth = min(visibleFrame.width, targetWidth)
            frame.size.width = max(CockpitLayout.windowMinWidth, clampedWidth)
            if frame.maxX > visibleFrame.maxX {
                frame.origin.x = max(visibleFrame.minX, visibleFrame.maxX - frame.size.width)
            }
        } else {
            frame.size.width = targetWidth
        }
        window.setFrame(frame, display: true, animate: false)
        applySidecarMinWidth(isSidecarMode: false)
    }

    func apply(theme: RexTheme) {
        guard let window else {
            pendingTheme = theme
            return
        }
        pendingTheme = nil
        guard appliedThemeID != theme.id else {
            return
        }
        appliedThemeID = theme.id
        window.backgroundColor = theme.termBgRGB.nsColor
    }

    func stopObserving() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        observedWindow = nil
        hasReportedVisible = false
    }

    private func configureOnce(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = false
        let initialMinWidth =
            isSidecarMode ? CockpitLayout.sidecarMinWidth : CockpitLayout.windowMinWidth
        appliedSidecarMinWidth = initialMinWidth
        window.minSize = NSSize(
            width: initialMinWidth,
            height: CockpitLayout.windowMinHeight
        )
        if let initialWindowSize {
            let clamped = NSSize(
                width: max(initialMinWidth, initialWindowSize.width),
                height: max(CockpitLayout.windowMinHeight, initialWindowSize.height)
            )
            window.setContentSize(clamped)
        } else if !isDemo {
            window.setFrameAutosaveName(CockpitWindowID.live)
        }
        if isDemo {
            // Demo windows never restore or persist state into the live app's domain.
            window.isRestorable = false
        }
    }

    private func observe(_ window: NSWindow) {
        stopObserving()
        observedWindow = window
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didExposeNotification,
            NSWindow.willMiniaturizeNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: window, queue: .main) {
                [weak self] note in
                let minimizing = note.name == NSWindow.willMiniaturizeNotification
                MainActor.assumeIsolated {
                    self?.reportVisibility(forceHidden: minimizing)
                }
            }
            observers.append(token)
        }
    }

    private static func computeVisible(_ window: NSWindow, forceHidden: Bool = false) -> Bool {
        !forceHidden && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// Occluded covers minimized windows, windows on another Space, and fully covered windows.
    /// Key status is deliberately ignored: resign-key must not release the PTY.
    private func reportVisibility(forceHidden: Bool = false) {
        guard let window = observedWindow else {
            return
        }
        let visible = Self.computeVisible(window, forceHidden: forceHidden)
        if visible {
            hasReportedVisible = true
            onVisibilityChanged?(true)
            return
        }
        // Do not start a hidden-release debounce before the window has ever been ordered on screen.
        guard forceHidden || window.isMiniaturized || hasReportedVisible || window.isVisible else {
            return
        }
        onVisibilityChanged?(false)
    }
}
