import SwiftUI

/// Crisp max-3-line triage card for Pulse.
/// When `block.prompt != nil`, mounts the strict fixed-height (`52pt`) `InlinePromptBar` below.
struct SessionCardView: View {
    @Environment(\.rexTheme) private var theme

    let block: BlockSummary
    let isSelected: Bool
    var showsSourceBadge: Bool = false
    let referenceDate: Date
    let isAnsweringPrompt: Bool
    let onOpen: () -> Void
    let onAnswerPrompt: (PromptCard, PromptOption, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Line 1: Agent mark + Title + pin/mute + status dot + relative time
            HStack(spacing: 8) {
                AgentMark(agent: block.agent)

                Text(block.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)

                if block.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.accent)
                }

                if block.muted {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                }

                Spacer(minLength: 4)

                if block.state == .working, let progress = block.progress {
                    Text("\(progress)%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.statusWorking)
                }

                StatusDot(state: block.state)

                Text(RexTime.relativeString(from: block.updatedAt, relativeTo: referenceDate))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .frame(minWidth: 22, alignment: .trailing)
            }

            if block.state == .working, let progress = block.progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(theme.bgElevated)
                            .frame(height: 2)
                        Capsule()
                            .fill(theme.statusWorking)
                            .frame(
                                width: geo.size.width * CGFloat(max(0, min(100, progress))) / 100.0,
                                height: 2
                            )
                    }
                }
                .frame(height: 2)
            }

            // Line 2: Body (`lastWords` or prompt question)
            Text(bodySnippet)
                .font(.system(size: 14, weight: block.unread ? .medium : .regular))
                .foregroundStyle(block.unread ? theme.textStrong : theme.text)
                .lineLimit(block.prompt != nil ? 1 : 2)
                .fixedSize(horizontal: false, vertical: true)

            // Line 3: Quiet single-line meta strip (separate segments prevent middle-chop merges)
            HStack(spacing: 5) {
                if showsSourceBadge || block.isHerdr {
                    Text(block.sourceBadgeLabel)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(block.isHerdr ? theme.accent : theme.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            block.isHerdr ? theme.accentTint : theme.bgElevated,
                            in: Capsule()
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1.0)
                }

                if let branch = block.branch, !branch.isEmpty {
                    Text(block.dirty ? "\(branch)*" : branch)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(0.4)

                    Text("·")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim.opacity(0.65))
                }

                Text("\(block.sessionLabel) › \(block.windowLabel)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0.8)

                if !block.ports.isEmpty {
                    Text("· " + block.ports.prefix(2).map { ":\($0)" }.joined(separator: " "))
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.accent)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1.0)
                }

                if block.voiceAttached {
                    HStack(spacing: 3) {
                        Image(systemName: "waveform")
                            .font(.system(size: 9, weight: .bold))
                        Text("voice")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(theme.statusDone)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(theme.statusDoneTint, in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1.0)
                }

                if block.elevatedChildStatus {
                    Text("child")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.statusBlocked)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(theme.statusBlockedTint, in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1.0)
                }

                Spacer(minLength: 2)

                if block.unread {
                    if block.unreadCount > 1 {
                        Text("\(block.unreadCount)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.primaryText)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(theme.accent, in: Capsule())
                    } else {
                        Circle()
                            .fill(theme.accent)
                            .frame(width: 7, height: 7)
                    }
                }
            }

            if block.state == .blocked, let prompt = block.prompt {
                InlinePromptBar(
                    prompt: prompt,
                    isSubmitting: isAnsweringPrompt,
                    onAnswer: { option, confirmed in
                        onAnswerPrompt(prompt, option, confirmed)
                    },
                    onOpenOverflow: onOpen
                )
                .padding(.top, 2)
            }
        }
        .padding(.vertical, RexMetrics.space3)
        .padding(.leading, hasAccentBar ? 14 : RexMetrics.space3)
        .padding(.trailing, RexMetrics.space3)
        .background(
            isSelected ? theme.accentTint.opacity(0.65) : theme.bgPanel,
            in: RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
        )
        .overlay(alignment: .leading) {
            if let barColor = leftAccentColor {
                UnevenRoundedRectangle(
                    topLeadingRadius: RexMetrics.radiusLg,
                    bottomLeadingRadius: RexMetrics.radiusLg,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 0
                )
                .fill(barColor)
                .frame(width: 3)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
                .stroke(cardBorderColor, lineWidth: isSelected ? 1.4 : RexMetrics.hairline)
        )
        .contentShape(RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous))
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .contain)
    }

    private var bodySnippet: String {
        if block.state == .blocked, let prompt = block.prompt, !prompt.question.isEmpty {
            return block.lastWords.isEmpty ? prompt.question : block.lastWords
        }
        return block.lastWords.isEmpty ? block.cwd : block.lastWords
    }

    private var hasAccentBar: Bool {
        block.state == .blocked || block.state == .error
    }

    private var leftAccentColor: Color? {
        switch block.state {
        case .blocked: theme.statusBlocked
        case .error: theme.statusError
        default: nil
        }
    }

    private var cardBorderColor: Color {
        if isSelected {
            return theme.accent
        }
        if block.state == .blocked {
            return theme.statusBlocked.opacity(0.55)
        }
        if block.state == .error {
            return theme.statusError.opacity(0.45)
        }
        return theme.border
    }
}
