import AppKit
import RexCore
import RexCoreUI
import RexVoice
import SwiftUI

/// Right-hand tabbed Lens Rack matching Reference Screenshot 2 (`[icon Title ×] [+] ... [⤢] [◫]`).
/// Completely standalone: zero references to `CockpitStore` or `mac-shell` private types.
public struct LensRackView: View {
    public let store: LensStore
    public let block: BlockSummary?
    public let theme: RexTheme
    public let isExpanded: Bool
    public let isSidecarMode: Bool
    public let isFollowFocusEnabled: Bool
    public let showsSidebarRestoreButton: Bool
    public let voiceCoordinator: VoiceCoordinator
    public let canAcceptWebViewFocus: () -> Bool
    public let onToggleExpand: () -> Void
    public let onToggleCollapse: () -> Void
    public let onToggleSidebar: (() -> Void)?
    public let onToggleSidecar: (() -> Void)?
    public let onToggleFollowFocus: (() -> Void)?
    public let onJumpToPTY: (String) -> Void
    public let onReturnFocusToTerminal: () -> Void
    public let onOpenURL: (URL) -> Void
    public let onWebViewMouseDown: (() -> Void)?
    public let leadingTrafficLightInset: CGFloat
    /// Frozen demo clock for relative timestamps; `nil` uses wall-clock time.
    public let referenceDate: Date?

    @State private var showAddPopover = false
    @State private var hoveredTabId: String?

    public init(
        store: LensStore,
        block: BlockSummary?,
        theme: RexTheme,
        isExpanded: Bool,
        isSidecarMode: Bool = false,
        isFollowFocusEnabled: Bool = false,
        showsSidebarRestoreButton: Bool = false,
        voiceCoordinator: VoiceCoordinator,
        canAcceptWebViewFocus: @escaping () -> Bool,
        onToggleExpand: @escaping () -> Void,
        onToggleCollapse: @escaping () -> Void,
        onToggleSidebar: (() -> Void)? = nil,
        onToggleSidecar: (() -> Void)? = nil,
        onToggleFollowFocus: (() -> Void)? = nil,
        onJumpToPTY: @escaping (String) -> Void,
        onReturnFocusToTerminal: @escaping () -> Void,
        onOpenURL: @escaping (URL) -> Void,
        onWebViewMouseDown: (() -> Void)? = nil,
        leadingTrafficLightInset: CGFloat = 0,
        referenceDate: Date? = nil
    ) {
        self.store = store
        self.block = block
        self.theme = theme
        self.isExpanded = isExpanded
        self.isSidecarMode = isSidecarMode
        self.isFollowFocusEnabled = isFollowFocusEnabled
        self.showsSidebarRestoreButton = showsSidebarRestoreButton
        self.voiceCoordinator = voiceCoordinator
        self.canAcceptWebViewFocus = canAcceptWebViewFocus
        self.onToggleExpand = onToggleExpand
        self.onToggleCollapse = onToggleCollapse
        self.onToggleSidebar = onToggleSidebar
        self.onToggleSidecar = onToggleSidecar
        self.onToggleFollowFocus = onToggleFollowFocus
        self.onJumpToPTY = onJumpToPTY
        self.onReturnFocusToTerminal = onReturnFocusToTerminal
        self.onOpenURL = onOpenURL
        self.onWebViewMouseDown = onWebViewMouseDown
        self.leadingTrafficLightInset = leadingTrafficLightInset
        self.referenceDate = referenceDate
    }

    private var currentBlockId: String {
        block?.blockId ?? ""
    }

    private var tabs: [LensTab] {
        guard let block else { return LensTab.defaultTabs }
        return store.tabs(for: block.blockId)
    }

    private var activeTab: LensTab {
        guard let block else { return .builtin(.lineage) }
        return store.activeTab(for: block.blockId)
    }

    public var body: some View {
        VStack(spacing: 0) {
            tabBar

            ZStack(alignment: .bottom) {
                rackBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let banner = store.statusBanner, !banner.isEmpty {
                    toastBanner(banner)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .padding(.bottom, 12)
                }
            }
        }
        .background(theme.bgPanel)
        .onChange(of: block?.blockId, initial: true) { oldId, newId in
            if let oldId, oldId != newId {
                store.deactivateBlock(oldId)
            }
            if let newId {
                store.activateBlock(newId)
            }
        }
        .onChange(of: store.statusBanner) { _, next in
            guard let next, !next.isEmpty else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.2))
                if store.statusBanner == next {
                    store.statusBanner = nil
                }
            }
        }
    }

    // MARK: - Pill Tab Bar (Reference Screenshot 2)

    /// Same height, background and overlaid hairline as `TerminalHeaderBar`, so the two bars and
    /// their bottom borders line up across the split.
    private var tabBar: some View {
        HStack(spacing: 6) {
            if leadingTrafficLightInset > 0 {
                Spacer()
                    .frame(width: leadingTrafficLightInset)
            }

            if showsSidebarRestoreButton, let onToggleSidebar {
                headerIconButton(
                    systemImage: "sidebar.left",
                    tooltip: "Show Sidebar (⌃⌘S)",
                    isActive: false,
                    action: onToggleSidebar
                )
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tabs) { tab in
                            tabPill(tab)
                                .id(tab.id)
                        }

                        if !isSidecarMode {
                            addTabButton
                        }
                    }
                    .padding(.vertical, 5)
                    .padding(.horizontal, 2)
                }
                .mask {
                    HStack(spacing: 0) {
                        LinearGradient(
                            colors: [.clear, .black],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 8)
                        Color.black
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 8)
                    }
                }
                .onAppear {
                    let target = activeTab.id
                    DispatchQueue.main.async {
                        proxy.scrollTo(target)
                    }
                }
                .onChange(of: activeTab.id, initial: true) { _, activeId in
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(activeId)
                    }
                }
            }

            Spacer(minLength: 2)

            if isSidecarMode {
                addTabButton
            }

            HStack(spacing: 4) {
                if isSidecarMode, let onToggleFollowFocus {
                    Button(action: onToggleFollowFocus) {
                        HStack(spacing: 4) {
                            Image(systemName: isFollowFocusEnabled ? "eye.fill" : "eye.slash")
                                .font(.system(size: 10, weight: .semibold))
                            Text(verbatim: "Follow")
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isFollowFocusEnabled ? theme.accent : theme.textDim)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(isFollowFocusEnabled ? theme.accentTint : theme.bgElevated)
                        .clipShape(Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    isFollowFocusEnabled
                                        ? theme.accent.opacity(0.45) : theme.border,
                                    lineWidth: 1
                                )
                        }
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(
                        isFollowFocusEnabled
                            ? "Following active Rex/Herdr pane focus (click to pause)"
                            : "Follow active Rex/Herdr pane focus"
                    )
                }

                if let onToggleSidecar {
                    headerIconButton(
                        systemImage: isSidecarMode
                            ? "rectangle.split.2x1"
                            : "rectangle.righthalf.inset.filled",
                        tooltip: isSidecarMode
                            ? "Exit Sidecar Mode (⌘⇧L)"
                            : "Sidecar Mode — Hide Terminal (⌘⇧L)",
                        isActive: isSidecarMode,
                        action: onToggleSidecar
                    )
                }

                if !isSidecarMode {
                    headerIconButton(
                        systemImage: isExpanded
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        tooltip: isExpanded
                            ? "Restore Lens Rack (⌘E)" : "Expand Lens Overlay (⌘E)",
                        isActive: isExpanded,
                        action: onToggleExpand
                    )

                    headerIconButton(
                        systemImage: "sidebar.right",
                        tooltip: "Collapse Lens Rack (⌘\\)",
                        isActive: false,
                        action: onToggleCollapse
                    )
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: TerminalHeaderBar.height)
        .background(theme.bgPanel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
        }
    }

    private func tabPill(_ tab: LensTab) -> some View {
        let isActive = tab == activeTab
        let isHovered = hoveredTabId == tab.id
        let canClose = tabs.count > 1 && block != nil

        return HStack(spacing: 6) {
            if case .stage(let agentId, _, let verdict, _) = tab {
                Circle()
                    .fill(verdictColor(stageTone(agentId: agentId, pinnedVerdict: verdict)))
                    .frame(width: 6, height: 6)
            } else {
                Image(systemName: tab.systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
            }

            CappedWidthLayout(maxWidth: isSidecarMode ? 120 : 160) {
                Text(verbatim: tab.title)
                    .font(
                        .system(
                            size: isSidecarMode ? 11.5 : 12,
                            weight: isActive ? .semibold : .medium
                        )
                    )
                    .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(tab.title)

            if canClose {
                Button {
                    if let block {
                        store.closeTab(tab, for: block.blockId)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 15, height: 15)
                        .background(
                            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                .fill(isHovered ? theme.bgHover : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .opacity(isActive || isHovered ? 0.9 : 0.0)
                .allowsHitTesting(isActive || isHovered)
                .help("Close \(tab.title)")
            }
        }
        .padding(.leading, isSidecarMode ? 7 : 9)
        .padding(.trailing, canClose ? (isSidecarMode ? 4 : 5) : (isSidecarMode ? 7 : 9))
        .frame(height: 27)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    isActive
                        ? theme.bgElevated : (isHovered ? theme.bgHover.opacity(0.65) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isActive ? theme.borderStrong : Color.clear,
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture {
            if let block {
                store.selectTab(tab, for: block.blockId)
            }
        }
        .background(
            MiddleClickCatcher {
                if canClose, let block {
                    store.closeTab(tab, for: block.blockId)
                }
            }
        )
        .onHover { hovering in
            hoveredTabId = hovering ? tab.id : (hoveredTabId == tab.id ? nil : hoveredTabId)
        }
    }

    private var addTabButton: some View {
        Button {
            showAddPopover.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textDim)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(showAddPopover ? theme.bgHover : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("Open a Lens tab")
        .popover(isPresented: $showAddPopover, arrowEdge: .bottom) {
            addLensPopover
        }
    }

    private var addLensPopover: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "Open Lens")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textDim)
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 4)

            ForEach(BuiltinLensKind.allCases) { kind in
                let isOpen = tabs.contains(.builtin(kind))
                Button {
                    showAddPopover = false
                    if let block {
                        store.openBuiltin(kind, for: block.blockId)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: kind.systemImage)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isOpen ? theme.accent : theme.text)
                            .frame(width: 18)
                            .padding(.top, 2)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(verbatim: kind.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(theme.textStrong)
                                Spacer(minLength: 6)
                                if isOpen {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(theme.accent)
                                }
                            }
                            Text(verbatim: kind.shortDescription)
                                .font(.system(size: 11))
                                .foregroundStyle(theme.textDim)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(width: 280, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(.vertical, 4)
        .background(theme.bgElevated)
    }

    private func headerIconButton(
        systemImage: String,
        tooltip: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? theme.bgElevated : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(tooltip)
    }

    // MARK: - Body Switcher (single persistent WKWebView for web tabs)

    @ViewBuilder
    private var rackBody: some View {
        if let block {
            ZStack {
                // Keep the single pooled WKWebView mounted cleanly when showing web lenses.
                if activeTab.usesWebView {
                    LensWebView(
                        store: store,
                        block: block,
                        theme: theme,
                        renderRevision: store.webRenderRevision,
                        canAcceptFocus: canAcceptWebViewFocus,
                        onUserMouseDown: onWebViewMouseDown,
                        onReturnFocusToTerminal: onReturnFocusToTerminal,
                        onJumpToPTY: onJumpToPTY,
                        onOpenURL: onOpenURL
                    )
                }

                // `.id(blockId)` resets native lens @State on pane switch, so an armed Bosun
                // "Stop Agent" or a Commands filter never carries over to the newly selected pane.
                switch activeTab {
                case .builtin(.lineage):
                    LineageLensView(store: store, block: block, theme: theme)
                        .id(block.blockId)
                case .builtin(.commands):
                    CommandsLensView(
                        store: store,
                        block: block,
                        theme: theme,
                        onJumpToPTY: onJumpToPTY,
                        onReturnFocusToTerminal: onReturnFocusToTerminal
                    )
                    .id(block.blockId)
                case .builtin(.bosun):
                    BosunLensView(
                        voiceCoordinator: voiceCoordinator,
                        block: block,
                        theme: theme,
                        referenceDate: referenceDate
                    )
                    .id(block.blockId)
                case .builtin(.changes), .builtin(.transcript), .stage:
                    EmptyView()
                }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 22))
                    .foregroundStyle(theme.textDim.opacity(0.6))
                Text(verbatim: "No pane selected")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
                Text(
                    verbatim:
                        "Choose a session pane to inspect lineage, changes, transcripts, commands, or Bosun voice."
                )
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textDim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            }
            .padding(24)
        }
    }

    private func toastBanner(_ message: String) -> some View {
        Text(verbatim: message)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(theme.textStrong)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(theme.bgElevated)
                    .shadow(color: Color.black.opacity(0.35), radius: 8, y: 3)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(theme.borderStrong, lineWidth: 1)
            )
    }

    /// Live tone from cached lineage, so a pinned tab's dot follows the stage after it was opened.
    private func stageTone(agentId: String, pinnedVerdict: String?) -> LensFormatting.VerdictTone {
        guard let block else {
            return LensFormatting.verdictTone(status: "done", verdict: pinnedVerdict)
        }
        let meta = store.stageMetadata(agentId: agentId, for: block.blockId)
        guard let stage = meta.stage else {
            return LensFormatting.verdictTone(
                status: "done", verdict: meta.verdict ?? pinnedVerdict)
        }
        let parsedVerdict = stage.summary.flatMap { LineageSummaryParser.parse($0).verdict }
        return LensFormatting.verdictTone(
            status: stage.status,
            verdict: stage.verdict ?? parsedVerdict ?? pinnedVerdict
        )
    }

    private func verdictColor(_ tone: LensFormatting.VerdictTone) -> Color {
        switch tone {
        case .pass: theme.statusDone
        case .warning, .running: theme.statusWorking
        case .failure: theme.statusError
        case .neutral: theme.statusIdle
        }
    }
}

// MARK: - Capped Width

/// Proposes at most `maxWidth` to its child even under an unspecified (scroll view) proposal, so
/// long titles truncate instead of overflowing the way `.frame(maxWidth:)` lets them.
struct CappedWidthLayout: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else {
            return .zero
        }
        let width = min(proposal.width ?? maxWidth, maxWidth)
        return child.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

// MARK: - Non-Focusing Middle-Click Tab Closer

private struct MiddleClickCatcher: NSViewRepresentable {
    let onMiddleClick: () -> Void

    func makeNSView(context: Context) -> MiddleClickNSView {
        let view = MiddleClickNSView()
        view.onMiddleClick = onMiddleClick
        return view
    }

    func updateNSView(_ nsView: MiddleClickNSView, context: Context) {
        nsView.onMiddleClick = onMiddleClick
    }
}

private final class MiddleClickNSView: NSView {
    var onMiddleClick: (() -> Void)?
    private var monitor: Any?

    override var acceptsFirstResponder: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeMonitor()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { [weak self] event in
            guard let self,
                event.buttonNumber == 2,
                let win = self.window,
                event.window === win
            else {
                return event
            }
            let local = self.convert(event.locationInWindow, from: nil)
            if self.bounds.contains(local) {
                self.onMiddleClick?()
                return nil
            }
            return event
        }
    }

    override func removeFromSuperview() {
        removeMonitor()
        super.removeFromSuperview()
    }

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
