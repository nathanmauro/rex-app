import AppKit
import SwiftUI
import XCTest

@testable import RexMac

@MainActor
final class PolishTests: XCTestCase {
    // MARK: - Search snippets

    func testSnippetStripsFencesAndBackticks() {
        let raw = "Run ```bash\nbun test\n``` then `git status` clean"

        XCTAssertEqual(SearchSnippetFormatter.clean(raw), "Run bun test then git status clean")
    }

    func testSnippetDropsLeadingPartialToken() {
        XCTAssertEqual(
            SearchSnippetFormatter.clean("…s: 'deduped' }); next"),
            "…'deduped' }); next"
        )
    }

    func testSnippetKeepsWholeFirstWordWhenWindowStartsOnSpace() {
        XCTAssertEqual(SearchSnippetFormatter.clean("… hello world"), "…hello world")
    }

    func testSnippetWithoutEllipsisKeepsFirstToken() {
        XCTAssertEqual(SearchSnippetFormatter.clean("hello  world"), "hello world")
    }

    func testMatchRangesAreCaseInsensitiveAndNonOverlapping() {
        let text = "Deduped and deduped again"

        let ranges = SearchSnippetFormatter.matchRanges(of: "DEDUPED", in: text)

        XCTAssertEqual(ranges.map { String(text[$0]) }, ["Deduped", "deduped"])
        XCTAssertTrue(SearchSnippetFormatter.matchRanges(of: "  ", in: text).isEmpty)
    }

    // MARK: - Commands output

    func testCommandOutputPreviewTruncatesByLine() {
        let output = (1...250).map { "line \($0)" }.joined(separator: "\n")

        let preview = CommandOutputLayout.preview(output)

        XCTAssertTrue(preview.isTruncated)
        XCTAssertEqual(preview.totalLines, 250)
        XCTAssertEqual(
            preview.text.split(separator: "\n").count, CommandOutputLayout.previewLineLimit)
    }

    func testShortCommandOutputIsNotTruncated() {
        let preview = CommandOutputLayout.preview("a\nb")

        XCTAssertFalse(preview.isTruncated)
        XCTAssertEqual(preview.text, "a\nb")
        XCTAssertEqual(preview.totalLines, 2)
    }

    // MARK: - Breathing dot

    private func makeWindow(with view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    private func style(size: CGFloat = 7) -> BreathingDotNSView.Style {
        BreathingDotNSView.Style(
            fill: NSColor.orange.cgColor,
            ring: nil,
            ringWidth: 0,
            size: size,
            dimmedOpacity: 0.35,
            period: 1
        )
    }

    func testBreathingDotNeverAnimatesWithoutAWindow() {
        let dot = BreathingDotNSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))

        dot.apply(style: style(), breathing: true)

        XCTAssertFalse(dot.isAnimating)
    }

    func testBreathingDotStopsWhenBreathingTurnsOff() {
        let dot = BreathingDotNSView(frame: NSRect(x: 0, y: 0, width: 7, height: 7))
        let window = makeWindow(with: dot)
        defer { window.close() }

        dot.apply(style: style(), breathing: false)
        XCTAssertFalse(dot.isAnimating)

        // Animation also depends on occlusion, so only assert the off transition unconditionally.
        dot.apply(style: style(), breathing: true)
        let visible = window.occlusionState.contains(.visible)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        XCTAssertEqual(dot.isAnimating, visible && !reduceMotion)

        dot.apply(style: style(), breathing: false)
        XCTAssertFalse(dot.isAnimating)
    }

    func testBreathingDotReportsItsSize() {
        let dot = BreathingDotNSView(frame: .zero)

        dot.apply(style: style(size: 8.5), breathing: false)

        XCTAssertEqual(dot.intrinsicContentSize, NSSize(width: 8.5, height: 8.5))
        XCTAssertNil(dot.hitTest(NSPoint(x: 1, y: 1)))
    }

    // MARK: - Commands

    func testOnlySettingsWindowsCountAsAuxiliaryForCommandW() {
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false

        window.identifier = NSUserInterfaceItemIdentifier("cockpit-AppWindow-1")
        XCTAssertFalse(CockpitCommands.isAuxiliaryWindow(window))

        window.identifier = nil
        XCTAssertFalse(CockpitCommands.isAuxiliaryWindow(window))

        window.identifier = NSUserInterfaceItemIdentifier("com_apple_SwiftUI_Settings_window")
        XCTAssertTrue(CockpitCommands.isAuxiliaryWindow(window))
    }
}
