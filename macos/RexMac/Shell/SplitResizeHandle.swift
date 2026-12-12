import AppKit
import RexCoreUI
import SwiftUI

/// Custom `9pt` hit-target vertical split handle rendering a crisp `1pt` hairline that expands
/// to a `2pt` accent rule on hover or drag with `NSCursor.resizeLeftRight`. Never takes focus.
///
/// Drags report the cumulative translation since mouse-down (window coordinates), not
/// per-event deltas: the owner applies it to the width it captured in `onDragBegan`, so a clamp
/// never leaves the handle drifting away from the pointer.
struct SplitResizeHandle: View {
    let theme: RexTheme
    var onDragBegan: () -> Void = {}
    let onDragChanged: (_ translationX: CGFloat) -> Void
    let onDragEnded: () -> Void
    let onDoubleClick: () -> Void

    @State private var isHovered = false
    @State private var isDragging = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isDragging || isHovered ? theme.accent : theme.border)
                .frame(width: isDragging || isHovered ? 2 : 1)
                .animation(.easeOut(duration: RexMetrics.durFast), value: isHovered || isDragging)

            SplitResizeDragNSViewRepresentable(
                onHoverChanged: { hovered in
                    isHovered = hovered
                },
                onDragStateChanged: { dragging in
                    isDragging = dragging
                },
                onDragBegan: onDragBegan,
                onDragChanged: onDragChanged,
                onDragEnded: onDragEnded,
                onDoubleClick: onDoubleClick
            )
        }
        .frame(width: 9)
        .contentShape(Rectangle())
        .focusable(false)
    }
}

private final class SplitResizeDragNSView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var dragStartX: CGFloat?
    private var lastTranslation: CGFloat = 0

    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        if dragStartX == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }

        dragStartX = event.locationInWindow.x
        lastTranslation = 0
        onDragBegan?()
        onDragStateChanged?(true)
        NSCursor.resizeLeftRight.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartX else {
            return
        }
        let translation = (event.locationInWindow.x - start).rounded()
        guard translation != lastTranslation else {
            return
        }
        lastTranslation = translation
        onDragChanged?(translation)
    }

    override func mouseUp(with event: NSEvent) {
        guard dragStartX != nil else {
            return
        }
        dragStartX = nil
        onDragStateChanged?(false)
        NSCursor.pop()
        onDragEnded?()
    }
}

private struct SplitResizeDragNSViewRepresentable: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onDragBegan: () -> Void
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> SplitResizeDragNSView {
        let view = SplitResizeDragNSView()
        view.onHoverChanged = onHoverChanged
        view.onDragStateChanged = onDragStateChanged
        view.onDragBegan = onDragBegan
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: SplitResizeDragNSView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
        nsView.onDragStateChanged = onDragStateChanged
        nsView.onDragBegan = onDragBegan
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
        nsView.onDoubleClick = onDoubleClick
    }
}
