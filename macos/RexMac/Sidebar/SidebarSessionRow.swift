import RexCore
import RexCoreUI
import SwiftUI

/// High-density native macOS sidebar row for a single Rex block/pane.
/// Refuses first responder (Invariant F3) and never triggers `/focus-mac` on click.
struct SidebarSessionRow: View {
    let block: BlockSummary
    let isSelected: Bool
    var showsSourceBadge: Bool = false
    let preferredEditor: PreferredEditor
    let referenceDate: Date
    let theme: RexTheme

    let onSelect: () -> Void
    let onRename: () -> Void
    let onSplitRight: () -> Void
    let onSplitDown: () -> Void
    let onTogglePin: () -> Void
    let onToggleMute: () -> Void
    let onOpenInEditor: () -> Void
    let onShowInRexApp: () -> Void
    let onClosePane: () -> Void
    let onDestroySession: () -> Void

    var body: some View {
        NonFocusingButton(action: onSelect) { hovered in
            HStack(spacing: 9) {
                AgentBadgeView(
                    agent: block.agent,
                    theme: theme,
                    size: 22,
                    cornerRadius: 6,
                    statusColor: theme.statusColor(for: block.state),
                    isBreathing: block.state == .working
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(verbatim: block.title)
                            .font(
                                .system(
                                    size: 12.5,
                                    weight: isSelected || block.unread ? .semibold : .medium)
                            )
                            .foregroundStyle(
                                isSelected || block.unread ? theme.textStrong : theme.text
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if showsSourceBadge {
                            Text(verbatim: block.sourceBadgeLabel)
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(block.isHerdr ? theme.accent : theme.textDim)
                                .padding(.horizontal, 4)
                                .frame(height: 14)
                                .background(block.isHerdr ? theme.accentTint : theme.bgElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .fixedSize()
                        }

                        if block.pinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(theme.textDim)
                        }

                        if block.muted {
                            Image(systemName: "bell.slash.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(theme.textDim.opacity(0.7))
                        }

                        Spacer(minLength: 4)

                        if block.voiceAttached {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(theme.statusDone)
                        }

                        if block.unread {
                            Circle()
                                .fill(theme.accent)
                                .frame(width: 6, height: 6)
                        }

                        Text(verbatim: relativeAge)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }

                    HStack(spacing: 4) {
                        Text(verbatim: subtitleText)
                            .font(
                                .system(
                                    size: 11, design: subtitleIsMonospace ? .monospaced : .default)
                            )
                            .foregroundStyle(
                                block.state == .blocked
                                    ? theme.statusBlocked.opacity(0.9)
                                    : theme.textDim
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 0)

                        if block.state == .working, let progress = block.progress {
                            Text(verbatim: "\(progress)%")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.statusWorking)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(rowBackground(hovered: hovered))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.accent.opacity(0.55), lineWidth: 1)
                } else if block.state == .blocked && !block.muted {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.statusBlocked.opacity(0.28), lineWidth: 1)
                }
            }
            .opacity(block.muted && !isSelected ? 0.68 : 1.0)
        }
        .contextMenu {
            Button("Rename Pane…") { onRename() }

            if !block.isHerdr {
                Divider()

                Button("Split Right") { onSplitRight() }
                Button("Split Down") { onSplitDown() }
            }

            Divider()

            Button(block.pinned ? "Unpin" : "Pin") { onTogglePin() }
            Button(block.muted ? "Unmute" : "Mute") { onToggleMute() }

            if !block.isRemote {
                Divider()

                Button("Open in \(preferredEditor.displayName)") { onOpenInEditor() }
                Button(block.isHerdr ? "Show in Herdr" : "Show in Rex.app") {
                    onShowInRexApp()
                }
            }

            Divider()

            Button("Close Pane…", role: .destructive) { onClosePane() }
            Button("Destroy Session…", role: .destructive) { onDestroySession() }
        }
    }

    private func rowBackground(hovered: Bool) -> Color {
        if isSelected {
            return theme.accentTint
        }
        if hovered {
            return theme.bgHover.opacity(0.75)
        }
        return .clear
    }

    private var relativeAge: String {
        RexTime.relativeString(from: block.updatedAt, relativeTo: referenceDate)
    }

    private var subtitleIsMonospace: Bool {
        block.branch != nil && block.state != .blocked
    }

    private var subtitleText: String {
        if block.state == .blocked, let question = block.prompt?.question, !question.isEmpty {
            return question
        }
        if let branch = block.branch, !branch.isEmpty {
            let dirtyMark = block.dirty ? "*" : ""
            let repoName = (block.repo?.isEmpty == false) ? block.repo! : block.sessionLabel
            return "\(branch)\(dirtyMark) · \(repoName)"
        }
        if !block.lastWords.isEmpty {
            return block.lastWords
        }
        return "\(block.sessionLabel) › \(block.windowLabel)"
    }
}
