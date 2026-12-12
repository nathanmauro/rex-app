import Foundation
import RexCore
import RexCoreUI
import SwiftUI

/// Native SwiftUI Lineage lens crafted after Reference Screenshot 1:
/// phase-grouped workflow verdict list (`Review 5/5`, `Fix 1/1`, `Merge 2/2`, `Verify 3/3`),
/// dark circular provider badge + crisp status dot, bold `13pt` stage label, trailing duration &
/// tool count, and a 1-line summary decoded from the agent's JSON result. Uses `Text(verbatim:)`
/// everywhere.
struct LineageLensView: View {
    let store: LensStore
    let block: BlockSummary
    let theme: RexTheme

    @State private var collapsedPhases: Set<String> = []
    @State private var showPreviousAgents = false
    @State private var hoveredStageId: String?

    private var lineage: LineageResponse? {
        store.lineageByBlock[block.blockId]
    }

    private var isLoading: Bool {
        store.lineageLoading.contains(block.blockId)
    }

    private var errorMessage: String? {
        store.lineageErrors[block.blockId]
    }

    private var activeRun: LineageRun? {
        guard let lineage else { return nil }
        if let id = store.selectedRunId(for: block.blockId),
            let found = lineage.runs.first(where: { $0.runId == id })
        {
            return found
        }
        return lineage.runs.first
    }

    var body: some View {
        Group {
            if let lineage {
                VStack(spacing: 0) {
                    if let errorMessage {
                        inlineErrorBar(errorMessage)
                    }
                    if hasContent(lineage) {
                        contentList(lineage)
                    } else {
                        emptyState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else if let errorMessage {
                errorState(errorMessage)
            } else {
                // No response and no error means the first load is pending or about to start;
                // showing the empty state here flashed "No workflow runs" on every open.
                loadingState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bgPanel)
        .onAppear {
            if lineage == nil && !isLoading {
                Task { await store.loadLineage(blockId: block.blockId, force: false) }
            }
        }
    }

    private func hasContent(_ response: LineageResponse) -> Bool {
        !response.runs.isEmpty || !response.agents.isEmpty || !response.previousAgents.isEmpty
    }

    // MARK: - Main Scrollable List

    private func contentList(_ response: LineageResponse) -> some View {
        // Plain VStack: the list is small, and LazyVStack rendered blank in off-Space windows.
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if !response.runs.isEmpty {
                    runHeaderSection(response)
                }

                if let run = activeRun {
                    let sortedPhases = run.phases.sorted { $0.index < $1.index }
                    ForEach(sortedPhases) { phase in
                        phaseSection(runId: run.runId, phase: phase)
                    }
                }

                if !response.agents.isEmpty {
                    standaloneAgentsSection(response.agents)
                }

                if !response.previousAgents.isEmpty {
                    previousAgentsSection(response.previousAgents)
                }

                if response.truncated {
                    Text(verbatim: "Older lineage records truncated by bridge cap.")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textDim)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                }
            }
            .padding(.bottom, 16)
        }
    }

    // MARK: - Run Selector & Stats Header

    private func runHeaderSection(_ response: LineageResponse) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if response.runs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(response.runs) { run in
                                let isSelected = run.runId == activeRun?.runId
                                Button {
                                    store.selectRun(run.runId, for: block.blockId)
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(
                                                toneColor(
                                                    LensFormatting.verdictTone(
                                                        status: run.status, verdict: nil))
                                            )
                                            .frame(width: 6, height: 6)
                                        Text(verbatim: run.name)
                                            .font(
                                                .system(
                                                    size: 12,
                                                    weight: isSelected ? .semibold : .medium)
                                            )
                                            .foregroundStyle(
                                                isSelected ? theme.textStrong : theme.textDim)
                                        if let dur = LensFormatting.duration(run.durationMs) {
                                            Text(verbatim: dur)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(theme.textDim)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? theme.bgElevated : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? theme.borderStrong : theme.border,
                                                lineWidth: 1
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                                .focusable(false)
                            }
                        }
                    }
                } else if let run = activeRun {
                    HStack(spacing: 6) {
                        Text(verbatim: run.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                        statusPill(run.status)
                    }
                    Spacer(minLength: 4)
                }

                Button {
                    Task { await store.loadLineage(blockId: block.blockId, force: true) }
                } label: {
                    Group {
                        if isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.textDim)
                        }
                    }
                    .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isLoading)
                .help("Refresh Lineage")
            }

            if let run = activeRun {
                // Drop the host, then tokens, before anything wraps character by character.
                ViewThatFits(in: .horizontal) {
                    runMetaRow(run, response: response, showsTokens: true, showsHost: true)
                    runMetaRow(run, response: response, showsTokens: true, showsHost: false)
                    runMetaRow(run, response: response, showsTokens: false, showsHost: false)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: 1)
        }
    }

    private func runMetaRow(
        _ run: LineageRun,
        response: LineageResponse,
        showsTokens: Bool,
        showsHost: Bool
    ) -> some View {
        HStack(spacing: 10) {
            if response.runs.count > 1 {
                statusPill(run.status)
            }
            if let dur = LensFormatting.duration(run.durationMs) {
                metaLabel(icon: "clock", text: dur)
                    .help("Run duration")
            }
            metaLabel(icon: "person.2", text: "\(run.agentCount)")
                .help("\(run.agentCount) agents")
            if let tools = run.totalToolCalls {
                metaLabel(icon: "wrench", text: LineageSummaryParser.toolCallsText(tools))
            }
            if showsTokens, let tokens = LensFormatting.tokenCount(run.totalTokens) {
                metaLabel(icon: "gauge.medium", text: tokens)
                    .help("Tokens")
            }
            Spacer(minLength: 0)
            if showsHost {
                Text(verbatim: response.host.name)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func metaLabel(icon: String, text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9.5))
                .foregroundStyle(theme.textDim)
            Text(verbatim: text)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(theme.textDim)
                .lineLimit(1)
        }
        .fixedSize()
    }

    private func inlineErrorBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(theme.statusError)
            Text(verbatim: message)
                .font(.system(size: 11))
                .foregroundStyle(theme.text)
                .lineLimit(2)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button {
                Task { await store.loadLineage(blockId: block.blockId, force: true) }
            } label: {
                Text(verbatim: "Retry")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .disabled(isLoading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(theme.statusErrorTint)
        .overlay(alignment: .bottom) {
            Rectangle().fill(theme.border).frame(height: 1)
        }
        .help("Showing the last loaded lineage; the latest refresh failed.")
    }

    private func statusPill(_ status: String) -> some View {
        let tone = LensFormatting.verdictTone(status: status, verdict: nil)
        let color = toneColor(tone)
        return Text(verbatim: status)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(color.opacity(0.14))
            )
    }

    // MARK: - Collapsible Phase Section (matches Reference Screenshot 1)

    private func phaseSection(runId: String, phase: LineagePhase) -> some View {
        let key = "\(runId):\(phase.index)"
        let isCollapsed = collapsedPhases.contains(key)

        return VStack(alignment: .leading, spacing: 2) {
            Button {
                if isCollapsed {
                    collapsedPhases.remove(key)
                } else {
                    collapsedPhases.insert(key)
                }
            } label: {
                HStack(spacing: 7) {
                    Text(verbatim: LineageSummaryParser.displayPhaseTitle(phase.title))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textDim)
                    Text(verbatim: "\(phase.done)/\(phase.total)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(theme.textDim.opacity(0.75))
                    Spacer(minLength: 4)
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.textDim.opacity(0.6))
                }
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if !isCollapsed {
                ForEach(phase.stages) { stage in
                    stageRow(stage: stage, phaseTitle: phase.title)
                }
            }
        }
    }

    private func stageRow(stage: LineageStage, phaseTitle: String) -> some View {
        let parsed = stage.summary.map(LineageSummaryParser.parse)
        let verdict = stage.verdict ?? parsed?.verdict
        let tone = LensFormatting.verdictTone(status: stage.status, verdict: verdict)
        let isHovered = hoveredStageId == stage.agentId
        let monogram = LensFormatting.providerMonogram(for: stage.model ?? stage.agentId)
        let rawSummary = parsed?.text ?? verdict ?? stage.status
        let cleanedSummary = LineageSummaryParser.cleanRowSummary(rawSummary)
        let summaryText = cleanedSummary.isEmpty ? rawSummary : cleanedSummary
        let chip = LineageSummaryParser.chipVerdict(verdict, status: stage.status)

        return Button {
            store.openStage(
                agentId: stage.agentId,
                label: stage.label,
                verdict: verdict ?? stage.status,
                phaseTitle: phaseTitle,
                for: block.blockId
            )
        } label: {
            HStack(alignment: .center, spacing: 10) {
                providerBadge(monogram: monogram, tone: tone)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: stage.label)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let chip {
                            Text(verbatim: chip)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(toneColor(tone))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(toneColor(tone).opacity(0.14))
                                )
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        HStack(spacing: 6) {
                            if let tools = stage.toolCalls {
                                Text(verbatim: LineageSummaryParser.toolCallsText(tools))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(theme.textDim.opacity(0.78))
                            }
                            if let dur = LensFormatting.duration(stage.durationMs) {
                                Text(verbatim: dur)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(theme.textDim.opacity(0.78))
                            }
                        }
                    }

                    Text(verbatim: summaryText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? theme.bgHover : Color.clear)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            hoveredStageId =
                hovering ? stage.agentId : (hoveredStageId == stage.agentId ? nil : hoveredStageId)
        }
        .help(stage.hasTranscript ? "Open \(stage.label) transcript tab" : stage.label)
    }

    // MARK: - Standalone Indented Subagents

    private func standaloneAgentsSection(_ agents: [LineageAgent]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Text(verbatim: "Subagents")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textDim)
                Text(verbatim: "\(agents.count)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(theme.textDim.opacity(0.75))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 5)

            ForEach(agents) { agent in
                agentRow(agent)
            }
        }
    }

    private func agentRow(_ agent: LineageAgent) -> some View {
        let tone = LensFormatting.verdictTone(status: agent.status, verdict: nil)
        let isHovered = hoveredStageId == agent.agentId
        let monogram = LensFormatting.providerMonogram(for: agent.source)
        let indent = CGFloat(max(0, min(6, agent.depth))) * 14

        return Button {
            store.openStage(
                agentId: agent.agentId,
                label: agent.label,
                verdict: agent.status,
                phaseTitle: agent.agentType ?? agent.kind,
                for: block.blockId
            )
        } label: {
            HStack(alignment: .center, spacing: 10) {
                if indent > 0 {
                    Rectangle()
                        .fill(theme.borderStrong)
                        .frame(width: 1, height: 24)
                        .padding(.leading, indent - 6)
                        .padding(.trailing, 2)
                }

                providerBadge(monogram: monogram, tone: tone)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: agent.label)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if let type = agent.agentType, !type.isEmpty {
                            Text(verbatim: type)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(theme.textDim)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(theme.bgElevated)
                                )
                        }

                        Spacer(minLength: 4)

                        if let dur = LensFormatting.duration(agent.durationMs) {
                            Text(verbatim: dur)
                                .font(.system(size: 10.5, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(theme.textDim.opacity(0.78))
                        }
                    }

                    Text(
                        verbatim: agent.summary.map { LineageSummaryParser.parse($0).text }
                            ?? agent.status
                    )
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? theme.bgHover : Color.clear)
                    .padding(.horizontal, 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering in
            hoveredStageId =
                hovering ? agent.agentId : (hoveredStageId == agent.agentId ? nil : hoveredStageId)
        }
    }

    // MARK: - Previous Agents Ledger (§5.1)

    private func previousAgentsSection(_ epochs: [LineageEpoch]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showPreviousAgents.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.textDim)
                    Text(verbatim: "Previous agents")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                    Text(verbatim: "\(epochs.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                    Spacer()
                    Image(systemName: showPreviousAgents ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(theme.textDim)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.bgElevated)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .focusable(false)
            .padding(.horizontal, 12)
            .padding(.top, 16)

            if showPreviousAgents {
                ForEach(epochs) { epoch in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(epoch.current ? theme.statusDone : theme.statusIdle)
                            .frame(width: 6, height: 6)
                        Text(verbatim: epoch.title ?? epoch.sessionId)
                            .font(.system(size: 12))
                            .foregroundStyle(epoch.current ? theme.textStrong : theme.textDim)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(verbatim: epoch.source)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                        if epoch.current {
                            Text(verbatim: "current")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(theme.statusDone)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    // MARK: - Circular Badge + Status Dot

    private func providerBadge(monogram: String, tone: LensFormatting.VerdictTone) -> some View {
        let dotColor = toneColor(tone)
        let accent: Color = {
            switch monogram {
            case "C": theme.agentColor(for: .claude)
            case "X": theme.agentColor(for: .codex)
            case "A": theme.agentColor(for: .agy)
            default: theme.agentColor(for: .shell)
            }
        }()

        return ZStack(alignment: .topTrailing) {
            Circle()
                .fill(theme.bgElevated)
                .overlay(
                    Circle().strokeBorder(theme.borderStrong.opacity(0.65), lineWidth: 1)
                )
                .overlay(
                    Text(verbatim: monogram)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .foregroundStyle(accent)
                )
                .frame(width: 24, height: 24)

            BreathingDotView(
                color: dotColor,
                size: 7,
                ringColor: theme.bgPanel,
                ringWidth: 1.4,
                isBreathing: tone == .running,
                period: 1.4
            )
            .frame(width: 7, height: 7)
            .offset(x: 1.5, y: -1.5)
        }
    }

    private func toneColor(_ tone: LensFormatting.VerdictTone) -> Color {
        switch tone {
        case .pass: theme.statusDone
        case .warning: theme.statusWorking
        case .running: theme.statusWorking
        case .failure: theme.statusError
        case .neutral: theme.statusIdle
        }
    }

    // MARK: - Empty / Loading / Error States

    private var loadingState: some View {
        VStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(verbatim: "Loading lineage…")
                .font(.system(size: 12))
                .foregroundStyle(theme.textDim)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 22))
                .foregroundStyle(theme.textDim.opacity(0.6))
            Text(
                verbatim: block.hasTranscript
                    ? "No workflow runs or subagents yet" : "Shell pane — no agent lineage"
            )
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(theme.text)
            Text(
                verbatim: block.hasTranscript
                    ? "Workflow phases and spawned subagents will appear here automatically."
                    : "This pane has no resolved agent transcript. Start Claude, Codex, or Antigravity to inspect lineage."
            )
            .font(.system(size: 11.5))
            .foregroundStyle(theme.textDim)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 280)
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
                .frame(maxWidth: 280)
            Button {
                Task { await store.loadLineage(blockId: block.blockId, force: true) }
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

// MARK: - Summary Parsing

/// Readable form of a lineage summary. Agents often hand back their result JSON verbatim
/// (`{"verdict":"pass","summary":"…"}`), which rendered as raw JSON in every row.
struct LineageSummary: Equatable {
    let text: String
    let verdict: String?
    let status: String?
}

enum LineageSummaryParser {
    private static let reservedKeys: Set<String> = ["summary", "verdict", "status", "merged"]

    /// Decodes a JSON-object summary into prose; anything that is not a JSON object is returned
    /// untouched.
    static func parse(_ raw: String) -> LineageSummary {
        let untouched = LineageSummary(text: raw, verdict: nil, status: nil)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
            let data = trimmed.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return untouched
        }

        let verdict = nonEmptyString(object["verdict"])
        let status = nonEmptyString(object["status"])
        let text =
            nonEmptyString(object["summary"])
            ?? mergedText(object["merged"])
            ?? keyValueText(object)
            ?? verdict
            ?? status
            ?? raw
        return LineageSummary(text: text, verdict: verdict, status: status)
    }

    /// Verdict worth a chip: present and saying more than the status already does.
    static func chipVerdict(_ verdict: String?, status: String) -> String? {
        guard let verdict else {
            return nil
        }
        let normalized = verdict.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty || normalized.caseInsensitiveCompare(status) == .orderedSame {
            return nil
        }
        return normalized
    }

    /// Spelled-out unit: a bare `t` read as both turns and tools.
    static func toolCallsText(_ count: Int) -> String {
        count == 1 ? "1 tool" : "\(count) tools"
    }

    /// Normalizes all-uppercase live phase labels (`KILLED`, `RUNNING`) to title case so they
    /// match `Completed` and `Review`.
    static func displayPhaseTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == trimmed.uppercased(), trimmed != trimmed.lowercased()
        else {
            return trimmed
        }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
    }

    /// Strips leading swarm `@recipient [done]` prefixes and raw inline markdown markers (`**`,
    /// backticks) for clean one-line row display.
    static func cleanRowSummary(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(
            pattern: #"^(?:@[A-Za-z0-9_-]+\s+)?\[(?:done|blocked|wip)\]\s*"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        result = result.replacingOccurrences(of: "**", with: "")
        result = result.replacingOccurrences(of: "`", with: "")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mergedText(_ value: Any?) -> String? {
        guard let items = value as? [Any] else {
            return nil
        }
        let names = items.compactMap(scalarText)
        if names.isEmpty {
            return nil
        }
        return "Merged \(names.count): \(names.joined(separator: ", "))"
    }

    private static func keyValueText(_ object: [String: Any]) -> String? {
        let pairs = object.keys
            .filter { !reservedKeys.contains($0) }
            .sorted()
            .compactMap { key -> String? in
                guard let value = describe(object[key]) else {
                    return nil
                }
                return "\(key) \(value)"
            }
        return pairs.isEmpty ? nil : pairs.joined(separator: " · ")
    }

    private static func describe(_ value: Any?) -> String? {
        if let items = value as? [Any] {
            let parts = items.compactMap(scalarText)
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
        return scalarText(value)
    }

    private static func scalarText(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        default:
            return nil
        }
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else {
            return nil
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
