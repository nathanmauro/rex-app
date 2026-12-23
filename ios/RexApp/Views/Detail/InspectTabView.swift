import SwiftUI
import UIKit

struct InspectTabView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore
    let block: BlockSummary

    @State private var paletteQuery = ""
    @State private var pendingDestructiveAction: RexActionItem?

    private var detail: BlockDetailResponse? {
        store.detailsByBlockID[block.blockId]
    }

    private var diff: DiffResponse? {
        store.diffsByBlockID[block.blockId]
    }

    private var filteredActions: [RexActionItem] {
        let q = paletteQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.actionsCatalog }
        return store.actionsCatalog.filter {
            $0.label.lowercased().contains(q)
                || $0.name.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RexMetrics.space4) {
                // Quick Mac focus CTA + identity
                HStack(spacing: 10) {
                    Button {
                        Task { await store.focusOnMac(blockId: block.blockId) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "macbook.and.iphone")
                                .font(.system(size: 13, weight: .semibold))
                            Text("Show on Mac")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(theme.primary, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        UIPasteboard.general.string = block.blockId
                        store.showToast("Copied full block ID")
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                            Text("Copy ID")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                        }
                        .foregroundStyle(theme.textDim)
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(theme.bgPanel, in: Capsule())
                        .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                // Process Tree & Foreground CWD
                sectionCard(title: "Process & Working Directory", icon: "cpu") {
                    let fgCwd = detail?.process.foreground?.cwd ?? block.cwd
                    HStack(spacing: 8) {
                        Text(fgCwd)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(theme.textStrong)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            UIPasteboard.general.string = fgCwd
                            store.showToast("Copied cwd")
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                                .foregroundStyle(theme.textDim)
                                .frame(width: 28, height: 28)
                                .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }

                    if let proc = detail?.process {
                        VStack(alignment: .leading, spacing: 5) {
                            if let child = proc.child {
                                processRow(label: "child", node: child, highlight: false)
                            }
                            ForEach(proc.ancestors) { anc in
                                processRow(label: "parent", node: anc, highlight: false)
                            }
                            if let fg = proc.foreground {
                                processRow(label: "fg", node: fg, highlight: true)
                            }
                        }
                        .padding(.top, 4)
                    }

                    // Modes badges (horizontally scrollable so chips never wrap onto two lines)
                    HStack(spacing: 6) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                modeChip(
                                    "DEC 2004",
                                    active: detail?.modes.bracketedPaste2004 ?? block.mode2004,
                                    warnWhenOff: true
                                )
                                modeChip("Alt screen", active: detail?.modes.altScreen ?? false)
                                modeChip("Kitty kbd", active: detail?.modes.kittyKeyboard ?? false)
                            }
                        }

                        Text(
                            "\(String(detail?.size.cols ?? block.cols))×\(String(detail?.size.rows ?? block.rows))"
                        )
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.top, 4)

                    Text(block.blockId)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }

                // Listening Ports
                if let ports = detail?.ports, !ports.isEmpty {
                    sectionCard(title: "Listening Ports", icon: "network") {
                        ForEach(ports) { port in
                            HStack(spacing: 8) {
                                Text(":\(String(port.port))")
                                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                                    .foregroundStyle(theme.accent)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(theme.accentTint, in: Capsule())

                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(port.processName) (pid \(String(port.pid)))")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(theme.textStrong)
                                    Text(port.url)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(theme.textDim)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer()

                                Button {
                                    UIPasteboard.general.string = port.url
                                    store.showToast("Copied \(port.url)")
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                        .font(.system(size: 12))
                                        .foregroundStyle(theme.textDim)
                                        .frame(width: 32, height: 32)
                                        .background(theme.bgElevated, in: Circle())
                                }
                                .buttonStyle(.plain)

                                if let url = URL(string: port.url) {
                                    Link(destination: url) {
                                        Image(systemName: "arrow.up.right")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(theme.accent)
                                            .frame(width: 32, height: 32)
                                            .background(theme.accentTint, in: Circle())
                                    }
                                }
                            }
                        }
                    }
                }

                // Git & Unified Diff Viewer
                sectionCard(title: "Git & Diff", icon: "arrow.triangle.branch") {
                    if !store.supportsTranscriptAndGit {
                        Text(
                            "Git status and unified diffs require Bridge mode (Direct Rex has no git API)."
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textDim)
                    } else if let git = diff?.git {
                        HStack(spacing: 8) {
                            Text(git.branch)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundStyle(theme.textStrong)

                            if git.dirty {
                                Text("dirty")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(theme.statusWorking)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(theme.statusWorkingTint, in: Capsule())
                            } else {
                                Text("clean")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(theme.statusDone)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(theme.statusDoneTint, in: Capsule())
                            }

                            Spacer()

                            if git.ahead > 0 {
                                Text("↑\(git.ahead)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(theme.textDim)
                            }
                            if git.behind > 0 {
                                Text("↓\(git.behind)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(theme.textDim)
                            }
                            if git.added > 0 {
                                Text("+\(git.added)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.statusDone)
                            }
                            if git.removed > 0 {
                                Text("-\(git.removed)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(theme.statusError)
                            }
                        }

                        if git.stagedCount > 0 || git.unstagedCount > 0 || git.untrackedCount > 0 {
                            Text(
                                "\(git.stagedCount) staged · \(git.unstagedCount) unstaged · \(git.untrackedCount) untracked"
                            )
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                        }

                        if let files = diff?.files, !files.isEmpty {
                            VStack(spacing: 8) {
                                ForEach(files) { file in
                                    DiffViewerView(file: file)
                                }
                            }
                            .padding(.top, 4)
                        } else {
                            Text("Working tree clean — no diff hunks.")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.textDim)
                        }
                    } else {
                        Text("No git repository detected for this pane.")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textDim)
                    }
                }

                // OSC 7501 Status Records
                sectionCard(title: "OSC 7501 Status History", icon: "waveform.path.ecg") {
                    let history = detail?.oscHistory ?? []
                    if history.isEmpty {
                        Text("No OSC 7501 records reported.")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.textDim)
                    } else {
                        ForEach(history, id: \.uniqueKey) { record in
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(
                                        record.stale
                                            ? theme.statusIdle.opacity(0.45)
                                            : theme.statusColor(for: record.state)
                                    )
                                    .frame(width: 7, height: 7)
                                    .padding(.top, 5)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(record.id ?? "root")
                                            .font(
                                                .system(
                                                    size: 11,
                                                    weight: .semibold,
                                                    design: .monospaced
                                                )
                                            )
                                            .foregroundStyle(
                                                record.stale ? theme.textDim : theme.textStrong
                                            )
                                            .strikethrough(record.stale)

                                        Text(record.state.rawValue)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(
                                                record.stale
                                                    ? theme.textDim
                                                    : theme.statusColor(for: record.state)
                                            )

                                        if record.stale {
                                            Text("filtered stale")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(theme.textDim)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(theme.bgElevated, in: Capsule())
                                        }

                                        if record.elevated {
                                            Text("elevated")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(theme.statusBlocked)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(theme.statusBlockedTint, in: Capsule())
                                        }
                                    }

                                    if let msg = record.message, !msg.isEmpty {
                                        Text(msg)
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.textDim)
                                    }

                                    Text(
                                        "pid \(String(record.ownerPid)) · \(record.ownerName) · \(record.effectiveApp)"
                                    )
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(theme.textDim.opacity(0.8))
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                // Searchable Rex Command Palette
                sectionCard(title: "Rex Command Palette", icon: "command") {
                    TextField("Filter allowlisted verbs…", text: $paletteQuery)
                        .font(.system(size: 16))
                        .foregroundStyle(theme.textStrong)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(theme.border, lineWidth: 1)
                        )

                    ForEach(filteredActions) { action in
                        Button {
                            if action.destructive {
                                pendingDestructiveAction = action
                            } else {
                                Task {
                                    await store.performCommandAction(
                                        action,
                                        block: block,
                                        confirmed: false
                                    )
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(action.label)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(
                                            action.destructive
                                                ? theme.statusError : theme.textStrong
                                        )
                                    Text(action.name)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(theme.textDim)
                                }
                                Spacer()
                                Image(systemName: "play.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(
                                        action.destructive ? theme.statusError : theme.accent
                                    )
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Color.clear.frame(height: 82)
            }
            .padding(RexMetrics.space4)
        }
        .background(theme.bg)
        .confirmationDialog(
            "Confirm destructive action?",
            isPresented: Binding(
                get: { pendingDestructiveAction != nil },
                set: { if !$0 { pendingDestructiveAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(pendingDestructiveAction?.label ?? "Confirm", role: .destructive) {
                if let action = pendingDestructiveAction {
                    Task {
                        await store.performCommandAction(action, block: block, confirmed: true)
                    }
                }
                pendingDestructiveAction = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDestructiveAction = nil
            }
        } message: {
            Text(pendingDestructiveAction?.description ?? "")
        }
    }

    private func sectionCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(theme.textDim)
            }
            content()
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

    private func processRow(label: String, node: ProcessNode, highlight: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(highlight ? theme.accent : theme.textDim)
                .frame(width: 44, alignment: .leading)

            Text(String(node.pid))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textDim)
                .frame(width: 52, alignment: .leading)

            Text(node.argv0)
                .font(
                    .system(size: 12, weight: highlight ? .semibold : .regular, design: .monospaced)
                )
                .foregroundStyle(highlight ? theme.textStrong : theme.text)
                .lineLimit(1)
        }
    }

    private func modeChip(_ title: String, active: Bool, warnWhenOff: Bool = false) -> some View {
        let fg: Color =
            if active {
                theme.statusDone
            } else if warnWhenOff {
                theme.statusWorking
            } else {
                theme.textDim
            }
        return Text("\(title): \(active ? "ON" : "OFF")")
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(fg)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(theme.bgElevated, in: Capsule())
    }
}
