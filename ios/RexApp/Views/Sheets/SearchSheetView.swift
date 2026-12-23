import SwiftUI

struct SearchSheetView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(theme.textDim)

                    TextField("Sessions, branches, ports, transcripts…", text: $store.searchQuery)
                        .font(.system(size: 16))
                        .foregroundStyle(theme.textStrong)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($fieldFocused)
                        .onChange(of: store.searchQuery) { _, _ in
                            store.scheduleSearch()
                        }
                        .onSubmit {
                            Task { await store.performSearchNow() }
                        }

                    if !store.searchQuery.isEmpty {
                        Button {
                            store.searchQuery = ""
                            store.searchResults = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(theme.textDim)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 42)
                .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10).stroke(theme.borderStrong, lineWidth: 1))

                Button("Done") {
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.accent)
            }
            .padding(.horizontal, RexMetrics.space4)
            .padding(.top, 16)
            .padding(.bottom, 10)

            // Scope chips
            HStack(spacing: 8) {
                ForEach(SearchScope.allCases) { scope in
                    let active = store.searchScope == scope
                    Button {
                        store.searchScope = scope
                        Task { await store.performSearchNow() }
                    } label: {
                        Text(scope.label)
                            .font(.system(size: 12, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? theme.accent : theme.textDim)
                            .padding(.horizontal, 12)
                            .frame(height: 28)
                            .background(active ? theme.accentTint : theme.bgPanel, in: Capsule())
                            .overlay(
                                Capsule().stroke(
                                    active ? theme.accent.opacity(0.6) : theme.border,
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if store.isSearching {
                    ProgressView().controlSize(.small)
                } else if let res = store.searchResults {
                    Text("\(res.elapsedMs)ms\(res.capped ? " · capped" : "")")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
            }
            .padding(.horizontal, RexMetrics.space4)
            .padding(.bottom, 10)

            Rectangle().fill(theme.border).frame(height: RexMetrics.hairline)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        quickRosterSection
                    } else if let results = store.searchResults {
                        if results.rosterHits.isEmpty && results.transcriptHits.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 28, weight: .light))
                                    .foregroundStyle(theme.textDim)
                                Text("No matches for \"\(results.query)\"")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(theme.textStrong)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 56)
                        } else {
                            if !results.rosterHits.isEmpty {
                                groupLabel("SESSIONS & PORTS (\(results.rosterHits.count))")
                                ForEach(results.rosterHits) { hit in
                                    rosterHitRow(hit)
                                }
                            }
                            if !results.transcriptHits.isEmpty {
                                groupLabel("TRANSCRIPTS (\(results.transcriptHits.count))")
                                ForEach(results.transcriptHits) { hit in
                                    transcriptHitRow(hit)
                                }
                            }
                        }
                    } else if !instantMatches.isEmpty {
                        groupLabel("INSTANT MATCHES (\(instantMatches.count))")
                        ForEach(instantMatches) { block in
                            quickBlockRow(block)
                        }
                    }
                }
                .padding(RexMetrics.space4)
            }
        }
        .background(theme.bg.ignoresSafeArea())
        .onAppear {
            if !store.searchQuery.isEmpty && store.searchResults == nil {
                Task { await store.performSearchNow() }
            }
            fieldFocused = store.searchQuery.isEmpty
        }
    }

    private var instantMatches: [BlockSummary] {
        let q = store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return store.blocks.filter {
            $0.title.lowercased().contains(q)
                || $0.sessionLabel.lowercased().contains(q)
                || ($0.branch?.lowercased().contains(q) == true)
                || $0.ports.contains(where: {
                    String($0).contains(q.replacingOccurrences(of: ":", with: ""))
                })
        }
    }

    private var quickRosterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            groupLabel("QUICK JUMP")
            ForEach(store.blocks) { block in
                quickBlockRow(block)
            }
        }
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .tracking(0.5)
            .foregroundStyle(theme.textDim)
            .padding(.top, 4)
    }

    private func quickBlockRow(_ block: BlockSummary) -> some View {
        Button {
            dismiss()
            store.openBlock(block.blockId, tab: nil, pushCompact: true)
        } label: {
            HStack(spacing: 10) {
                AgentMark(agent: block.agent, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(block.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                    Text(
                        "\(block.sessionLabel) › \(block.windowLabel)\(block.branch.map { " · \($0)" } ?? "")"
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                }
                Spacer()
                StatusDot(state: block.state, size: 7)
            }
            .padding(10)
            .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd))
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                    .stroke(theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func rosterHitRow(_ hit: RosterSearchHit) -> some View {
        Button {
            dismiss()
            store.openBlock(hit.blockId, tab: nil, pushCompact: true)
        } label: {
            HStack(spacing: 10) {
                AgentMark(agent: hit.agent, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(hit.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                            .lineLimit(1)
                        Text(hit.matchField)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(theme.accentTint, in: Capsule())
                    }
                    Text(hit.snippet)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                }
                Spacer()
                StatusDot(state: hit.state, size: 7)
            }
            .padding(10)
            .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd))
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                    .stroke(theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func transcriptHitRow(_ hit: TranscriptSearchHit) -> some View {
        Button {
            dismiss()
            store.openBlock(hit.blockId, tab: .stream, pushCompact: true)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    AgentMark(agent: hit.agent, size: 20)
                    Text(hit.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                    Text(hit.role)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                    Spacer()
                    Text(
                        RexTime.relativeString(
                            from: hit.timestamp,
                            relativeTo: store.timestampReferenceDate
                        )
                    )
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                }

                Text(highlightedSnippet(hit))
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: RexMetrics.radiusMd))
            .overlay(
                RoundedRectangle(cornerRadius: RexMetrics.radiusMd)
                    .stroke(theme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func highlightedSnippet(_ hit: TranscriptSearchHit) -> AttributedString {
        var attr = AttributedString(hit.snippet)
        let str = hit.snippet
        if hit.matchStart >= 0, hit.matchLength > 0,
            hit.matchStart < str.count
        {
            let sIdx = str.index(str.startIndex, offsetBy: hit.matchStart)
            let len = min(hit.matchLength, str.distance(from: sIdx, to: str.endIndex))
            let eIdx = str.index(sIdx, offsetBy: len)
            if let range = Range(sIdx..<eIdx, in: attr) {
                attr[range].backgroundColor = theme.termFind
                attr[range].foregroundColor = theme.textStrong
            }
        }
        return attr
    }
}
