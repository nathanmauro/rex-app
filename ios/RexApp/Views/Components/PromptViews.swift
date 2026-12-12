import SwiftUI
import UIKit

/// Inline prompt bar embedded inside blocked Pulse Session Cards.
/// INVARIANT #6 (anti-thumb-shift): height is STRICTLY locked to `52pt` in BOTH default and
/// confirm states. Confirming an option swaps buttons in-place with zero vertical expansion.
struct InlinePromptBar: View {
    @Environment(\.rexTheme) private var theme

    let prompt: PromptCard
    let isSubmitting: Bool
    let onAnswer: (PromptOption, Bool) -> Void
    let onOpenOverflow: () -> Void

    @State private var pendingConfirmOption: PromptOption?
    @State private var isArmed = false

    var body: some View {
        ZStack {
            if let option = pendingConfirmOption {
                confirmRow(for: option)
                    .transition(.opacity)
            } else {
                defaultRow
                    .transition(.opacity)
            }
        }
        .frame(height: RexMetrics.inlinePromptBarHeight)
        .frame(maxWidth: .infinity)
        .clipped()
        .opacity(isArmed ? 1.0 : 0.70)
        .allowsHitTesting(isArmed && !isSubmitting)
        .animation(.easeOut(duration: RexMetrics.durFast), value: pendingConfirmOption?.optionId)
        .task(id: prompt.fingerprint) {
            pendingConfirmOption = nil
            isArmed = false
            let delayMs = max(0, prompt.armDelayMs)
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            if !Task.isCancelled {
                isArmed = true
            }
        }
    }

    private var defaultRow: some View {
        HStack(spacing: RexMetrics.space2) {
            ForEach(prompt.inlineOptions) { option in
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if option.requiresConfirm {
                        pendingConfirmOption = option
                    } else {
                        onAnswer(option, false)
                    }
                } label: {
                    Text(option.shortLabel)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .foregroundStyle(foreground(for: option.style))
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .padding(.horizontal, 10)
                        .background(
                            background(for: option.style),
                            in: RoundedRectangle(
                                cornerRadius: RexMetrics.radiusMd, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                                .stroke(borderColor(for: option.style), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }

            if prompt.hasOverflowOptions {
                Button(action: onOpenOverflow) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .frame(width: RexMetrics.touchTargetMin, height: 40)
                        .background(
                            theme.bgElevated,
                            in: RoundedRectangle(
                                cornerRadius: RexMetrics.radiusMd, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                                .stroke(theme.border, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More prompt options")
            }
        }
        .padding(.vertical, 6)
    }

    private func confirmRow(for option: PromptOption) -> some View {
        HStack(spacing: RexMetrics.space2) {
            Button {
                pendingConfirmOption = nil
            } label: {
                Text("Cancel")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(
                        theme.bgElevated,
                        in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                            .stroke(theme.borderStrong, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                pendingConfirmOption = nil
                onAnswer(option, true)
            } label: {
                Text(option.confirmLabel ?? "Confirm \(option.shortLabel)")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(theme.isLight ? Color.white : Color(hex: 0x1A0B0A))
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .padding(.horizontal, 10)
                    .background(
                        option.style == .danger ? theme.statusError : theme.statusBlocked,
                        in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 6)
    }

    private func foreground(for style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primaryText
        case .default: theme.textStrong
        case .warning: theme.statusWorking
        case .danger: theme.statusError
        }
    }

    private func background(for style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primary
        case .default: theme.bgElevated
        case .warning: theme.statusWorkingTint
        case .danger: theme.statusErrorTint
        }
    }

    private func borderColor(for style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primary
        case .default: theme.border
        case .warning: theme.statusWorking.opacity(0.45)
        case .danger: theme.statusError.opacity(0.45)
        }
    }
}

/// Floating bottom-docked Prompt Card shown cleanly over BOTH Stream and Terminal tabs.
/// INVARIANT #6: every option row is STRICTLY `48pt` tall; confirming swaps ONLY that row in-place.
/// Floats above the terminal viewport so opening it never triggers PTY resize.
struct DockedPromptCard: View {
    @Environment(\.rexTheme) private var theme

    let prompt: PromptCard
    let isSubmitting: Bool
    let onDismiss: () -> Void
    let onAnswer: (PromptOption, Bool, String?) -> Void

    @State private var pendingConfirmID: String?
    @State private var isArmed = false
    @State private var collapsed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(theme.statusBlocked)
                    .frame(width: 8, height: 8)

                Text(prompt.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.statusBlocked)
                    .lineLimit(1)
                    .layoutPriority(1)

                if collapsed {
                    Text(questionFirstLine)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                }

                Spacer()

                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }

                Button {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        collapsed.toggle()
                    }
                } label: {
                    Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed ? "Expand prompt" : "Collapse prompt")
            }

            if !collapsed {
                // The bridge sends the whole question now, not a one-line header.
                Text(prompt.question)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(8)
                    .fixedSize(horizontal: false, vertical: true)

                if let cmd = prompt.commandPreview, !cmd.isEmpty {
                    Text(cmd)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(theme.statusWorking)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            theme.bgInput, in: RoundedRectangle(cornerRadius: RexMetrics.radiusSm)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: RexMetrics.radiusSm)
                                .stroke(theme.border, lineWidth: 1)
                        )
                }

                VStack(spacing: 6) {
                    ForEach(prompt.options) { option in
                        optionRow(option)
                    }
                }

                if prompt.takesComposerReply || prompt.canDismiss {
                    footer
                }
            }
        }
        .padding(12)
        .background(
            theme.bgPanel,
            in: RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
                .stroke(theme.statusBlocked.opacity(0.6), lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(theme.isLight ? 0.14 : 0.45), radius: 14, y: 4)
        .opacity(isArmed ? 1.0 : 0.70)
        .allowsHitTesting(isArmed && !isSubmitting)
        .animation(.easeOut(duration: RexMetrics.durFast), value: pendingConfirmID)
        .task(id: prompt.fingerprint) {
            // A new question opens expanded, so a card collapsed for the last one cannot hide it.
            collapsed = false
            pendingConfirmID = nil
            isArmed = false
            let delayMs = max(0, prompt.armDelayMs)
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            if !Task.isCancelled {
                isArmed = true
            }
        }
    }

    /// Last row of the card. The reply itself is typed in the message box below, which has the
    /// mic and the paperclip; Dismiss is Escape for when the key bar is hidden.
    private var footer: some View {
        HStack(spacing: 8) {
            if prompt.takesComposerReply {
                Text("Or reply in the message box below")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
            }

            Spacer()

            if prompt.canDismiss {
                Button(action: onDismiss) {
                    Text("Dismiss")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(
                            theme.bgElevated,
                            in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                                .stroke(theme.borderStrong, lineWidth: RexMetrics.hairline)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss question (Escape)")
                .accessibilityIdentifier("prompt-dismiss")
            }
        }
    }

    private var questionFirstLine: String {
        prompt.question.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
    }

    private func optionRow(_ option: PromptOption) -> some View {
        ZStack {
            if pendingConfirmID == option.optionId {
                HStack(spacing: 8) {
                    Button {
                        pendingConfirmID = nil
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.text)
                            .frame(maxWidth: .infinity)
                            .frame(height: RexMetrics.promptRowHeight)
                            .background(
                                theme.bgElevated,
                                in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                                    .stroke(theme.borderStrong, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        pendingConfirmID = nil
                        onAnswer(option, true, nil)
                    } label: {
                        Text(option.confirmLabel ?? "Confirm")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.isLight ? Color.white : Color(hex: 0x1A0B0A))
                            .frame(maxWidth: .infinity)
                            .frame(height: RexMetrics.promptRowHeight)
                            .background(
                                option.style == .danger ? theme.statusError : theme.statusBlocked,
                                in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .transition(.opacity)
            } else {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if option.requiresConfirm {
                        pendingConfirmID = option.optionId
                    } else {
                        onAnswer(option, false, nil)
                    }
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(rowForeground(option.style))
                                .lineLimit(1)
                            if let desc = option.description, !desc.isEmpty {
                                Text(desc)
                                    .font(.system(size: 11))
                                    .foregroundStyle(
                                        option.style == .primary
                                            ? theme.primaryText.opacity(0.78)
                                            : theme.textDim
                                    )
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        if option.requiresConfirm {
                            Image(systemName: "exclamationmark.shield")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(rowForeground(option.style))
                        } else if option.isDefault {
                            Image(systemName: "return")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(rowForeground(option.style).opacity(0.85))
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: RexMetrics.promptRowHeight)
                    .background(
                        rowBackground(option.style),
                        in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                            .stroke(rowBorder(option.style), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .frame(height: RexMetrics.promptRowHeight)
        .clipped()
    }

    private func rowForeground(_ style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primaryText
        case .default: theme.textStrong
        case .warning: theme.statusWorking
        case .danger: theme.statusError
        }
    }

    private func rowBackground(_ style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primary
        case .default: theme.bgElevated
        case .warning: theme.statusWorkingTint
        case .danger: theme.statusErrorTint
        }
    }

    private func rowBorder(_ style: PromptOptionStyle) -> Color {
        switch style {
        case .primary: theme.primary
        case .default: theme.border
        case .warning: theme.statusWorking.opacity(0.45)
        case .danger: theme.statusError.opacity(0.45)
        }
    }
}
