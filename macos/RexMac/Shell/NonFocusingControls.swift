import AppKit
import RexCore
import RexCoreUI
import SwiftUI

/// AppKit view that intercepts left/middle clicks without ever becoming first responder (F3).
final class NonFocusingClickNSView: NSView {
    var onPrimaryClick: (() -> Void)?
    var onMiddleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var pointerCursor: NSCursor?

    private var trackingAreaRef: NSTrackingArea?

    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
        pointerCursor?.push()
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
        if pointerCursor != nil {
            NSCursor.pop()
        }
    }

    override func mouseDown(with event: NSEvent) {
        // Deliberately do not call `window?.makeFirstResponder(self)`.
        if event.clickCount == 2, let onDoubleClick {
            onDoubleClick()
            return
        }
        onPrimaryClick?()
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2, let onMiddleClick {
            onMiddleClick()
            return
        }
        super.otherMouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        // Pass through so SwiftUI `.contextMenu` fires naturally without stealing focus.
        super.rightMouseDown(with: event)
    }
}

struct NonFocusingClickOverlay: NSViewRepresentable {
    var onPrimaryClick: () -> Void
    var onMiddleClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var pointerCursor: NSCursor?

    func makeNSView(context: Context) -> NonFocusingClickNSView {
        let view = NonFocusingClickNSView()
        view.onPrimaryClick = onPrimaryClick
        view.onMiddleClick = onMiddleClick
        view.onDoubleClick = onDoubleClick
        view.onHoverChanged = onHoverChanged
        view.pointerCursor = pointerCursor
        return view
    }

    func updateNSView(_ nsView: NonFocusingClickNSView, context: Context) {
        nsView.onPrimaryClick = onPrimaryClick
        nsView.onMiddleClick = onMiddleClick
        nsView.onDoubleClick = onDoubleClick
        nsView.onHoverChanged = onHoverChanged
        nsView.pointerCursor = pointerCursor
    }
}

/// Interactive button wrapper whose click never moves keyboard focus away from the terminal (F3).
struct NonFocusingButton<Label: View>: View {
    let action: () -> Void
    var middleClickAction: (() -> Void)?
    var helpText: String?
    var isDisabled: Bool
    @ViewBuilder let label: (Bool) -> Label

    @State private var isHovered = false

    init(
        help: String? = nil,
        disabled: Bool = false,
        middleClick: (() -> Void)? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping (_ isHovered: Bool) -> Label
    ) {
        self.helpText = help
        self.isDisabled = disabled
        self.middleClickAction = middleClick
        self.action = action
        self.label = label
    }

    init(
        help: String? = nil,
        disabled: Bool = false,
        middleClick: (() -> Void)? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.helpText = help
        self.isDisabled = disabled
        self.middleClickAction = middleClick
        self.action = action
        self.label = { _ in label() }
    }

    var body: some View {
        label(isHovered && !isDisabled)
            .contentShape(Rectangle())
            .overlay {
                if !isDisabled {
                    NonFocusingClickOverlay(
                        onPrimaryClick: action,
                        onMiddleClick: middleClickAction,
                        onHoverChanged: { hovered in
                            isHovered = hovered
                        }
                    )
                }
            }
            .focusable(false)
            .accessibilityAddTraits(.isButton)
            .modifier(OptionalHelpModifier(text: helpText))
    }
}

private struct OptionalHelpModifier: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text, !text.isEmpty {
            content.help(text)
        } else {
            content
        }
    }
}

/// Reusable compact agent monogram badge matching `docs/design-tokens.md`.
struct AgentBadgeView: View {
    let agent: AgentKind
    let theme: RexTheme
    var size: CGFloat = 22
    var cornerRadius: CGFloat = 6
    var statusColor: Color?
    var isBreathing: Bool = false
    var isCircular: Bool = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if isCircular {
                    Circle()
                        .fill(theme.agentTint(for: agent))
                        .overlay {
                            Circle()
                                .strokeBorder(
                                    theme.agentColor(for: agent).opacity(0.28), lineWidth: 1)
                        }
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(theme.agentTint(for: agent))
                        .overlay {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    theme.agentColor(for: agent).opacity(0.22), lineWidth: 1)
                        }
                }
            }
            .overlay {
                Text(verbatim: agent.monogram)
                    .font(
                        .system(
                            size: agent == .shell ? max(8.5, size * 0.40) : max(10, size * 0.48),
                            weight: .semibold,
                            design: .monospaced
                        )
                    )
                    .foregroundStyle(theme.agentColor(for: agent))
            }
            .frame(width: size, height: size)

            if let statusColor {
                // 8.5pt with a 1.5pt inner ring matches the old 7pt dot with a centred stroke.
                BreathingDotView(
                    color: statusColor,
                    size: 8.5,
                    ringColor: theme.bgPanel,
                    ringWidth: 1.5,
                    isBreathing: isBreathing,
                    dimmedOpacity: 0.36
                )
                .frame(width: 8.5, height: 8.5)
                .offset(x: 2.75, y: -2.75)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Subtle breathing status dot (quiet non-blue amber when working; honors Reduce Motion).
struct StatusDotView: View {
    let color: Color
    var size: CGFloat = 7
    var breathing: Bool = false

    var body: some View {
        if breathing {
            BreathingDotView(color: color, size: size, isBreathing: true)
                .frame(width: size, height: size)
        } else {
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
    }
}
