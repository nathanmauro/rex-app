import CoreGraphics
import XCTest

@testable import RexMac

final class CockpitLayoutTests: XCTestCase {
    private func solve(
        _ window: CGFloat,
        sidebar: CGFloat = 262,
        collapsed: Bool = false,
        lens: CGFloat = 480,
        mode: LensMode = .docked
    ) -> CockpitLayout {
        CockpitLayout.solve(
            windowWidth: window,
            sidebarPref: sidebar,
            sidebarCollapsed: collapsed,
            lensPref: lens,
            lensMode: mode
        )
    }

    func testDefaultWindowGivesAboutEightyFiveColumnTerminal() {
        let layout = solve(1480)

        XCTAssertEqual(layout.sidebarWidth, 262)
        XCTAssertEqual(layout.workspaceWidth, 1209)
        XCTAssertEqual(layout.lensWidth, 480)
        XCTAssertEqual(layout.terminalWidth, 720)
        XCTAssertFalse(layout.isLensAutoHidden)
        XCTAssertEqual(
            layout.sidebarWidth + 9 + layout.terminalWidth + 9 + layout.lensWidth, 1480)
    }

    func testWindowResizeIsAbsorbedByTerminalOnly() {
        let wide = solve(1800)
        let narrow = solve(1300)

        XCTAssertEqual(wide.sidebarWidth, narrow.sidebarWidth)
        XCTAssertEqual(wide.lensWidth, narrow.lensWidth)
        XCTAssertEqual(wide.terminalWidth - narrow.terminalWidth, 500)
    }

    func testSidebarDragMovesOnlyTheLeftDivider() {
        let before = solve(1480, sidebar: 262)
        let after = solve(1480, sidebar: 300)

        XCTAssertEqual(after.lensWidth, before.lensWidth)
        XCTAssertEqual(before.terminalWidth - after.terminalWidth, 38)
    }

    func testCollapsingSidebarDoesNotGrowLens() {
        let open = solve(1480)
        let collapsed = solve(1480, collapsed: true)

        XCTAssertEqual(collapsed.sidebarWidth, 0)
        XCTAssertEqual(collapsed.lensWidth, open.lensWidth)
        XCTAssertEqual(collapsed.terminalWidth, open.terminalWidth + 262 + 9)
    }

    func testTerminalMinimumHoldsDownToMinimumWindowForAllSidebarWidths() {
        for sidebar in stride(from: CGFloat(210), through: 380, by: 10) {
            for lens in [CGFloat(320), 480, 900, 3000] {
                for window in stride(from: CGFloat(760), through: 2400, by: 7) {
                    let layout = solve(window, sidebar: sidebar, lens: lens)
                    XCTAssertGreaterThanOrEqual(
                        layout.terminalWidth, 360, "w=\(window) s=\(sidebar) l=\(lens)")
                    XCTAssertEqual(layout.terminalWidth, layout.terminalWidth.rounded())
                    if layout.lensWidth > 0 {
                        XCTAssertGreaterThanOrEqual(layout.lensWidth, 320)
                    }
                }
            }
        }
    }

    func testNarrowWindowAutoHidesLensWithoutTouchingPreference() {
        // 760 - 262 - 9 = 489 workspace < 689 needed for terminal 360 + divider + lens 320.
        let layout = solve(760, lens: 600)

        XCTAssertTrue(layout.isLensAutoHidden)
        XCTAssertEqual(layout.lensWidth, 0)
        XCTAssertEqual(layout.terminalWidth, 489)

        // The preference comes back intact once the window is wide enough again.
        XCTAssertEqual(solve(1600, lens: 600).lensWidth, 600)
    }

    func testLensClampsToRemainingSpaceBeforeAutoHiding() {
        // workspace 989 -> max lens = 989 - 9 - 360 = 620.
        let layout = solve(1260, lens: 900)

        XCTAssertFalse(layout.isLensAutoHidden)
        XCTAssertEqual(layout.lensWidth, 620)
        XCTAssertEqual(layout.terminalWidth, 360)
        XCTAssertEqual(layout.maxLensWidth, 620)
    }

    func testExpandedOverlayKeepsTerminalFrame() {
        let docked = solve(1480, mode: .docked)
        let expandedFromDock = solve(1480, mode: .expanded(wasDocked: true))
        let collapsed = solve(1480, mode: .collapsed)
        let expandedFromCollapsed = solve(1480, mode: .expanded(wasDocked: false))

        XCTAssertEqual(expandedFromDock.terminalWidth, docked.terminalWidth)
        XCTAssertEqual(expandedFromCollapsed.terminalWidth, collapsed.terminalWidth)
        XCTAssertEqual(collapsed.terminalWidth, collapsed.workspaceWidth)
    }

    func testSidebarPreferenceIsClamped() {
        XCTAssertEqual(solve(1480, sidebar: 100).sidebarWidth, 210)
        XCTAssertEqual(solve(1480, sidebar: 900).sidebarWidth, 380)
    }

    func testLegacyRatioMigration() {
        // Default 0.46 ratio at the default window and sidebar.
        let migrated = CockpitLayout.migratedLensWidth(fromRatio: 0.46, sidebarWidth: 262)
        XCTAssertEqual(migrated, ((1480 - 262 - 18) * 0.46).rounded())
        XCTAssertEqual(CockpitLayout.migratedLensWidth(fromRatio: 0.1, sidebarWidth: 262), 320)
    }
}
