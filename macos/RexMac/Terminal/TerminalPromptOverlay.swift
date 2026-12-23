import RexCore
import RexCoreUI
import SwiftUI

/// Floating bottom-docked Prompt Card over the terminal viewport (docs/design-tokens.md §4).
///
/// Invariants:
/// - Floats over the bottom edge of the terminal without shrinking PTY height (zero reflow).
/// - Every `PromptOption` row is locked to `48pt` (`RexMetrics.promptRowHeight`).
/// - Confirming a `requiresConfirm` option replaces ONLY that row in-place (`48pt` -> `48pt`)
///   with `[Cancel] [Confirm]` via a 120 ms cross-fade — zero vertical shift!
/// - Starts subdued (`opacity = 0.70`) and ignores clicks for `prompt.armDelayMs` (300 ms default).
struct TerminalPromptOverlay: View {
    let prompt: PromptCard
    let theme: RexTheme
    let isSubmitting: Bool
    let onAnswer: (_ option: PromptOption, _ confirmed: Bool) -> Void
    let onDismissFocus: () -> Void

    @State private var isArmed = false
    @State private var confirmingOptionId: String?
    @State private var collapsed = false

    private var promptIdentity: String {
        "\(prompt.promptId)|\(prompt.fingerprint)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar

            if !collapsed {
                Rectangle()
                    .fill(theme.border)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: prompt.question)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(2)

                    if let command = prompt.commandPreview, !command.isEmpty {
                        Text(verbatim: command)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(theme.statusWorking)
                            .lineLimit(2)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(theme.bgInput)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(theme.border, lineWidth: 1)
                            }
                    }

                    VStack(spacing: 6) {
                        ForEach(prompt.options) { option in
                            optionRow(option)
                        }
                    }
                }
                .padding(12)
            }
        }
        .background(theme.bgPanel.opacity(0.97))
        .clipShape(RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
                .strokeBorder(theme.statusBlocked.opacity(0.55), lineWidth: 1)
        }
        .shadow(color: .black.opacity(theme.isLight ? 0.14 : 0.45), radius: 18, y: 6)
        .opacity(isArmed ? 1.0 : 0.70)
        .animation(.easeOut(duration: RexMetrics.durFast), value: isArmed)
        .task(id: promptIdentity) {
            isArmed = false
            confirmingOptionId = nil
            let delayMs = max(0, prompt.armDelayMs > 0 ? prompt.armDelayMs : 300)
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            if !Task.isCancelled {
                isArmed = true
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            StatusDotView(color: theme.statusBlocked, size: 7)

            Text(verbatim: prompt.title.isEmpty ? kindLabel(prompt.kind) : prompt.title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.statusBlocked)
                .lineLimit(1)

            if !isArmed {
                Text(verbatim: "Arming…")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textDim)
            } else if isSubmitting {
                ProgressView()
                    .controlSize(.mini)
            }

            Spacer(minLength: 8)

            NonFocusingButton(
                help: collapsed ? "Expand prompt card" : "Minimize prompt card",
                action: {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        collapsed.toggle()
                    }
                    onDismissFocus()
                }
            ) { hovered in
                Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                    .frame(width: 24, height: 24)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(theme.statusBlockedTint.opacity(0.6))
    }

    @ViewBuilder
    private func optionRow(_ option: PromptOption) -> some View {
        let isConfirming = confirmingOptionId == option.optionId

        ZStack {
            if isConfirming {
                HStack(spacing: 8) {
                    NonFocusingButton(
                        disabled: !isArmed || isSubmitting,
                        action: {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                confirmingOptionId = nil
                            }
                            onDismissFocus()
                        }
                    ) { hovered in
                        Text(verbatim: "Cancel")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.textStrong)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(hovered ? theme.bgHover : theme.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(theme.borderStrong, lineWidth: 1)
                            }
                    }

                    NonFocusingButton(
                        disabled: !isArmed || isSubmitting,
                        action: {
                            guard isArmed, !isSubmitting else {
                                return
                            }
                            confirmingOptionId = nil
                            onAnswer(option, true)
                            onDismissFocus()
                        }
                    ) { hovered in
                        let label = option.confirmLabel ?? "Confirm \(option.shortLabel)"
                        Text(verbatim: label)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.isLight ? Color.white : Color(hex: 0x1A0B0B))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(
                                confirmFill(for: option.style).opacity(hovered ? 0.92 : 1.0)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
                .transition(.opacity)
            } else {
                NonFocusingButton(
                    disabled: !isArmed || isSubmitting,
                    action: {
                        guard isArmed, !isSubmitting else {
                            return
                        }
                        if option.requiresConfirm {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                confirmingOptionId = option.optionId
                            }
                        } else {
                            onAnswer(option, false)
                        }
                        onDismissFocus()
                    }
                ) { hovered in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: option.label)
                                .font(
                                    .system(
                                        size: 12.5, weight: option.isDefault ? .semibold : .medium)
                                )
                                .foregroundStyle(optionTextColor(option))
                                .lineLimit(1)

                            if let desc = option.description, !desc.isEmpty {
                                Text(verbatim: desc)
                                    .font(.system(size: 11))
                                    .foregroundStyle(theme.textDim)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 8)

                        if option.requiresConfirm {
                            Text(verbatim: "Confirm")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(theme.statusWorking)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(theme.statusWorkingTint)
                                .clipShape(Capsule())
                        } else if option.isDefault {
                            Image(systemName: "return")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(theme.accent)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background(optionBackground(option, hovered: hovered))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(optionBorder(option, hovered: hovered), lineWidth: 1)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(height: RexMetrics.promptRowHeight)
        .animation(.easeOut(duration: RexMetrics.durFast), value: isConfirming)
    }

    private func kindLabel(_ kind: PromptKind) -> String {
        switch kind {
        case .permission: "Permission required"
        case .question: "Question"
        case .auth: "Authentication required"
        }
    }

    private func confirmFill(for style: PromptOptionStyle) -> Color {
        switch style {
        case .danger: theme.statusError
        case .warning: theme.statusWorking
        case .primary, .default: theme.statusBlocked
        }
    }

    private func optionTextColor(_ option: PromptOption) -> Color {
        switch option.style {
        case .danger: theme.statusError
        case .warning: theme.statusWorking
        case .primary: theme.textStrong
        case .default: theme.text
        }
    }

    private func optionBackground(_ option: PromptOption, hovered: Bool) -> Color {
        if hovered {
            return theme.bgHover
        }
        switch option.style {
        case .primary:
            return theme.accentTint
        case .danger:
            return theme.statusErrorTint.opacity(0.65)
        case .warning:
            return theme.statusWorkingTint.opacity(0.55)
        case .default:
            return theme.bgElevated
        }
    }

    private func optionBorder(_ option: PromptOption, hovered: Bool) -> Color {
        switch option.style {
        case .primary:
            return theme.accent.opacity(hovered ? 0.85 : 0.45)
        case .danger:
            return theme.statusError.opacity(0.45)
        case .warning:
            return theme.statusWorking.opacity(0.45)
        case .default:
            return hovered ? theme.borderStrong : theme.border
        }
    }
}
