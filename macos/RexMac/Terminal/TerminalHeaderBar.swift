import RexCore
import RexCoreUI
import RexTerminalKit
import SwiftUI

/// Compact `38pt` header bar sitting directly above the active terminal viewport.
/// Every button refuses first responder (Invariant F3) so typing never drops.
struct TerminalHeaderBar: View {
    static let height: CGFloat = 38

    let block: BlockSummary
    let hostName: String
    let lineage: LineageResponse?
    let preferredEditor: PreferredEditor
    let intent: TerminalOwnershipIntent
    let role: TerminalRole
    let fidelity: TerminalFidelity
    let grid: TerminalGrid
    /// Name of the client sizing the PTY while guest; `nil` falls back to "another client".
    let ownerDisplayName: String?
    let sidebarCollapsed: Bool
    let lensCollapsed: Bool
    let theme: RexTheme
    @Binding var isLineagePopoverPresented: Bool

    @State private var measuredWidth: CGFloat = 1_200

    let onToggleSidebar: () -> Void
    let onSelectIntent: (TerminalOwnershipIntent) -> Void
    let onFitHere: () -> Void
    let onResync: () -> Void
    let onSplitRight: () -> Void
    let onSplitDown: () -> Void
    let onShowInRexApp: () -> Void
    var onToggleSidecar: (() -> Void)? = nil
    let onToggleLensRack: () -> Void
    let onSelectEditor: (PreferredEditor) -> Void
    let onOpenInEditor: (PreferredEditor) -> Void
    let onRevealInFinder: () -> Void
    let onCopyWorktreePath: () -> Void
    let onOpenChangesTab: () -> Void
    let onOpenLineageTab: () -> Void
    let onOpenTranscriptTab: () -> Void
    let onRefreshLineage: () -> Void
    let onSelectEpoch: (LineageEpoch) -> Void
    let onReturnFocusHome: () -> Void

    var body: some View {
        let density = currentDensity

        return HStack(spacing: 8) {
            if sidebarCollapsed {
                // Leave clean breathing room for macOS window traffic lights when sidebar is hidden.
                Spacer()
                    .frame(width: 68)

                headerIconButton(
                    symbol: "sidebar.left",
                    help: "Show Sidebar (⌃⌘S)",
                    action: onToggleSidebar
                )
            }

            // Left: agent badge, title, state dot, `Lineage ▾` popover trigger.
            HStack(spacing: 7) {
                AgentBadgeView(
                    agent: block.agent,
                    theme: theme,
                    size: 20,
                    cornerRadius: 5
                )

                if block.isHerdr {
                    Text(verbatim: block.sourceBadgeLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .frame(height: 17)
                        .background(theme.accentTint)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(theme.accent.opacity(0.35), lineWidth: 0.75)
                        }
                        .fixedSize()
                }

                // The only compressible element: the title truncates before anything clips.
                Text(verbatim: block.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)

                StatusDotView(
                    color: theme.statusColor(for: block.state),
                    size: 6.5,
                    breathing: block.state == .working
                )

                NonFocusingButton(
                    help: "Workspace actions, Git branch, and Lineage epochs",
                    action: {
                        isLineagePopoverPresented.toggle()
                        if !isLineagePopoverPresented {
                            onReturnFocusHome()
                        }
                    }
                ) { hovered in
                    HStack(spacing: 4) {
                        Text(verbatim: "Lineage")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .fixedSize()
                    .foregroundStyle(
                        isLineagePopoverPresented || hovered ? theme.textStrong : theme.textDim
                    )
                    .padding(.horizontal, 7)
                    .frame(height: 23)
                    .background(
                        isLineagePopoverPresented
                            ? theme.accentTint
                            : (hovered ? theme.bgHover : theme.bgElevated.opacity(0.7))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(
                                isLineagePopoverPresented
                                    ? theme.accent.opacity(0.6) : theme.border,
                                lineWidth: 1
                            )
                    }
                }
                .popover(isPresented: $isLineagePopoverPresented, arrowEdge: .bottom) {
                    LineageHeaderPopover(
                        hostName: hostName,
                        block: block,
                        lineage: lineage,
                        preferredEditor: preferredEditor,
                        theme: theme,
                        onSelectEditor: onSelectEditor,
                        onOpenInEditor: onOpenInEditor,
                        onRevealInFinder: onRevealInFinder,
                        onCopyWorktreePath: onCopyWorktreePath,
                        onOpenChangesTab: onOpenChangesTab,
                        onOpenLineageTab: onOpenLineageTab,
                        onOpenTranscriptTab: onOpenTranscriptTab,
                        onRefreshLineage: onRefreshLineage,
                        onSelectEpoch: onSelectEpoch,
                        onClose: {
                            isLineagePopoverPresented = false
                            onReturnFocusHome()
                        }
                    )
                }
                .onChange(of: isLineagePopoverPresented) { _, presented in
                    if !presented {
                        onReturnFocusHome()
                    }
                }
            }

            Spacer(minLength: 8)

            // Right: guest chip or grid label, ownership pill (`Watch` / `Req` / `Take`), `≈`
            // resync badge, splits, `Show in Rex`, and `◫` restore lens rack button. Fixed size;
            // `density` drops detail as the header narrows so nothing here ever clips.
            HStack(spacing: 6) {
                if case .approximate(let reason) = fidelity {
                    approximateBadge(reason: reason)
                }

                if let chip = density.chip {
                    guestChip(style: chip)
                }

                if canResizeBlock, !block.isHerdr {
                    ownershipControl(style: density.pill)
                } else if canResizeBlock, block.isHerdr, !isGuest {
                    herdrDriverChip
                }

                if density.chip == nil {
                    Text(verbatim: gridLabel)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim.opacity(0.85))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 3)
                        .help("Server-authoritative PTY grid size")
                }

                Rectangle()
                    .fill(theme.border)
                    .frame(width: 1, height: 14)

                if density.showsSplits && !block.isHerdr {
                    headerIconButton(
                        symbol: "rectangle.split.2x1",
                        help: "Split Right (⌘D)",
                        action: onSplitRight
                    )

                    headerIconButton(
                        symbol: "rectangle.split.1x2",
                        help: "Split Down (⌘⇧D)",
                        action: onSplitDown
                    )
                }

                if !block.isRemote {
                    headerIconButton(
                        symbol: "arrow.up.forward.app",
                        help: block.isHerdr ? "Show in Herdr" : "Show in Rex.app",
                        action: onShowInRexApp
                    )
                }

                if lensCollapsed, let onToggleSidecar {
                    headerIconButton(
                        symbol: "rectangle.righthalf.inset.filled",
                        help: "Sidecar Mode — Hide Terminal (⌘⇧L)",
                        action: onToggleSidecar
                    )
                }

                if lensCollapsed {
                    headerIconButton(
                        symbol: "sidebar.right",
                        help: "Show Lens Rack (⌘\\)",
                        action: onToggleLensRack
                    )
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            measuredWidth = width
        }
        .background(theme.bgPanel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.border)
                .frame(height: 1)
        }
    }

    // MARK: - Density (P1-1)

    enum PillStyle: Equatable {
        case full
        case short
        case menu
    }

    enum ChipStyle: Equatable {
        /// `Sized to Rex.app · 87×53 · Fit here`
        case full
        /// `87×53 · Fit here`
        case compact
        /// `Fit here`
        case button
    }

    struct Density: Equatable {
        var pill: PillStyle
        var showsSplits: Bool
        var chip: ChipStyle?
    }

    static let splitsMinWidth: CGFloat = 520

    /// Picks the richest right cluster that fits next to a minimum-width title.
    ///
    /// Degrades in order: hide splits, compact chip, `W | R | T`, chip button only, menu.
    /// Widths are conservative estimates; the title absorbs any slack.
    static func density(
        width: CGFloat,
        sidebarCollapsed: Bool,
        lensCollapsed: Bool,
        hasApproximateBadge: Bool,
        guestChipText: String?,
        gridLabel: String,
        sourceBadgeWidth: CGFloat = 0,
        allowsSplits: Bool = true,
        showsSidecarButton: Bool = false,
        showsShowInApp: Bool = true,
        showsOwnershipPill: Bool = true
    ) -> Density {
        let leftMinimum: CGFloat = 24 + 20 + 7 + 72 + 7 + 7 + 7 + 72 + 8 + sourceBadgeWidth
        let sidebarInset: CGFloat = sidebarCollapsed ? 68 + 8 + 25 + 8 : 0
        let budget = width - leftMinimum - sidebarInset

        var fixed: CGFloat = 7
        if showsShowInApp {
            fixed += 31
        }
        if showsSidecarButton {
            fixed += 31
        }
        if lensCollapsed {
            fixed += 31
        }
        if hasApproximateBadge {
            fixed += 36
        }

        let isGuest = guestChipText != nil
        let candidates: [Density] =
            isGuest
            ? [
                Density(pill: .full, showsSplits: allowsSplits, chip: .full),
                Density(pill: .full, showsSplits: false, chip: .full),
                Density(pill: .full, showsSplits: false, chip: .compact),
                Density(pill: .short, showsSplits: false, chip: .compact),
                Density(pill: .short, showsSplits: false, chip: .button),
                Density(pill: .menu, showsSplits: false, chip: .button),
            ]
            : [
                Density(pill: .full, showsSplits: allowsSplits, chip: nil),
                Density(pill: .full, showsSplits: false, chip: nil),
                Density(pill: .short, showsSplits: false, chip: nil),
                Density(pill: .menu, showsSplits: false, chip: nil),
            ]

        for candidate in candidates {
            if candidate.showsSplits, width < splitsMinWidth {
                continue
            }
            let needed =
                fixed
                + (showsOwnershipPill ? pillWidth(candidate.pill) : 0)
                + (candidate.showsSplits ? 62 : 0)
                + chipWidth(candidate.chip, text: guestChipText, gridLabel: gridLabel)
            if needed <= budget {
                return candidate
            }
        }
        return candidates[candidates.count - 1]
    }

    private static func pillWidth(_ style: PillStyle) -> CGFloat {
        switch style {
        case .full: 142
        case .short: 88
        case .menu: 66
        }
    }

    private static func chipWidth(_ style: ChipStyle?, text: String?, gridLabel: String)
        -> CGFloat
    {
        let perChar: CGFloat = 6.6
        let button: CGFloat = 74
        switch style {
        case .none:
            return 6 + CGFloat(gridLabel.count) * perChar + 6
        case .full:
            return 6 + CGFloat(text?.count ?? 0) * perChar + button
        case .compact:
            return 6 + CGFloat(gridLabel.count + 3) * perChar + button
        case .button:
            return 6 + button
        }
    }

    private var gridLabel: String {
        "\(grid.cols)×\(grid.rows)"
    }

    private var ownerName: String {
        guard let ownerDisplayName, !ownerDisplayName.isEmpty else {
            return ShellTerminalPaneController.fallbackOwnerName
        }
        return ownerDisplayName
    }

    private var isGuest: Bool {
        if case .guest = role {
            return true
        }
        return false
    }

    private var canResizeBlock: Bool {
        block.supportsResize ?? true
    }

    private var currentDensity: Density {
        var hasApproximateBadge = false
        if case .approximate = fidelity {
            hasApproximateBadge = true
        }
        let badgeWidth: CGFloat =
            block.isHerdr ? (CGFloat(block.sourceBadgeLabel.count) * 6.4 + 18) : 0
        return Self.density(
            width: measuredWidth,
            sidebarCollapsed: sidebarCollapsed,
            lensCollapsed: lensCollapsed,
            hasApproximateBadge: hasApproximateBadge,
            guestChipText: isGuest ? "Sized to \(ownerName) · \(gridLabel) · " : nil,
            gridLabel: gridLabel,
            sourceBadgeWidth: badgeWidth,
            allowsSplits: !block.isHerdr,
            showsSidecarButton: lensCollapsed && onToggleSidecar != nil,
            showsShowInApp: !block.isRemote,
            showsOwnershipPill: canResizeBlock && !block.isHerdr
        )
    }

    // MARK: - Guest chip (A8)

    /// Lives in the header, never over the PTY: `Sized to <owner> · <cols>×<rows> · [Fit here]`.
    private func guestChip(style: ChipStyle) -> some View {
        HStack(spacing: 6) {
            switch style {
            case .full:
                Text(verbatim: "Sized to \(ownerName) · \(gridLabel)")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            case .compact:
                Text(verbatim: gridLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize()
            case .button:
                EmptyView()
            }

            if canResizeBlock {
                NonFocusingButton(
                    help:
                        "Resize the PTY to fit this window (takes size ownership from \(ownerName))",
                    action: {
                        onFitHere()
                        onReturnFocusHome()
                    }
                ) { hovered in
                    Text(verbatim: block.isHerdr ? "Take PTY" : "Fit here")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(hovered ? theme.textStrong : theme.text)
                        .padding(.horizontal, 7)
                        .frame(height: 18)
                        .background(hovered ? theme.accentTint : theme.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(
                                    theme.accent.opacity(hovered ? 0.7 : 0.4), lineWidth: 0.75)
                        }
                }
            }
        }
        .foregroundStyle(theme.textDim)
        .padding(.leading, style == .button ? 2 : 8)
        .padding(.trailing, 2)
        .frame(height: 24)
        .background(theme.statusWorkingTint.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.statusWorking.opacity(0.35), lineWidth: 1)
        }
        .help("Guest — PTY sized by \(ownerName) to \(gridLabel)")
    }

    private var herdrDriverChip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(theme.statusDone)
                .frame(width: 6, height: 6)
            Text(verbatim: "Driving · \(gridLabel)")
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .fixedSize()
            NonFocusingButton(
                help: "Release PTY size ownership back to Herdr observe mode",
                action: {
                    onSelectIntent(.watch)
                    onReturnFocusHome()
                }
            ) { hovered in
                Text(verbatim: "Release")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(hovered ? theme.textStrong : theme.text)
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(hovered ? theme.bgHover : theme.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(theme.borderStrong, lineWidth: 0.75)
                    }
            }
        }
        .foregroundStyle(theme.text)
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(height: 24)
        .background(theme.bgElevated.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.statusDone.opacity(0.45), lineWidth: 1)
        }
    }

    // MARK: - Ownership control

    @ViewBuilder
    private func ownershipControl(style: PillStyle) -> some View {
        switch style {
        case .full:
            ownershipPill(short: false)
        case .short:
            ownershipPill(short: true)
        case .menu:
            ownershipMenu
        }
    }

    private var ownershipMenu: some View {
        Menu {
            ForEach(TerminalOwnershipIntent.allCases, id: \.self) { target in
                Button {
                    onSelectIntent(target)
                    onReturnFocusHome()
                } label: {
                    if target == intent {
                        Label(Self.intentTitle(target), systemImage: "checkmark")
                    } else {
                        Text(verbatim: Self.intentTitle(target))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(roleDotColor)
                    .frame(width: 6, height: 6)
                Text(verbatim: Self.intentShortTitle(intent))
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(theme.bgInput)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        }
        .help(roleTooltip)
    }

    private static func intentTitle(_ intent: TerminalOwnershipIntent) -> String {
        switch intent {
        case .watch: "Watch"
        case .request: "Request"
        case .take: "Take"
        }
    }

    private static func intentShortTitle(_ intent: TerminalOwnershipIntent) -> String {
        switch intent {
        case .watch: "Watch"
        case .request: "Req"
        case .take: "Take"
        }
    }

    private func ownershipPill(short: Bool) -> some View {
        HStack(spacing: 1) {
            Circle()
                .fill(roleDotColor)
                .frame(width: 6, height: 6)
                .padding(.leading, 6)
                .padding(.trailing, 3)
                .help(roleTooltip)

            segment(
                .watch,
                label: short ? "W" : "Watch",
                help: "Watch server size without resizing PTY"
            )
            segment(
                .request,
                label: short ? "R" : "Req",
                help: "Request PTY size ownership when settled"
            )
            segment(.take, label: short ? "T" : "Take", help: "Take priority PTY size ownership")
        }
        .fixedSize()
        .padding(2)
        .background(theme.bgInput)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        }
    }

    private func segment(
        _ target: TerminalOwnershipIntent,
        label: String,
        help: String
    ) -> some View {
        let active = intent == target
        return NonFocusingButton(
            help: help,
            action: {
                onSelectIntent(target)
                onReturnFocusHome()
            }
        ) { hovered in
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(
                    active ? theme.textStrong : (hovered ? theme.text : theme.textDim)
                )
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(
                    active
                        ? (target == .take ? theme.accentTint : theme.bgElevated)
                        : (hovered ? theme.bgHover.opacity(0.6) : .clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay {
                    if active {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(
                                target == .take ? theme.accent.opacity(0.6) : theme.borderStrong,
                                lineWidth: 0.75
                            )
                    }
                }
        }
    }

    private func approximateBadge(reason: TerminalFidelity.ApproximateReason) -> some View {
        let tip: String =
            switch reason {
            case .busy:
                "Approximate seed captured during active output — click to resync (⌘⇧R)"
            case .altScreen:
                "Approximate seed captured inside alternate screen — auto-resyncs on exit, click to resync now"
            case .resyncing:
                "Resyncing terminal screen from server…"
            case .disconnected:
                "Terminal stream disconnected — click to resync"
            }

        return NonFocusingButton(
            help: tip,
            action: {
                onResync()
                onReturnFocusHome()
            }
        ) { hovered in
            HStack(spacing: 3) {
                Text(verbatim: "≈")
                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                if reason == .resyncing {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .foregroundStyle(
                reason == .disconnected ? theme.statusError : theme.statusWorking
            )
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                (reason == .disconnected ? theme.statusErrorTint : theme.statusWorkingTint)
                    .opacity(hovered ? 1.0 : 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        (reason == .disconnected ? theme.statusError : theme.statusWorking)
                            .opacity(0.45),
                        lineWidth: 1
                    )
            }
        }
    }

    private func headerIconButton(
        symbol: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        NonFocusingButton(
            help: help,
            action: {
                action()
                onReturnFocusHome()
            }
        ) { hovered in
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                .frame(width: 25, height: 24)
                .background(hovered ? theme.bgHover : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
    }

    private var roleDotColor: Color {
        switch role {
        case .driver:
            return theme.statusDone
        case .guest:
            return theme.statusWorking
        case .watching:
            return theme.statusIdle
        }
    }

    private var roleTooltip: String {
        switch role {
        case .driver:
            return "Driver — this cockpit owns the PTY size"
        case .guest:
            return "Guest — PTY sized by \(ownerName) (scaled to fit)"
        case .watching:
            return "Watching — no size claim issued"
        }
    }
}
