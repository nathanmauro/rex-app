import Foundation
import RexCore
import RexCoreUI
import SwiftUI

/// Cross-session roster and transcript search sheet (`Cmd+Shift+F`).
struct CrossSessionSearchSheet: View {
    @Bindable var store: CockpitStore

    @State private var query = ""
    @State private var scope: SearchScope = .all
    @State private var response: SearchResponse?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        let theme = store.theme

        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.textDim)

                    TextField("Search sessions, branches, and transcripts…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(theme.textStrong)
                        .focused($fieldFocused)
                        .onSubmit { runSearchImmediately() }

                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Done") {
                        store.dismissSearch()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    ForEach(SearchScope.allCases) { item in
                        let active = scope == item
                        Button {
                            scope = item
                            scheduleSearch(immediate: true)
                        } label: {
                            Text(verbatim: item.label)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? theme.textStrong : theme.textDim)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background(active ? theme.accentTint : theme.bgElevated)
                                .clipShape(Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(
                                            active ? theme.accent.opacity(0.6) : theme.border,
                                            lineWidth: 1
                                        )
                                }
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    if let response {
                        let total = response.rosterHits.count + response.transcriptHits.count
                        Text(
                            verbatim:
                                "\(total) hits · \(response.elapsedMs)ms\(response.capped ? "+" : "")"
                        )
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                    }
                }
            }
            .padding(14)
            .background(theme.bgPanel)

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            resultsBody(theme: theme)
        }
        .frame(width: 640, height: 480)
        .background(theme.bg)
        .onAppear {
            query = store.searchInitialQuery
            scope = store.searchInitialScope
            fieldFocused = true
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scheduleSearch(immediate: true)
            }
        }
        .onChange(of: query) { _, _ in
            scheduleSearch(immediate: false)
        }
        .onDisappear {
            searchTask?.cancel()
        }
    }

    @ViewBuilder
    private func resultsBody(theme: RexTheme) -> some View {
        if let errorMessage {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 22))
                    .foregroundStyle(theme.statusError)
                Text(verbatim: errorMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.textDim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(theme.textDim)
                Text(verbatim: "Type to search across every session and transcript")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.textDim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let response, response.rosterHits.isEmpty && response.transcriptHits.isEmpty {
            VStack(spacing: 6) {
                Text(verbatim: "No matches for \"\(response.query)\"")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(theme.textStrong)
                Text(verbatim: "Try switching scope to All or shortening your query.")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.textDim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let response {
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !response.rosterHits.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            sectionTitle("SESSIONS (\(response.rosterHits.count))", theme: theme)
                            ForEach(response.rosterHits) { hit in
                                rosterHitRow(hit, theme: theme)
                            }
                        }
                    }

                    if !response.transcriptHits.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            sectionTitle(
                                "TRANSCRIPTS (\(response.transcriptHits.count))",
                                theme: theme
                            )
                            ForEach(response.transcriptHits) { hit in
                                transcriptHitRow(hit, theme: theme)
                            }
                        }
                    }
                }
                .padding(14)
            }
        } else {
            Spacer()
        }
    }

    private func sectionTitle(_ title: String, theme: RexTheme) -> some View {
        Text(verbatim: title)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(theme.textDim)
            .padding(.horizontal, 6)
            .padding(.bottom, 2)
    }

    private func rosterHitRow(_ hit: RosterSearchHit, theme: RexTheme) -> some View {
        Button {
            store.selectBlock(hit.blockId)
            store.openLens(.transcript)
            store.dismissSearch()
        } label: {
            HStack(spacing: 10) {
                AgentBadgeView(
                    agent: hit.agent,
                    theme: theme,
                    size: 22,
                    cornerRadius: 6,
                    statusColor: theme.statusColor(for: hit.state)
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(highlighted(hit.title, theme: theme))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(1)
                        Text(verbatim: hit.matchField)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(theme.accentTint)
                            .clipShape(Capsule())
                    }
                    if let subtitle = SearchSnippetFormatter.rosterSubtitle(for: hit) {
                        Text(highlighted(subtitle, theme: theme))
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textDim)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(verbatim: hit.sessionLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
            }
            .padding(9)
            .background(theme.bgPanel)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private func transcriptHitRow(_ hit: TranscriptSearchHit, theme: RexTheme) -> some View {
        Button {
            store.selectBlock(hit.blockId)
            store.openLens(.transcript)
            store.dismissSearch()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    AgentBadgeView(agent: hit.agent, theme: theme, size: 18, cornerRadius: 4)
                    Text(verbatim: hit.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Text(verbatim: hit.role)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                    Spacer()
                    Text(
                        verbatim: RexTime.relativeString(
                            from: hit.timestamp, relativeTo: store.referenceDate)
                    )
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                }

                Text(highlighted(SearchSnippetFormatter.clean(hit.snippet), theme: theme))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(9)
            .background(theme.bgPanel)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }

    private func highlighted(_ text: String, theme: RexTheme) -> AttributedString {
        var attributed = AttributedString(text)
        for range in SearchSnippetFormatter.matchRanges(of: query, in: text) {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                let upper = AttributedString.Index(range.upperBound, within: attributed)
            else {
                continue
            }
            attributed[lower..<upper].foregroundColor = theme.accent
            attributed[lower..<upper].backgroundColor = theme.accentTint
        }
        return attributed
    }

    private func runSearchImmediately() {
        scheduleSearch(immediate: true)
    }

    private func scheduleSearch(immediate: Bool) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            response = nil
            errorMessage = nil
            isLoading = false
            return
        }

        let currentScope = scope
        searchTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(160))
            }
            guard !Task.isCancelled else { return }
            isLoading = true
            errorMessage = nil
            defer { isLoading = false }
            do {
                let result = try await store.search(query: trimmed, scope: currentScope, limit: 50)
                if !Task.isCancelled {
                    response = result
                }
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

/// Turns raw bridge snippets into readable one-liners for the search sheet.
enum SearchSnippetFormatter {
    private static let ellipsis = "…"
    /// A leading fragment longer than this is probably a real word, so it is kept.
    private static let maxPartialTokenLength = 24

    /// Strips markdown fences and backticks, collapses whitespace, and drops the partial token a
    /// mid-text snippet window starts with (`…s: 'deduped' });` becomes `…'deduped' });`).
    static func clean(_ snippet: String) -> String {
        var text = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        let startsMidText = text.hasPrefix(ellipsis)
        if startsMidText {
            text.removeFirst()
        }
        // A window that happens to start on whitespace begins with a whole word.
        let startsMidToken = startsMidText && !(text.first?.isWhitespace ?? true)

        text = text.replacingOccurrences(
            of: "```[A-Za-z0-9_+#.-]*",
            with: " ",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespaces)

        if startsMidToken {
            text = dropLeadingPartialToken(text)
        }
        if startsMidText, !text.isEmpty {
            return ellipsis + text
        }
        return text
    }

    /// Subtitle for a roster hit, or `nil` when the snippet would only repeat the title.
    static func rosterSubtitle(for hit: RosterSearchHit) -> String? {
        let snippet = clean(hit.snippet)
        if !snippet.isEmpty, snippet.caseInsensitiveCompare(hit.title) != .orderedSame {
            return snippet
        }
        let context = [hit.branch, hit.windowLabel]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.caseInsensitiveCompare(hit.title) != .orderedSame }
        return context.isEmpty ? nil : context.joined(separator: " · ")
    }

    /// Case-insensitive, non-overlapping ranges of `query` inside `text`.
    static func matchRanges(of query: String, in text: String) -> [Range<String.Index>] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return []
        }
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
            let found = text.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex
            )
        {
            ranges.append(found)
            searchStart = found.upperBound
        }
        return ranges
    }

    private static func dropLeadingPartialToken(_ text: String) -> String {
        guard let space = text.firstIndex(of: " ") else {
            return text
        }
        let tokenLength = text.distance(from: text.startIndex, to: space)
        guard tokenLength <= maxPartialTokenLength else {
            return text
        }
        let rest = text[text.index(after: space)...]
        return rest.isEmpty ? text : String(rest)
    }
}
