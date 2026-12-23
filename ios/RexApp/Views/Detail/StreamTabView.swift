import SwiftUI

struct StreamTabView: View {
    @Environment(\.rexTheme) private var theme

    let block: BlockSummary
    let transcript: TranscriptResponse?
    let supportsTranscript: Bool
    let referenceDate: Date
    let hasFloatingPrompt: Bool
    /// Measured height of the docked prompt card; 0 before its first layout.
    var promptCardHeight: CGFloat = 0
    let onOpenTerminal: () -> Void

    private let bottomID = "rex-stream-bottom"

    /// Room left under the last turn so the docked card never covers it. The card's height
    /// changes with its options and when it is collapsed, so it is measured, not assumed.
    static func bottomReserve(promptShown: Bool, cardHeight: CGFloat) -> CGFloat {
        guard promptShown else { return 24 }

        return cardHeight > 0 ? cardHeight + 28 : 250
    }

    var body: some View {
        let turns = transcript?.turns ?? []
        if !supportsTranscript || (!block.hasTranscript && turns.isEmpty) {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "terminal")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(theme.textDim)
                Text(
                    supportsTranscript
                        ? "No chat transcript for this shell"
                        : "Transcripts require Bridge mode"
                )
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textStrong)
                Text("View live ANSI output without resizing your Mac pane.")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textDim)
                    .multilineTextAlignment(.center)
                Button("Open Terminal") {
                    onOpenTerminal()
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(theme.primaryText)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(theme.primary, in: Capsule())
                Spacer()
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.bg)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if let profile = transcript?.profilePath ?? block.transcriptProfile {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.plaintext")
                                    .font(.system(size: 10, weight: .medium))
                                Text("\(profile) · \(turns.count) turns · zero PTY resize")
                                    .font(.system(size: 11, design: .monospaced))
                            }
                            .foregroundStyle(theme.textDim)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 4)
                        }

                        ForEach(turns) { turn in
                            turnView(turn)
                        }

                        Color.clear
                            .frame(
                                height: Self.bottomReserve(
                                    promptShown: hasFloatingPrompt,
                                    cardHeight: promptCardHeight
                                )
                            )
                            .id(bottomID)
                    }
                    .padding(.horizontal, RexMetrics.space4)
                    .padding(.top, 10)
                }
                .scrollDismissesKeyboard(.interactively)
                .background(theme.bg)
                .onAppear {
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
                .onChange(of: turns.count) { _, _ in
                    withAnimation(.easeOut(duration: RexMetrics.durBase)) {
                        proxy.scrollTo(bottomID, anchor: .bottom)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func turnView(_ turn: TranscriptTurn) -> some View {
        if turn.role == "user" {
            HStack {
                Spacer(minLength: 32)
                VStack(alignment: .trailing, spacing: 4) {
                    MarkdownMessageView(text: turn.text, fontSize: 15)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .background(
                            theme.accentTint,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(theme.accent.opacity(0.32), lineWidth: 1)
                        )

                    Text(RexTime.relativeString(from: turn.timestamp, relativeTo: referenceDate))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
            }
        } else if turn.role == "system" {
            HStack {
                Spacer()
                MarkdownMessageView(text: turn.text, fontSize: 12)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(theme.bgPanel, in: Capsule())
                    .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                Spacer()
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    AgentMark(agent: block.agent, size: 20)
                    Text(block.agent.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    if let model = turn.model {
                        Text(model)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                    if turn.streaming {
                        HStack(spacing: 4) {
                            StatusDot(state: .working, size: 6)
                            Text("streaming")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(theme.statusWorking)
                        }
                    }
                    Spacer()
                    if let ms = turn.durationMs {
                        Text(formatDuration(ms))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                    Text(RexTime.relativeString(from: turn.timestamp, relativeTo: referenceDate))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }

                if !turn.tools.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(turn.tools) { tool in
                            ToolCallPillView(tool: tool)
                        }
                    }
                }

                if !turn.text.isEmpty {
                    MarkdownMessageView(text: turn.text, fontSize: 15)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                theme.bgPanel,
                in: RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusLg, style: .continuous)
                    .stroke(theme.border, lineWidth: RexMetrics.hairline)
            )
        }
    }

    private func formatDuration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        return String(format: "%.1fs", Double(ms) / 1000.0)
    }
}

private struct ToolCallPillView: View {
    @Environment(\.rexTheme) private var theme
    let tool: TranscriptToolCall
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard tool.outputPreview != nil else { return }
                withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: statusIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(statusColor)

                    Text(tool.name)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textStrong)

                    Text(tool.summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if tool.outputPreview != nil {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(theme.textDim)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    theme.bgElevated,
                    in: RoundedRectangle(cornerRadius: RexMetrics.radiusSm, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: RexMetrics.radiusSm, style: .continuous)
                        .stroke(
                            tool.status == "blocked"
                                ? theme.statusBlocked.opacity(0.55) : theme.border,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)

            if expanded, let preview = tool.outputPreview {
                Text(preview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private var statusIcon: String {
        switch tool.status {
        case "ok": "checkmark.circle.fill"
        case "running": "clock.fill"
        case "blocked": "exclamationmark.circle.fill"
        case "error": "xmark.circle.fill"
        default: "circle"
        }
    }

    private var statusColor: Color {
        switch tool.status {
        case "ok": theme.statusDone
        case "running": theme.statusWorking
        case "blocked": theme.statusBlocked
        case "error": theme.statusError
        default: theme.statusIdle
        }
    }
}
