import AppKit
import RexCore
import RexCoreUI
import SwiftUI

private enum CommandFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case failed = "Failed"
    case running = "Running"

    var id: String { rawValue }

    var compactTitle: String {
        switch self {
        case .all: "All"
        case .failed: "Fail"
        case .running: "Run"
        }
    }
}

/// Expanded command output stays a bounded panel instead of growing the card without limit.
enum CommandOutputLayout {
    static let maxPanelHeight: CGFloat = 320
    static let previewLineLimit = 200
    static let fontSize: CGFloat = 11
    static let contentMaxWidth: CGFloat = 1100

    static let lineHeight: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        return NSLayoutManager().defaultLineHeight(for: font)
    }()

    /// First `limit` lines plus the total line count, so the view can offer "Show all".
    static func preview(_ text: String, limit: Int = previewLineLimit) -> (
        text: String, totalLines: Int, isTruncated: Bool
    ) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > limit else {
            return (text, lines.count, false)
        }
        return (lines.prefix(limit).joined(separator: "\n"), lines.count, true)
    }
}

/// Native SwiftUI Commands lens (§3.1, §5.4). Uses `Text(verbatim:)` for all command & output text.
struct CommandsLensView: View {
    let store: LensStore
    let block: BlockSummary
    let theme: RexTheme
    let onJumpToPTY: (String) -> Void
    let onReturnFocusToTerminal: () -> Void

    @State private var filter: CommandFilter = .all
    @State private var searchQuery = ""
    @State private var expandedIDs: Set<String> = []
    @State private var loadingOverflowIDs: Set<String> = []
    @State private var showAllOutputIDs: Set<String> = []

    private var response: CommandsResponse? {
        store.commandsByBlock[block.blockId]
    }

    private var isLoading: Bool {
        store.commandsLoading.contains(block.blockId)
    }

    private var errorMessage: String? {
        store.commandsErrors[block.blockId]
    }

    private var allCommands: [CommandRecord] {
        response?.commands ?? []
    }

    private var filteredCommands: [CommandRecord] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allCommands.filter { record in
            switch filter {
            case .all:
                break
            case .failed:
                let isFail =
                    record.status.lowercased() == "error"
                    || (record.exitCode != nil && record.exitCode != 0)
                if !isFail { return false }
            case .running:
                if record.status.lowercased() != "running" { return false }
            }

            guard !needle.isEmpty else { return true }
            return record.command.lowercased().contains(needle)
                || (record.description?.lowercased().contains(needle) ?? false)
                || (record.agentId?.lowercased().contains(needle) ?? false)
                || (record.outputPreview?.lowercased().contains(needle) ?? false)
        }
    }

    private var failedCount: Int {
        allCommands.filter {
            $0.status.lowercased() == "error" || ($0.exitCode != nil && $0.exitCode != 0)
        }.count
    }

    private var runningCount: Int {
        allCommands.filter { $0.status.lowercased() == "running" }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(theme.border).frame(height: 1)

            Group {
                if let errorMessage, response == nil {
                    errorState(errorMessage)
                } else if isLoading && response == nil {
                    loadingState
                } else if allCommands.isEmpty {
                    emptyState(
                        title: block.hasTranscript
                            ? "No commands recorded yet" : "Shell pane — no command log",
                        subtitle: block.hasTranscript
                            ? "Executed Bash / shell tool calls will stream here with exit codes and previews."
                            : "No resolved agent transcript is attached to this shell pane."
                    )
                } else if filteredCommands.isEmpty {
                    emptyState(
                        title: "No matching commands",
                        subtitle: "Adjust the status filter or clear the search query."
                    )
                } else {
                    commandList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(theme.bgPanel)
        .onAppear {
            if response == nil && !isLoading {
                Task { await store.loadCommands(blockId: block.blockId, force: false) }
            }
        }
    }

    // MARK: - Filter & Search Bar

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                // Full capsules, then short labels, then a menu: never truncated "Fa…" capsules.
                ViewThatFits(in: .horizontal) {
                    filterCapsules(compact: false)
                    filterCapsules(compact: true)
                    filterMenu
                }

                Button {
                    Task { await store.loadCommands(blockId: block.blockId, force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("Refresh Commands")
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textDim)
                TextField("Filter commands…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(theme.textStrong)
                    .onExitCommand {
                        onReturnFocusToTerminal()
                    }
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                        onReturnFocusToTerminal()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textDim)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.bgInput)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: CommandOutputLayout.contentMaxWidth)
        .frame(maxWidth: .infinity)
    }

    private func count(for item: CommandFilter) -> Int {
        switch item {
        case .all: allCommands.count
        case .failed: failedCount
        case .running: runningCount
        }
    }

    private func filterCapsules(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            ForEach(CommandFilter.allCases) { item in
                filterCapsule(item, compact: compact)
            }
            Spacer(minLength: 4)
        }
    }

    private func filterCapsule(_ item: CommandFilter, compact: Bool) -> some View {
        let isActive = filter == item
        return Button {
            filter = item
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: compact ? item.compactTitle : item.rawValue)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                Text(verbatim: "\(count(for: item))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isActive ? theme.text : theme.textDim)
            }
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isActive ? theme.textStrong : theme.textDim)
            .padding(.horizontal, compact ? 7 : 9)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(isActive ? theme.bgElevated : Color.clear)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        isActive ? theme.borderStrong : theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private var filterMenu: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(CommandFilter.allCases) { item in
                    Button("\(item.rawValue) (\(count(for: item)))") {
                        filter = item
                    }
                }
            } label: {
                Text(verbatim: "\(filter.rawValue) \(count(for: filter))")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .focusable(false)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Command Rows

    private var commandList: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 6) {
                if response?.hasMore == true {
                    Button {
                        Task { await store.loadOlderCommands(blockId: block.blockId) }
                    } label: {
                        HStack(spacing: 6) {
                            if isLoading {
                                ProgressView().controlSize(.mini)
                            }
                            Text(verbatim: "Load older commands")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.accent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(theme.bgElevated)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(theme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                ForEach(filteredCommands) { record in
                    commandCard(record)
                }
            }
            .padding(10)
            // Keep the command and its duration readable in the expanded ultrawide overlay.
            .frame(maxWidth: CommandOutputLayout.contentMaxWidth)
            .frame(maxWidth: .infinity)
        }
    }

    private func commandCard(_ record: CommandRecord) -> some View {
        let isExpanded = expandedIDs.contains(record.id)
        let overflowKey = record.outputMediaId.map { "\(block.blockId)|\($0)" }
        let fullOutput = overflowKey.flatMap { store.overflowTextCache[$0] }
        let displayOutput = fullOutput ?? record.outputPreview

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded {
                    expandedIDs.remove(record.id)
                } else {
                    expandedIDs.insert(record.id)
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                        .frame(width: 10)

                    exitPill(for: record)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: record.command)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(isExpanded ? 4 : 1)
                            .truncationMode(.tail)

                        HStack(spacing: 6) {
                            if let desc = record.description, !desc.isEmpty {
                                Text(verbatim: desc)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(theme.textDim)
                                    .lineLimit(1)
                            }
                            if let agentId = record.agentId, !agentId.isEmpty {
                                let label = store.stageMetadata(
                                    agentId: agentId, for: block.blockId
                                ).label
                                Text(verbatim: label)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(theme.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(theme.accentTint)
                                    )
                                    .lineLimit(1)
                            } else {
                                Text(verbatim: record.turnId)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(theme.textDim.opacity(0.7))
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    if let dur = LensFormatting.duration(record.durationMs) {
                        Text(verbatim: dur)
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(theme.textDim)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if isExpanded {
                Rectangle().fill(theme.border).frame(height: 1)
                VStack(alignment: .leading, spacing: 8) {
                    if let cwd = record.cwd, !cwd.isEmpty {
                        Text(verbatim: "cwd: \(cwd)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                            .textSelection(.enabled)
                    }

                    if let displayOutput, !displayOutput.isEmpty {
                        outputPanel(displayOutput, recordId: record.id)
                    } else {
                        Text(verbatim: "No output preview captured.")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.textDim)
                    }

                    HStack(spacing: 8) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(record.command, forType: .string)
                            store.statusBanner = "Command copied"
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.text)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(theme.bgHover)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusable(false)

                        Button {
                            onJumpToPTY(record.turnId)
                        } label: {
                            Text(verbatim: "Jump PTY ↗")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(theme.accentTint)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusable(false)

                        if let mediaId = record.outputMediaId, fullOutput == nil {
                            Button {
                                loadingOverflowIDs.insert(record.id)
                                Task {
                                    _ = await store.loadOverflowText(
                                        blockId: block.blockId,
                                        mediaId: mediaId
                                    )
                                    loadingOverflowIDs.remove(record.id)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if loadingOverflowIDs.contains(record.id) {
                                        ProgressView().controlSize(.mini)
                                    }
                                    Text(verbatim: "Load full output")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .foregroundStyle(theme.textStrong)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(theme.bgHover)
                                )
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }

                        Spacer()
                    }
                }
                .padding(10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.bgElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func outputPanel(_ output: String, recordId: String) -> some View {
        let showsAll = showAllOutputIDs.contains(recordId)
        let preview = CommandOutputLayout.preview(output)
        let text = showsAll ? output : preview.text
        let visibleLines =
            showsAll
            ? preview.totalLines : min(preview.totalLines, CommandOutputLayout.previewLineLimit)
        let naturalHeight = CGFloat(visibleLines) * CommandOutputLayout.lineHeight
        let needsVerticalScroll = naturalHeight > CommandOutputLayout.maxPanelHeight

        VStack(alignment: .leading, spacing: 6) {
            Group {
                if needsVerticalScroll {
                    ScrollView([.horizontal, .vertical], showsIndicators: true) {
                        outputText(text)
                    }
                    .frame(height: CommandOutputLayout.maxPanelHeight)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        outputText(text)
                    }
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.bgInput)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            )

            if preview.isTruncated {
                Button {
                    if showsAll {
                        showAllOutputIDs.remove(recordId)
                    } else {
                        showAllOutputIDs.insert(recordId)
                    }
                } label: {
                    Text(
                        verbatim: showsAll
                            ? "Show first \(CommandOutputLayout.previewLineLimit) lines"
                            : "Show all \(preview.totalLines) lines"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.accent)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
    }

    private func outputText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: CommandOutputLayout.fontSize, design: .monospaced))
            .foregroundStyle(theme.text)
            .textSelection(.enabled)
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func exitPill(for record: CommandRecord) -> some View {
        let lower = record.status.lowercased()
        let text: String
        let color: Color
        if lower == "running" {
            text = "…"
            color = theme.statusWorking
        } else if let code = record.exitCode {
            text = "\(code)"
            color = code == 0 ? theme.statusDone : theme.statusError
        } else if lower == "ok" {
            text = "0"
            color = theme.statusDone
        } else if lower == "error" {
            text = "!"
            color = theme.statusError
        } else {
            text = "?"
            color = theme.statusIdle
        }

        return Text(verbatim: text)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(color)
            .frame(minWidth: 22)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(color.opacity(0.15))
            )
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(verbatim: "Loading commands…")
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
        }
    }

    private func emptyState(title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.system(size: 20))
                .foregroundStyle(theme.textDim.opacity(0.6))
            Text(verbatim: title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.text)
            Text(verbatim: subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(theme.textDim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }
        .padding(24)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 20))
                .foregroundStyle(theme.statusError)
            Text(verbatim: message)
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
            Button {
                Task { await store.loadCommands(blockId: block.blockId, force: true) }
            } label: {
                Text(verbatim: "Retry")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textStrong)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(theme.bgElevated))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6).strokeBorder(
                            theme.borderStrong, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)
        }
        .padding(24)
    }
}
