import RexCore
import RexCoreUI
import SwiftUI

/// `Lineage ▾` header popover modeled directly after Reference Screenshot 1.
struct LineageHeaderPopover: View {
    let hostName: String
    let block: BlockSummary
    let lineage: LineageResponse?
    let preferredEditor: PreferredEditor
    let theme: RexTheme
    let onSelectEditor: (PreferredEditor) -> Void
    let onOpenInEditor: (PreferredEditor) -> Void
    let onRevealInFinder: () -> Void
    let onCopyWorktreePath: () -> Void
    let onOpenChangesTab: () -> Void
    let onOpenLineageTab: () -> Void
    let onOpenTranscriptTab: () -> Void
    let onRefreshLineage: () -> Void
    let onSelectEpoch: (LineageEpoch) -> Void
    let onClose: () -> Void

    @State private var showPreviousAgents = true
    @State private var copiedPath = false
    @State private var hoveredRow: String?

    private var epochs: [LineageEpoch] {
        lineage?.previousAgents ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hostAndWorkspaceSection

            hairline

            gitBranchSection

            hairline

            lineageSection
        }
        .padding(.vertical, 6)
        .frame(width: 282)
        .background(theme.bgPanel)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(theme.borderStrong.opacity(0.85), lineWidth: 1)
        }
        .shadow(color: .black.opacity(theme.isLight ? 0.16 : 0.55), radius: 22, y: 10)
    }

    private var hostAndWorkspaceSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(theme.textDim)
                    .frame(width: 18)

                Text(verbatim: hostName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)

                Spacer(minLength: 8)

                NonFocusingButton(
                    help: "Reveal worktree in Finder",
                    action: {
                        onRevealInFinder()
                        onClose()
                    }
                ) { hovered in
                    Image(systemName: "folder")
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                        .frame(width: 26, height: 24)
                        .background(hovered ? theme.bgHover : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)

            HStack(spacing: 0) {
                NonFocusingButton(
                    help: "Open \(block.cwd) in \(preferredEditor.displayName)",
                    action: {
                        onOpenInEditor(preferredEditor)
                        onClose()
                    }
                ) { hovered in
                    HStack(spacing: 10) {
                        Image(systemName: preferredEditor.symbolName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.text)
                            .frame(width: 18)

                        Text(verbatim: "Open in \(preferredEditor.displayName)")
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(1)

                        Spacer(minLength: 4)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .frame(height: 34)
                    .background(hovered ? theme.bgHover : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Menu {
                    ForEach(PreferredEditor.allCases) { editor in
                        Button {
                            onSelectEditor(editor)
                            onOpenInEditor(editor)
                            onClose()
                        } label: {
                            HStack {
                                Text(verbatim: editor.displayName)
                                if editor == preferredEditor {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 28, height: 28)
                        .background(hoveredRow == "editor-menu" ? theme.bgHover : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovered in
                    hoveredRow = hovered ? "editor-menu" : nil
                }
                .padding(.trailing, 6)
            }
            .padding(.horizontal, 4)

            NonFocusingButton(
                help: block.cwd,
                action: {
                    onCopyWorktreePath()
                    copiedPath = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(900))
                        copiedPath = false
                    }
                }
            ) { hovered in
                HStack(spacing: 10) {
                    Image(systemName: copiedPath ? "checkmark" : "plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(copiedPath ? theme.statusDone : theme.textDim)
                        .frame(width: 18)

                    Text(verbatim: copiedPath ? "Copied worktree path" : "Copy worktree path")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(copiedPath ? theme.statusDone : theme.textStrong)
                        .lineLimit(1)

                    Spacer(minLength: 8)
                }
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(hovered ? theme.bgHover : .clear)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.horizontal, 4)
            }
        }
    }

    private var gitBranchSection: some View {
        NonFocusingButton(
            help: block.branch != nil ? "Open Changes diff in Lens Rack" : "No Git branch detected",
            action: {
                onOpenChangesTab()
                onClose()
            }
        ) { hovered in
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.textDim)
                    .frame(width: 18)

                if let branch = block.branch, !branch.isEmpty {
                    Text(verbatim: branch + (block.dirty ? "*" : ""))
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(verbatim: "Open Changes")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if block.diffAdded > 0 || block.diffRemoved > 0 {
                    HStack(spacing: 4) {
                        Text(verbatim: "+\(block.diffAdded)")
                            .foregroundStyle(theme.statusDone)
                        Text(verbatim: "-\(block.diffRemoved)")
                            .foregroundStyle(theme.statusBlocked)
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(hovered ? theme.bgHover : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .padding(.horizontal, 4)
        }
    }

    private var lineageSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: "Lineage")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.textDim)

                Spacer()

                Menu {
                    Button("Open Lineage tab") {
                        onOpenLineageTab()
                        onClose()
                    }
                    Button("Open Transcript tab") {
                        onOpenTranscriptTab()
                        onClose()
                    }
                    Divider()
                    Button("Refresh lineage") {
                        onRefreshLineage()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 24, height: 22)
                        .background(hoveredRow == "lineage-more" ? theme.bgHover : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovered in
                    hoveredRow = hovered ? "lineage-more" : nil
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 2)

            // Expandable blue-accent-bordered `Previous agents` row (Reference Screenshot 1).
            NonFocusingButton(
                help: showPreviousAgents ? "Collapse previous agents" : "Expand previous agents",
                action: {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        showPreviousAgents.toggle()
                    }
                }
            ) { hovered in
                HStack(spacing: 10) {
                    Image(systemName: "cpu")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(theme.textStrong)
                        .frame(width: 18)

                    Text(verbatim: "Previous agents")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(theme.textStrong)

                    Spacer(minLength: 8)

                    Image(systemName: showPreviousAgents ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(
                    showPreviousAgents
                        ? theme.accentTint.opacity(hovered ? 0.9 : 0.45)
                        : (hovered ? theme.bgHover : .clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            showPreviousAgents
                                ? theme.accent : theme.border.opacity(hovered ? 1 : 0),
                            lineWidth: showPreviousAgents ? 1.5 : 1
                        )
                }
                .padding(.horizontal, 6)
            }

            if showPreviousAgents {
                if epochs.isEmpty {
                    Text(verbatim: "No previous agent epochs recorded yet.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textDim)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                } else {
                    VStack(spacing: 1) {
                        ForEach(epochs) { epoch in
                            epochRow(epoch)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.bottom, 2)
    }

    private func epochRow(_ epoch: LineageEpoch) -> some View {
        let kind = agentKind(forSource: epoch.source)
        let dotColor = epoch.current ? theme.statusDone : theme.statusDone.opacity(0.85)
        let title = epoch.title?.isEmpty == false ? epoch.title! : epoch.sessionId
        let age = elapsedLabel(for: epoch)

        return NonFocusingButton(
            help: "Open \(title) in Lineage lens",
            action: {
                onSelectEpoch(epoch)
                onClose()
            }
        ) { hovered in
            HStack(spacing: 10) {
                AgentBadgeView(
                    agent: kind,
                    theme: theme,
                    size: 20,
                    statusColor: dotColor,
                    isCircular: true
                )

                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: epoch.current ? .medium : .regular))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if !age.isEmpty {
                    Text(verbatim: age)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(theme.textDim.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(hovered ? theme.bgHover : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .padding(.horizontal, 4)
        }
    }

    private var hairline: some View {
        Rectangle()
            .fill(theme.border)
            .frame(height: 1)
            .padding(.vertical, 5)
    }

    private func agentKind(forSource source: String) -> AgentKind {
        let lower = source.lowercased()
        if lower.contains("claude") { return .claude }
        if lower.contains("codex") { return .codex }
        if lower.contains("agy") || lower.contains("antigravity") { return .agy }
        return .shell
    }

    private func elapsedLabel(for epoch: LineageEpoch) -> String {
        guard let startISO = epoch.startedAt, let start = RexTime.parseISO(startISO) else {
            return ""
        }
        let end = epoch.endedAt.flatMap { RexTime.parseISO($0) } ?? Date()
        let seconds = max(0, end.timeIntervalSince(start))
        if seconds < 60 {
            return "\(Int(seconds))s"
        }
        if seconds < 3600 {
            return "\(Int(seconds / 60))m"
        }
        let hours = seconds / 3600
        if hours < 24 {
            return String(format: "%.1fh", hours)
        }
        return "\(Int(hours / 24))d"
    }
}
