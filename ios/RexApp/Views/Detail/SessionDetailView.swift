import SwiftUI

struct SessionDetailView: View {
    @Environment(\.rexTheme) private var theme
    let store: AppStore
    let block: BlockSummary
    let showBackButton: Bool

    @AppStorage(KeyBarPrefs.shownKey) private var keyBarShown = true
    @State private var confirmClose = false
    @State private var confirmInterrupt = false
    @State private var promptCardHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            detailHeader
            segmentedBar

            Rectangle()
                .fill(theme.border)
                .frame(height: RexMetrics.hairline)

            ZStack(alignment: .bottom) {
                switch store.activeTab {
                case .stream:
                    StreamTabView(
                        block: block,
                        transcript: store.transcriptsByBlockID[block.blockId],
                        supportsTranscript: store.supportsTranscriptAndGit,
                        referenceDate: store.timestampReferenceDate,
                        hasFloatingPrompt: block.prompt != nil,
                        promptCardHeight: promptCardHeight,
                        onOpenTerminal: { store.selectTab(.terminal) }
                    )
                case .terminal:
                    NativeTerminalView(
                        buffer: store.terminalBuffer(for: block.blockId),
                        hasFloatingPrompt: block.prompt != nil,
                        isHerdr: block.isHerdr,
                        onToggleFit: { fit, cols, rows in
                            Task {
                                await store.toggleTerminalFit(
                                    blockId: block.blockId,
                                    fit: fit,
                                    cols: cols,
                                    rows: rows
                                )
                            }
                        }
                    )
                case .inspect:
                    InspectTabView(store: store, block: block)
                }

                // Floating fixed-height Prompt Card over BOTH Stream & Terminal (zero PTY reflow!).
                if store.activeTab != .inspect, let prompt = block.prompt {
                    DockedPromptCard(
                        prompt: prompt,
                        isSubmitting: store.isAnsweringPromptByBlockID[block.blockId] == true,
                        onDismiss: {
                            Task { await store.dismissPrompt(prompt) }
                        }
                    ) { option, confirmed, customText in
                        Task {
                            await store.answerPrompt(
                                blockId: block.blockId,
                                prompt: prompt,
                                option: option,
                                confirmed: confirmed,
                                customText: customText
                            )
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        promptCardHeight = height
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if store.activeTab != .inspect {
                if keyBarShown {
                    TerminalKeyBar(
                        ctrl: store.keyBarCtrl,
                        alt: store.keyBarAlt,
                        onKey: { store.pressBarKey($0, blockId: block.blockId) },
                        onLockModifier: { store.lockBarModifier($0) }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                ComposerDockView(store: store, block: block)
            }
        }
        .background(theme.bg)
        .task(id: block.blockId) {
            await store.loadBlockResources(blockId: block.blockId)
            await store.syncSubscriptionsForActiveBlock()
        }
        .confirmationDialog(
            "Close active pane?",
            isPresented: $confirmClose,
            titleVisibility: .visible
        ) {
            Button("Close Pane", role: .destructive) {
                Task { await store.closeBlock(blockId: block.blockId, confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("'\(block.title)' is currently \(block.state.label.lowercased()).")
        }
        .confirmationDialog(
            "Interrupt running pane?",
            isPresented: $confirmInterrupt,
            titleVisibility: .visible
        ) {
            Button("Send ^C", role: .destructive) {
                Task { await store.sendNamedKey(blockId: block.blockId, key: .ctrlC) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Send Ctrl+C to \(block.title).")
        }
    }

    private var detailHeader: some View {
        HStack(spacing: 8) {
            if showBackButton {
                Button {
                    store.compactPath.removeAll()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 34, height: RexMetrics.touchTargetMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to Pulse")
            }

            AgentMark(agent: block.agent, size: 28)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(block.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                    StatusDot(state: block.state, size: 7)
                }

                HStack(spacing: 5) {
                    if store.showsSourceBadges || block.isHerdr {
                        Text(block.sourceBadgeLabel)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(block.isHerdr ? theme.accent : theme.textDim)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                block.isHerdr ? theme.accentTint : theme.bgElevated,
                                in: Capsule()
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Text("\(block.sessionLabel) › \(block.windowLabel)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)

                    if let branch = block.branch, !branch.isEmpty {
                        Text("· \(branch)\(block.dirty ? "*" : "")")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(block.dirty ? theme.statusWorking : theme.textDim)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if store.activeTab != .inspect && block.prompt != nil {
                CompactVoiceHeaderButton(voice: store.voice) {
                    store.showVoiceSheet = true
                }
            }

            if store.dictation.isSpeaking {
                Button {
                    store.dictation.stopSpeaking()
                } label: {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.statusWorking)
                        .frame(width: 36, height: 36)
                        .background(theme.statusWorkingTint, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop reading aloud")
            }

            Menu {
                Section("Workspace") {
                    Button {
                        store.newWorkspaceTargetSessionID = block.sessionId
                        store.showNewWorkspaceSheet = true
                    } label: {
                        Label("New Window", systemImage: "plus.rectangle.on.rectangle")
                    }
                    if !block.isHerdr {
                        Button {
                            Task {
                                await store.splitBlock(blockId: block.blockId, direction: "right")
                            }
                        } label: {
                            Label("Split Right", systemImage: "rectangle.split.2x1")
                        }
                        Button {
                            Task {
                                await store.splitBlock(blockId: block.blockId, direction: "down")
                            }
                        } label: {
                            Label("Split Down", systemImage: "rectangle.split.1x2")
                        }
                    }
                }

                Section("Control") {
                    Button {
                        if block.state == .working {
                            confirmInterrupt = true
                        } else {
                            Task { await store.sendNamedKey(blockId: block.blockId, key: .ctrlC) }
                        }
                    } label: {
                        Label("Interrupt (^C)", systemImage: "stop.circle")
                    }
                    Button {
                        store.readLastTurnAloud(for: block.blockId)
                    } label: {
                        Label("Read Last Turn Aloud", systemImage: "speaker.wave.2")
                    }
                    if !block.isRemote {
                        Button {
                            Task { await store.focusOnMac(blockId: block.blockId) }
                        } label: {
                            Label(
                                block.isHerdr ? "Show in Herdr" : "Show on Mac",
                                systemImage: "macbook"
                            )
                        }
                    }
                    Button {
                        store.voice.placeState.mode = .session
                        store.voice.placeState.attachedBlockId = block.blockId
                        store.voice.placeState.attachedSessionId = block.sessionId
                        store.showVoiceSheet = true
                    } label: {
                        Label("Attach Voice Session", systemImage: "waveform")
                    }
                }

                Section("Triage") {
                    Button {
                        Task {
                            await store.setBlockMeta(blockId: block.blockId, pinned: !block.pinned)
                        }
                    } label: {
                        Label(
                            block.pinned ? "Unpin" : "Pin",
                            systemImage: block.pinned ? "pin.slash" : "pin"
                        )
                    }
                    Button {
                        Task {
                            await store.setBlockMeta(blockId: block.blockId, muted: !block.muted)
                        }
                    } label: {
                        Label(
                            block.muted ? "Unmute" : "Mute",
                            systemImage: block.muted ? "bell" : "bell.slash"
                        )
                    }
                }

                Section {
                    Button(role: .destructive) {
                        if block.state == .working || block.state == .blocked {
                            confirmClose = true
                        } else {
                            Task { await store.closeBlock(blockId: block.blockId, confirmed: true) }
                        }
                    } label: {
                        Label("Close Pane", systemImage: "xmark.square")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(theme.text)
                    .frame(width: 40, height: RexMetrics.touchTargetMin)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Pane actions")
        }
        .padding(.horizontal, showBackButton ? 10 : RexMetrics.space4)
        .frame(height: RexMetrics.headerHeight)
        .background(theme.bg)
    }

    private var segmentedBar: some View {
        HStack(spacing: 4) {
            ForEach(DetailTab.allCases) { tab in
                let selected = store.activeTab == tab
                Button {
                    withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                        store.selectTab(tab)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon(for: tab))
                            .font(.system(size: 11, weight: .semibold))
                        Text(tab.label)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        if tab == .inspect && block.dirty {
                            Circle()
                                .fill(theme.statusWorking)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(selected ? theme.textStrong : theme.textDim)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(
                        selected ? theme.bgElevated : Color.clear,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .stroke(selected ? theme.borderStrong : .clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(theme.bgPanel, in: Capsule())
        .overlay(Capsule().stroke(theme.border, lineWidth: RexMetrics.hairline))
        .padding(.horizontal, RexMetrics.space4)
        .padding(.bottom, 8)
        .background(theme.bg)
    }

    private func icon(for tab: DetailTab) -> String {
        switch tab {
        case .stream: "text.bubble"
        case .terminal: "terminal"
        case .inspect: "info.circle"
        }
    }
}
