import AppKit
import CoreGraphics
import RexCoreUI
import RexTerminalKit
import XCTest

@testable import RexMac

final class GuestViewportTests: XCTestCase {
    func testWiderGrid241x70In640ptHits9ptFloorWithHorizontalScrollAndBottomAnchor() {
        let layout = GuestViewport.solve(
            avail: CGSize(width: 640, height: 480),
            grid: TerminalGrid(cols: 241, rows: 70),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 2
        )

        XCTAssertEqual(layout.fontSize, 9.0, accuracy: 0.001)
        XCTAssertTrue(layout.needsHorizontalScroll)
        XCTAssertEqual(layout.origin.x, 0, accuracy: 0.001)
        XCTAssertLessThan(layout.origin.y, 0, "Vertical overflow must be bottom-anchored")
        XCTAssertEqual(
            layout.origin.y + layout.contentSize.height,
            480,
            accuracy: 1.0
        )
        XCTAssertFalse(layout.showsRightHairline)
        XCTAssertFalse(layout.showsBottomHairline)
    }

    func testQuantizesToHalfPointOnRetinaAndWholePointAt1x() {
        // 100 cols * 8pt = 800pt; avail 710pt -> fitW = 0.8875 -> 13 * 0.8875 = 11.5375pt.
        let retina = GuestViewport.solve(
            avail: CGSize(width: 710, height: 800),
            grid: TerminalGrid(cols: 100, rows: 24),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 2
        )
        XCTAssertEqual(retina.fontSize, 11.5, accuracy: 0.001)
        XCTAssertFalse(retina.needsHorizontalScroll)

        let nonRetina = GuestViewport.solve(
            avail: CGSize(width: 710, height: 800),
            grid: TerminalGrid(cols: 100, rows: 24),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 1
        )
        XCTAssertEqual(nonRetina.fontSize, 11.0, accuracy: 0.001)
        XCTAssertFalse(nonRetina.needsHorizontalScroll)
    }

    func testSmallerGridAnchorsTopLeadingWithHairlines() {
        let layout = GuestViewport.solve(
            avail: CGSize(width: 870, height: 960),
            grid: TerminalGrid(cols: 87, rows: 53),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 2
        )

        XCTAssertEqual(layout.fontSize, 13.0, accuracy: 0.001)
        XCTAssertEqual(layout.origin, .zero)
        XCTAssertFalse(layout.needsHorizontalScroll)
        XCTAssertTrue(layout.showsRightHairline)
        XCTAssertTrue(layout.showsBottomHairline)
        XCTAssertEqual(layout.contentSize, CGSize(width: 696, height: 848))
    }

    func testFullFitSubCellRemainderSuppressesHairlines() {
        // 80 * 8 = 640 in 647 (7pt slack < 8pt cell), 24 * 16 = 384 in 399 (15pt slack < 16pt cell).
        let layout = GuestViewport.solve(
            avail: CGSize(width: 647, height: 399),
            grid: TerminalGrid(cols: 80, rows: 24),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 2
        )

        XCTAssertEqual(layout.fontSize, 13.0, accuracy: 0.001)
        XCTAssertEqual(layout.origin, .zero)
        XCTAssertFalse(layout.needsHorizontalScroll)
        XCTAssertFalse(layout.showsRightHairline)
        XCTAssertFalse(layout.showsBottomHairline)
    }

    func testWalksDownWhenSnappedCellMetricsStepNonLinearly() {
        let layout = GuestViewport.solve(
            avail: CGSize(width: 750, height: 800),
            grid: TerminalGrid(cols: 100, rows: 24),
            cell: CGSize(width: 8, height: 16),
            baseFont: 13,
            backingScaleFactor: 2,
            cellForFont: { font in
                // Simulate pixel snapping holding width at 8pt down to 11.5pt, dropping at 11.0pt.
                let w: CGFloat = font >= 11.5 ? 8.0 : 7.5
                return CGSize(width: w, height: 16)
            }
        )

        XCTAssertEqual(layout.fontSize, 11.0, accuracy: 0.001)
        XCTAssertFalse(layout.needsHorizontalScroll)
    }

    @MainActor
    func testLiveResizeSourceOptionSetIsolatesWindowSplitAndObscured() {
        let container = TerminalGridContainerView(
            frame: CGRect(x: 0, y: 0, width: 824, height: 620))
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24), fontSize: 13)

        var reported: [TerminalGrid] = []
        var liveChanges: [Bool] = []
        container.onCapacityChanged = { reported.append($0) }
        container.onLiveResizeChanged = { liveChanges.append($0) }
        container.attach(surface: surface)
        reported.removeAll()
        liveChanges.removeAll()

        // Start window live resize; clearing split drag (`false`) must NOT clear `.window`.
        container.viewWillStartLiveResize()
        XCTAssertEqual(container.liveResizeSources, [.window])
        container.notifyExternalLiveResize(false)
        XCTAssertTrue(container.isLiveResizing)
        XCTAssertEqual(container.liveResizeSources, [.window])

        container.frame = CGRect(x: 0, y: 0, width: 624, height: 520)
        container.layout()
        XCTAssertTrue(reported.isEmpty, "Capacity must stay suppressed during window live resize")

        // Mark obscured before window drag ends; ending window drag still holds capacity.
        container.notifyObscured(true)
        container.viewDidEndLiveResize()
        XCTAssertEqual(container.liveResizeSources, [.obscured])
        XCTAssertTrue(container.isLiveResizing)
        XCTAssertTrue(reported.isEmpty, "Obscured terminal must not report capacity")

        // Clearing obscured flushes capacity once.
        container.notifyObscured(false)
        XCTAssertFalse(container.isLiveResizing)
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(liveChanges, [true, false])
    }

    @MainActor
    func testAttachResetsCapacityOnSurfaceSwapAndNoOpsWhenUnchanged() {
        let container = TerminalGridContainerView(
            frame: CGRect(x: 0, y: 0, width: 824, height: 620))
        let surfaceA = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24), fontSize: 13)
        let surfaceB = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24), fontSize: 13)

        var reportCount = 0
        container.onCapacityChanged = { _ in reportCount += 1 }

        container.attach(surface: surfaceA)
        XCTAssertEqual(reportCount, 1)

        // D4: re-attaching the same surface is a strict no-op.
        container.attach(surface: surfaceA)
        XCTAssertEqual(reportCount, 1)

        // §5 #2: swapping to another pane at the exact same container size re-reports capacity.
        container.attach(surface: surfaceB)
        XCTAssertEqual(reportCount, 2)
    }

    @MainActor
    func testUpdateFontSizeImmediatelyRefreshesCapacity() {
        let container = TerminalGridContainerView(
            frame: CGRect(x: 0, y: 0, width: 824, height: 620))
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 80, rows: 24), fontSize: 13)

        var capacities: [TerminalGrid] = []
        container.onCapacityChanged = { capacities.append($0) }
        container.attach(surface: surface)
        guard let initial = capacities.last else {
            return XCTFail("Expected initial capacity report")
        }

        // §5 #9: Cmd+ (larger font) reduces cell capacity and notifies immediately.
        surface.updateFontSize(18)
        XCTAssertEqual(capacities.count, 2)
        XCTAssertLessThan(capacities[1].cols, initial.cols)
        XCTAssertLessThan(capacities[1].rows, initial.rows)
    }

    @MainActor
    func testLiveResizeHoldsGuestFontUntilSettle() {
        let container = TerminalGridContainerView(
            frame: CGRect(x: 0, y: 0, width: 1400, height: 800))
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 120, rows: 36), fontSize: 13)
        container.attach(surface: surface)
        XCTAssertEqual(surface.renderedFontSize, 13.0, accuracy: 0.01)

        container.notifyExternalLiveResize(true)
        container.frame = CGRect(x: 0, y: 0, width: 520, height: 800)
        container.layout()
        XCTAssertEqual(
            surface.renderedFontSize,
            13.0,
            accuracy: 0.01,
            "Guest font must not churn during live resize"
        )

        container.notifyExternalLiveResize(false)
        XCTAssertLessThan(surface.renderedFontSize, 13.0)
        XCTAssertGreaterThanOrEqual(surface.renderedFontSize, GuestViewport.minFontSize)
    }

    @MainActor
    func testDriverSuppressesGuestHairlines() {
        let container = TerminalGridContainerView(
            frame: CGRect(x: 0, y: 0, width: 1000, height: 800)
        )
        let surface = SwiftTermSurface(initialGrid: TerminalGrid(cols: 40, rows: 12), fontSize: 13)
        container.attach(surface: surface)

        XCTAssertEqual(container.viewportLayout?.showsRightHairline, true)
        XCTAssertEqual(container.viewportLayout?.showsBottomHairline, true)

        func visibleThinViews() -> Int {
            guard let scrollView = container.subviews.first as? NSScrollView,
                let doc = scrollView.documentView
            else {
                return 0
            }
            return doc.subviews.filter {
                !$0.isHidden && ($0.frame.width <= 1 || $0.frame.height <= 1)
            }
            .count
        }

        XCTAssertEqual(visibleThinViews(), 2)
        container.setShowsGuestHairlines(false)
        XCTAssertEqual(visibleThinViews(), 0)
        container.setShowsGuestHairlines(true)
        XCTAssertEqual(visibleThinViews(), 2)
    }

    @MainActor
    func testHeaderDensityDegradesWithoutClipping() {
        let wide = TerminalHeaderBar.density(
            width: 820,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: nil,
            gridLabel: "120×36"
        )
        XCTAssertEqual(wide, .init(pill: .full, showsSplits: true, chip: nil))

        // Below 520pt, split buttons hide first.
        let under520 = TerminalHeaderBar.density(
            width: 510,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: nil,
            gridLabel: "120×36"
        )
        XCTAssertFalse(under520.showsSplits)
        XCTAssertEqual(under520.pill, .full)

        // Narrower pane collapses `Watch | Req | Take` -> `W | R | T` -> compact `Menu`.
        let medium = TerminalHeaderBar.density(
            width: 420,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: nil,
            gridLabel: "120×36"
        )
        XCTAssertEqual(medium.pill, .short)

        let narrow = TerminalHeaderBar.density(
            width: 360,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: nil,
            gridLabel: "120×36"
        )
        XCTAssertEqual(narrow.pill, .menu)

        // Guest chip shows full text when wide and degrades to compact / button when narrow.
        let guestWide = TerminalHeaderBar.density(
            width: 900,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: "Sized to Rex.app · 87×53 · ",
            gridLabel: "87×53"
        )
        XCTAssertEqual(guestWide.chip, .full)
        XCTAssertTrue(guestWide.showsSplits)

        let guestNarrow = TerminalHeaderBar.density(
            width: 360,
            sidebarCollapsed: false,
            lensCollapsed: false,
            hasApproximateBadge: false,
            guestChipText: "Sized to Rex.app · 87×53 · ",
            gridLabel: "87×53"
        )
        XCTAssertEqual(guestNarrow.chip, .button)
        XCTAssertEqual(guestNarrow.pill, .menu)
        XCTAssertFalse(guestNarrow.showsSplits)
    }
}
