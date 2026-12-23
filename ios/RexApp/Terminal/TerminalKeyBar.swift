import SwiftUI
import UIKit

/// Paged key bar above the composer on the Stream and Terminal tabs: three pages of six keys, a
/// joystick d-pad for the arrows, sticky Ctrl and Alt, and Enter always in reach on the right.
///
/// `onKey` gets every tap, Ctrl and Alt included, and each arrow the d-pad sends.
/// `onLockModifier` gets a long press on Ctrl or Alt.
struct TerminalKeyBar: View {
    @Environment(\.rexTheme) private var theme

    let ctrl: ModifierHold
    let alt: ModifierHold
    let onKey: (BarKey) -> Void
    let onLockModifier: (BarKey) -> Void

    @State private var page: Int? = 0
    @State private var arrowPadOpen = false

    /// Key row plus the page dots; the voice capsule clears this much above the composer.
    static let height: CGFloat = 5 + keyHeight + 11

    private static let keyHeight: CGFloat = 36
    private static let keyGap: CGFloat = 6
    private static let enterWidth: CGFloat = 52

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Self.keyGap) {
                pager

                PlainKeyFace(
                    icon: "return",
                    label: BarKey.enter.label,
                    foreground: theme.accent
                )
                .frame(width: Self.enterWidth, height: Self.keyHeight)
                .keyTap(BarKey.enter) { press(.enter) }
            }
            .padding(.horizontal, RexMetrics.space2)
            .padding(.top, 5)

            pageDots
                .frame(height: 11)
        }
        .frame(height: Self.height)
        .background(theme.bgPanel)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.border)
                .frame(height: RexMetrics.hairline)
        }
        .overlay(alignment: .topTrailing) {
            if arrowPadOpen {
                ArrowPad(onArrow: onKey)
                    .padding(.trailing, RexMetrics.space2)
                    // Lift the pad so its bottom edge sits just above the bar's top edge.
                    .offset(y: -(ArrowPad.height + 8))
                    .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottom)))
            }
        }
    }

    private var pager: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Self.keyGap) {
                ForEach(Array(KeyBarModel.pages.enumerated()), id: \.offset) { index, keys in
                    HStack(spacing: Self.keyGap) {
                        ForEach(keys) { key in
                            cell(for: key)
                                .frame(maxWidth: .infinity)
                                .frame(height: Self.keyHeight)
                        }
                    }
                    .containerRelativeFrame(.horizontal)
                    .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        .frame(height: Self.keyHeight)
    }

    @ViewBuilder
    private func cell(for key: BarKey) -> some View {
        switch key {
        case .ctrl:
            ModifierKeyFace(key: key, hold: ctrl)
                .modifierGestures(key, hold: ctrl, onTap: { press(key) }, onLock: { lock(key) })

        case .alt:
            ModifierKeyFace(key: key, hold: alt)
                .modifierGestures(key, hold: alt, onTap: { press(key) }, onLock: { lock(key) })

        case .dpad:
            DpadKey(
                padOpen: arrowPadOpen,
                onArrow: { arrow in
                    arrowPadOpen = false
                    onKey(arrow)
                },
                onTap: {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        arrowPadOpen.toggle()
                    }
                }
            )

        default:
            PlainKeyFace(
                icon: nil,
                label: key.label,
                foreground: key == .ctrlC ? theme.statusBlocked : theme.textStrong
            )
            .keyTap(key) { press(key) }
        }
    }

    private var pageDots: some View {
        HStack(spacing: 4) {
            ForEach(KeyBarModel.pages.indices, id: \.self) { index in
                Circle()
                    .fill(theme.textStrong.opacity(index == (page ?? 0) ? 1 : 0.3))
                    .frame(width: 3.5, height: 3.5)
            }
        }
        .accessibilityHidden(true)
    }

    /// Any key other than an arrow closes the arrow pad: there is no outside tap to catch here.
    private func press(_ key: BarKey) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        if arrowPadOpen {
            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                arrowPadOpen = false
            }
        }

        onKey(key)
    }

    private func lock(_ key: BarKey) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        onLockModifier(key)
    }
}

// MARK: - Key faces

private struct PlainKeyFace: View {
    @Environment(\.rexTheme) private var theme

    let icon: String?
    let label: String
    let foreground: Color

    var body: some View {
        Group {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
            } else {
                Text(label)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.borderStrong, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

/// Off looks like any key, one-shot is tinted, locked is filled solid.
private struct ModifierKeyFace: View {
    @Environment(\.rexTheme) private var theme

    let key: BarKey
    let hold: ModifierHold

    var body: some View {
        Text(key.label)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(fill, in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(hold.isActive ? theme.accent : theme.borderStrong, lineWidth: 1)
            )
            .contentShape(Rectangle())
    }

    private var fill: Color {
        switch hold {
        case .off: theme.bgElevated
        case .once: theme.accent.opacity(0.22)
        case .locked: theme.accent
        }
    }

    private var foreground: Color {
        switch hold {
        case .off: theme.textStrong
        case .once: theme.accent
        case .locked: theme.primaryText
        }
    }
}

extension View {
    fileprivate func keyTap(_ key: BarKey, action: @escaping () -> Void) -> some View {
        onTapGesture(perform: action)
            .accessibilityElement()
            .accessibilityLabel(key.spoken)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("keybar-\(key.rawValue)")
    }

    /// Tap arms the modifier for one key, long press locks it, tap again releases it.
    fileprivate func modifierGestures(
        _ key: BarKey,
        hold: ModifierHold,
        onTap: @escaping () -> Void,
        onLock: @escaping () -> Void
    ) -> some View {
        let heldAs =
            switch hold {
            case .off: "Off"
            case .once: "On for the next key"
            case .locked: "Locked"
            }

        return
            onTapGesture(perform: onTap)
            .onLongPressGesture(minimumDuration: 0.4, perform: onLock)
            .accessibilityElement()
            .accessibilityLabel(key.spoken)
            .accessibilityValue(heldAs)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("keybar-\(key.rawValue)")
    }
}

// MARK: - D-pad

/// The arrows as one key. Drag from where the thumb lands to hold a direction, which repeats
/// until the thumb lifts or returns to the middle; tap for a small pad of four arrow buttons.
/// The d-pad owns every drag that starts on it, so left and right never turn the page.
private struct DpadKey: View {
    @Environment(\.rexTheme) private var theme

    let padOpen: Bool
    let onArrow: (BarKey) -> Void
    let onTap: () -> Void

    @State private var held: BarKey?
    @State private var strayed = false

    // A held direction sends once, waits, then repeats steadily: the official Herdr bar's timing.
    private static let repeatDelay: Duration = .milliseconds(380)
    private static let repeatInterval: Duration = .milliseconds(70)
    private static let deadZone: CGFloat = 12
    private static let tapSlop: CGFloat = 10

    var body: some View {
        let lit = held != nil || padOpen

        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(held != nil ? theme.accent : theme.textStrong)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                lit ? theme.accent.opacity(0.22) : theme.bgElevated,
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(lit ? theme.accent : theme.borderStrong, lineWidth: 1)
            )
            .contentShape(Rectangle())
            .highPriorityGesture(drag)
            .task(id: held) { await repeatHeldArrow() }
            .accessibilityElement()
            .accessibilityLabel(BarKey.dpad.spoken)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("keybar-dpad")
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let dx = value.translation.width
                let dy = value.translation.height

                if abs(dx) > Self.tapSlop || abs(dy) > Self.tapSlop {
                    strayed = true
                }

                held = KeyBarModel.dpadDirection(dx: dx, dy: dy, deadZone: Self.deadZone)
            }
            .onEnded { _ in
                let wasTap = !strayed

                held = nil
                strayed = false

                if wasTap {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onTap()
                }
            }
    }

    private func repeatHeldArrow() async {
        guard let direction = held else { return }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onArrow(direction)

        try? await Task.sleep(for: Self.repeatDelay)

        while !Task.isCancelled {
            onArrow(direction)
            try? await Task.sleep(for: Self.repeatInterval)
        }
    }
}

/// Four buttons for single, exact arrow presses: up on top, left-down-right beneath.
private struct ArrowPad: View {
    @Environment(\.rexTheme) private var theme

    let onArrow: (BarKey) -> Void

    private static let buttonHeight: CGFloat = 42
    private static let gap: CGFloat = 6

    /// Two rows of buttons inside the padding.
    static let height: CGFloat = 2 * buttonHeight + 3 * gap

    var body: some View {
        VStack(spacing: Self.gap) {
            button(.up, icon: "arrow.up")

            HStack(spacing: Self.gap) {
                button(.left, icon: "arrow.left")
                button(.down, icon: "arrow.down")
                button(.right, icon: "arrow.right")
            }
        }
        .padding(Self.gap)
        .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(theme.borderStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
    }

    private func button(_ key: BarKey, icon: String) -> some View {
        PlainKeyFace(icon: icon, label: key.label, foreground: theme.textStrong)
            .frame(width: 48, height: Self.buttonHeight)
            .keyTap(key) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onArrow(key)
            }
    }
}
