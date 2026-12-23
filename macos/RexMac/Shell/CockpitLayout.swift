import CoreGraphics

/// Lens rack placement. The terminal reserves lens width when `docked` or
/// `expanded(wasDocked: true)`, so toggling the full-width overlay (Cmd+E) never changes the
/// terminal frame (O3).
public enum LensMode: Equatable, Sendable {
    case collapsed
    case docked
    case expanded(wasDocked: Bool)

    public var reservesLensWidth: Bool {
        switch self {
        case .docked, .expanded(wasDocked: true):
            return true
        case .collapsed, .expanded(wasDocked: false):
            return false
        }
    }

    public var isExpanded: Bool {
        if case .expanded = self {
            return true
        }
        return false
    }
}

/// Pure three-pane pixel-width solver: sidebar | terminal | lens.
///
/// Sidebar and lens widths are stored preferences in points; effective widths are derived here
/// and never written back, so a narrow window doesn't erase the preferred lens width. The
/// terminal absorbs every window resize, and each divider moves only its own pane.
public struct CockpitLayout: Equatable, Sendable {
    public static let sidebarRange: ClosedRange<CGFloat> = 210...380
    public static let defaultSidebarWidth: CGFloat = 262
    public static let lensMinWidth: CGFloat = 320
    /// At the 1480 pt default window this leaves a 720 pt (~85 col) terminal.
    public static let defaultLensWidth: CGFloat = 480
    public static let terminalMinWidth: CGFloat = 360
    public static let dividerWidth: CGFloat = 9
    /// Half of a 1728 pt MacBook Pro panel is 864 pt; 760 keeps split-screen tiling possible.
    public static let windowMinWidth: CGFloat = 760
    public static let sidecarMinWidth: CGFloat = 360
    public static let trafficLightInset: CGFloat = 68
    public static let windowMinHeight: CGFloat = 560
    public static let defaultWindowWidth: CGFloat = 1480
    public static let defaultWindowHeight: CGFloat = 900

    public let windowWidth: CGFloat
    /// 0 when the sidebar is collapsed.
    public let sidebarWidth: CGFloat
    /// Everything right of the sidebar divider: terminal + lens divider + lens.
    public let workspaceWidth: CGFloat
    public let terminalWidth: CGFloat
    /// Docked lens width; 0 when collapsed, overlay-only, or auto-hidden.
    public let lensWidth: CGFloat
    /// The lens wants to dock but the window is too narrow to keep the terminal minimum.
    /// Temporary: neither `lensPref` nor `lensMode` is touched.
    public let isLensAutoHidden: Bool
    /// True when the center terminal pane is hidden so the Lens Rack docks beside Rex or Herdr.
    public let isSidecarMode: Bool

    public var showsTerminal: Bool {
        !isSidecarMode && terminalWidth > 0
    }

    public var showsSidebarDivider: Bool {
        sidebarWidth > 0
    }

    public var showsLensDivider: Bool {
        !isSidecarMode && lensWidth > 0
    }

    /// Leading traffic-light inset required on `LensRackHost` when it owns the window's top-left.
    public func lensLeadingTrafficLightInset(isExpanded: Bool) -> CGFloat {
        (isExpanded || isSidecarMode) && !showsSidebarDivider ? Self.trafficLightInset : 0
    }

    /// Largest docked lens that still leaves the terminal its minimum.
    public var maxLensWidth: CGFloat {
        max(Self.lensMinWidth, workspaceWidth - Self.dividerWidth - Self.terminalMinWidth)
    }

    public static func clampSidebar(_ width: CGFloat) -> CGFloat {
        min(sidebarRange.upperBound, max(sidebarRange.lowerBound, width.rounded()))
    }

    public static func solve(
        windowWidth: CGFloat,
        sidebarPref: CGFloat,
        sidebarCollapsed: Bool,
        lensPref: CGFloat,
        lensMode: LensMode,
        sidecarMode: Bool = false
    ) -> CockpitLayout {
        let window = max(0, windowWidth.rounded(.down))
        if sidecarMode {
            var sidebar: CGFloat = 0
            var sidebarDivider: CGFloat = 0
            if !sidebarCollapsed {
                let preferred = clampSidebar(sidebarPref)
                let maxSidebar = window - dividerWidth - lensMinWidth
                if maxSidebar >= sidebarRange.lowerBound {
                    sidebar = min(preferred, maxSidebar)
                    sidebarDivider = dividerWidth
                }
            }
            let workspace = max(0, window - sidebar - sidebarDivider)
            return CockpitLayout(
                windowWidth: window,
                sidebarWidth: sidebar,
                workspaceWidth: workspace,
                terminalWidth: 0,
                lensWidth: workspace,
                isLensAutoHidden: false,
                isSidecarMode: true
            )
        }

        let sidebar = sidebarCollapsed ? 0 : clampSidebar(sidebarPref)
        let sidebarDivider = sidebarCollapsed ? 0 : dividerWidth
        let workspace = max(0, window - sidebar - sidebarDivider)

        var lens: CGFloat = 0
        var autoHidden = false
        if lensMode.reservesLensWidth {
            let maxLens = workspace - dividerWidth - terminalMinWidth
            if maxLens >= lensMinWidth {
                lens = min(maxLens, max(lensMinWidth, lensPref.rounded()))
            } else {
                autoHidden = true
            }
        }

        let terminal = max(0, workspace - lens - (lens > 0 ? dividerWidth : 0))
        return CockpitLayout(
            windowWidth: window,
            sidebarWidth: sidebar,
            workspaceWidth: workspace,
            terminalWidth: terminal,
            lensWidth: lens,
            isLensAutoHidden: autoHidden,
            isSidecarMode: false
        )
    }

    /// Computes the target Sidecar window width while preserving a usable sidebar when open.
    public static func sidecarTargetWidth(
        sidebarWidth: CGFloat,
        sidebarCollapsed: Bool,
        lensWidth: CGFloat
    ) -> CGFloat {
        let base = max(sidecarMinWidth, lensWidth.rounded())
        guard !sidebarCollapsed else {
            return base
        }
        return clampSidebar(sidebarWidth) + dividerWidth + base
    }

    /// Restores the saved cockpit width on exiting Sidecar Mode, never below `windowMinWidth`.
    public static func restoredCockpitWidth(savedWidth: CGFloat?) -> CGFloat {
        max(windowMinWidth, (savedWidth ?? defaultWindowWidth).rounded())
    }

    /// One-time migration from the old proportional split: the lens took `ratio` of the usable
    /// workspace at the default window size.
    public static func migratedLensWidth(fromRatio ratio: CGFloat, sidebarWidth: CGFloat) -> CGFloat
    {
        let usable = defaultWindowWidth - clampSidebar(sidebarWidth) - 2 * dividerWidth
        return max(lensMinWidth, (usable * ratio).rounded())
    }
}
