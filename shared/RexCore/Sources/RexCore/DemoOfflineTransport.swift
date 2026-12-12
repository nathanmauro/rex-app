import Foundation
import RexFixtures

/// Stateful offline in-memory transport backed by bundled `demo-*.json` fixtures.
/// Runs with zero network/bridge required and enforces identical safety invariants
/// (idempotency keys, `agent_blocked`, `mode_2004_off`, 300ms prompt guard, `confirm_required`).
public actor DemoOfflineTransport: RexTransport {
    public nonisolated let mode: TransportMode = .demo
    public nonisolated let displayEndpoint = "offline://demo-fixtures"
    public nonisolated let events: AsyncStream<RexTransportEvent>

    private let continuation: AsyncStream<RexTransportEvent>.Continuation
    private var snapshot: StateSnapshot
    private var blockDetails: [String: DemoBlockDetailBody]
    private var transcripts: [String: TranscriptResponse]
    private var screens: [String: ScreenResponse]
    private var diffs: [String: DiffResponse]
    private var actionsResponse: ActionsResponse
    private var initialCaptions: [VoiceCaptionSegment]

    private var sendIdempotency: [String: (digest: String, response: SendResponse)] = [:]
    private var promptIdempotency: [String: PromptAnswerResponse] = [:]
    private var subscribedStreams: [String: UInt8] = [:]
    private var generatedCounter = 100

    public init(bundle: Bundle = RexFixturesBundle.bundle) {
        var cont: AsyncStream<RexTransportEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont

        let decoder = JSONDecoder()

        func loadJSON<T: Decodable>(_ name: String, as type: T.Type) -> T? {
            let url =
                bundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
                ?? bundle.url(forResource: name, withExtension: "json")
                ?? RexFixturesBundle.url(forFixture: name)
            guard let url, let data = try? Data(contentsOf: url) else {
                return nil
            }
            return try? decoder.decode(T.self, from: data)
        }

        if let stateFixture = loadJSON("demo-state", as: DemoStateFixture.self) {
            self.snapshot = stateFixture.snapshot
            self.blockDetails = stateFixture.blockDetails ?? [:]
            self.initialCaptions = stateFixture.voiceCaptions ?? []
        } else {
            self.snapshot = StateSnapshot(
                protocolVersion: "rex-bridge.v1",
                mode: "demo",
                revision: 1,
                generatedAt: RexTime.nowISO(),
                host: HostInfo(
                    hostId: "host:demo",
                    hostName: "my-mac",
                    tailnetUrl: "https://my-mac.example.ts.net:8460",
                    directRexUrl: "https://my-mac-rex.example.ts.net",
                    rexApiRevision: 37,
                    rexServerVersion: "1.0.2-preview.2",
                    rexConnected: true
                ),
                attentionCount: 0,
                counts: .empty,
                sessions: [],
                blocks: [],
                voice: .initialOff
            )
            self.blockDetails = [:]
            self.initialCaptions = []
        }

        self.transcripts =
            loadJSON("demo-transcripts", as: DemoTranscriptsFixture.self)?.byBlockId ?? [:]
        self.screens =
            loadJSON("demo-screens", as: DemoScreensFixture.self)?.byBlockId ?? [:]
        self.diffs =
            loadJSON("demo-diffs", as: DemoDiffsFixture.self)?.byBlockId ?? [:]
        self.actionsResponse =
            loadJSON("demo-actions", as: ActionsResponse.self)
            ?? ActionsResponse(ok: true, clientId: nil, clientLabel: "my-mac", actions: [])

        // Guarantee canonical ordering & counts on startup.
        self.snapshot.blocks = PulseSorting.sortBlocks(self.snapshot.blocks)
        self.snapshot.counts = PulseSorting.computeCounts(for: self.snapshot.blocks)
        self.snapshot.attentionCount = PulseSorting.computeAttentionCount(for: self.snapshot.blocks)
    }

    deinit {
        continuation.finish()
    }

    public func seedCaptions() -> [VoiceCaptionSegment] {
        initialCaptions
    }

    public func connect() async {
        continuation.yield(.connectionChanged(.connected(rttMs: 1)))
        continuation.yield(.snapshot(snapshot))
        for caption in initialCaptions {
            continuation.yield(.voiceCaption(caption))
        }
    }

    public func disconnect() async {
        subscribedStreams.removeAll()
        continuation.yield(.connectionChanged(.disconnected))
    }

    public func handleForegroundWake() async {
        continuation.yield(.connectionChanged(.connected(rttMs: 1)))
    }

    public func fetchHealth() async throws -> HealthResponse {
        HealthResponse(
            ok: true,
            protocolVersion: "rex-bridge.v1",
            version: "0.1.0-demo",
            mode: "demo",
            rexConnected: true,
            rexApiRevision: 37,
            rexServerVersion: snapshot.host.rexServerVersion,
            bosunAvailable: true,
            sttAvailable: true,
            hostName: snapshot.host.hostName,
            uptimeMs: 42_000,
            now: RexTime.nowISO(),
            capabilities: [BlockFileUploadPolicy.capability]
        )
    }

    public func fetchState() async throws -> StateSnapshot {
        snapshot
    }

    public func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse {
        guard let block = snapshot.blocks.first(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        let body =
            blockDetails[blockId]
            ?? DemoBlockDetailBody(
                process: ProcessInfoModel(
                    lastExit: block.lastExit,
                    home: "/Users/dev",
                    child: nil,
                    foreground: ProcessNode(
                        pid: 49_001,
                        name: block.agentApp,
                        argv0: block.agentApp,
                        path: nil,
                        cwd: block.cwd
                    ),
                    ancestors: []
                ),
                oscHistory: [],
                ports: [],
                modes: TerminalModes(
                    bracketedPaste2004: block.mode2004,
                    altScreen: false,
                    applicationCursor: false,
                    focusEvents: true,
                    mouseTracking: false,
                    kittyKeyboard: block.agent != .shell
                ),
                size: TerminalSize(
                    cols: block.cols,
                    rows: block.rows,
                    cellWidthPx: 7,
                    cellHeightPx: 14
                )
            )
        return BlockDetailResponse(
            ok: true,
            block: block,
            process: body.process,
            oscHistory: body.oscHistory,
            ports: body.ports,
            modes: body.modes,
            size: body.size
        )
    }

    public func updateBlockMeta(
        blockId: String,
        pinned: Bool?,
        muted: Bool?,
        unread: Bool?
    ) async throws -> MetaUpdateResponse {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        if let pinned { snapshot.blocks[idx].pinned = pinned }
        if let muted { snapshot.blocks[idx].muted = muted }
        if let unread {
            snapshot.blocks[idx].unread = unread
            if !unread { snapshot.blocks[idx].unreadCount = 0 }
        }
        let meta = snapshot.blocks[idx].meta
        recomputeAndBump()
        continuation.yield(.metaUpdated(revision: snapshot.revision, blockId: blockId, meta: meta))
        continuation.yield(.snapshot(snapshot))
        return MetaUpdateResponse(ok: true, blockId: blockId, meta: meta)
    }

    public func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse {
        if var existing = transcripts[blockId] {
            if existing.turns.count > limit {
                existing.turns = Array(existing.turns.suffix(limit))
            }
            return existing
        }
        return TranscriptResponse(
            ok: true,
            blockId: blockId,
            source: "none",
            profilePath: nil,
            sessionFile: nil,
            hasMore: false,
            nextCursor: nil,
            totalTurns: 0,
            turns: []
        )
    }

    public func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws
        -> ScreenResponse
    {
        if let existing = screens[blockId] {
            return existing
        }
        guard let block = snapshot.blocks.first(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        return ScreenResponse(
            ok: true,
            blockId: blockId,
            format: "vt",
            cols: block.cols,
            rows: block.rows,
            cursorX: 0,
            cursorY: 1,
            cursorVisible: true,
            mode2004: block.mode2004,
            altScreen: false,
            ownerClientId: block.ownerClientId,
            snapshotSeq: 1,
            content: "\u{1B}[36mdev@my-mac\u{1B}[0m \(block.sessionLabel) % "
        )
    }

    public func sendMessage(blockId: String, request: SendRequest) async throws -> SendResponse {
        let digest = "\(blockId)|\(request.text)|\(request.submit)"
        if let cached = sendIdempotency[request.idempotencyKey] {
            if cached.digest != digest {
                throw RexAPIError(
                    statusCode: 409,
                    code: "duplicate_idempotency_key",
                    message: "Idempotency key reused with a different payload.",
                    retryable: false,
                    draftPreview: nil
                )
            }
            return SendResponse(
                ok: true,
                blockId: cached.response.blockId,
                idempotencyKey: request.idempotencyKey,
                status: "deduped",
                bytesWritten: cached.response.bytesWritten,
                mode2004: cached.response.mode2004,
                draftCheckMs: 0,
                sentAt: cached.response.sentAt
            )
        }

        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        var block = snapshot.blocks[idx]

        if block.state == .blocked && block.prompt != nil {
            throw RexAPIError(
                statusCode: 409,
                code: "agent_blocked",
                message:
                    "Pane is waiting on a prompt. Answer the prompt card instead of sending raw text.",
                retryable: false,
                draftPreview: nil
            )
        }

        if request.text.contains("\n") && !block.mode2004 && !request.flattenNewlines
            && !request.allowUnsafeNewlines
        {
            throw RexAPIError(
                statusCode: 409,
                code: "mode_2004_off",
                message:
                    "Multi-line text refused because DEC bracketed paste mode 2004 is OFF in this shell.",
                retryable: false,
                draftPreview: nil
            )
        }

        let payload =
            request.flattenNewlines
            ? request.text.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            : request.text

        let now = RexTime.nowISO()
        generatedCounter += 1

        if block.hasTranscript {
            let userTurn = TranscriptTurn(
                turnId: "turn:demo-\(generatedCounter)",
                blockId: blockId,
                role: "user",
                text: payload,
                timestamp: now,
                streaming: false,
                model: nil,
                tools: [],
                durationMs: nil
            )
            var tr =
                transcripts[blockId]
                ?? TranscriptResponse(
                    ok: true,
                    blockId: blockId,
                    source: "demo",
                    profilePath: block.transcriptProfile,
                    sessionFile: nil,
                    hasMore: false,
                    nextCursor: nil,
                    totalTurns: 0,
                    turns: []
                )
            tr.turns.append(userTurn)
            transcripts[blockId] = tr
            continuation.yield(.transcriptAppend(blockId: blockId, turns: [userTurn]))

            block.state = .working
            block.lastWords = payload
            block.updatedAt = now
            block.unread = false
            block.unreadCount = 0
            snapshot.blocks[idx] = block
            syncPaneState(blockId: blockId, state: .working)
            recomputeAndBump()
            continuation.yield(
                .blockUpsert(
                    revision: snapshot.revision,
                    block: block,
                    attentionCount: snapshot.attentionCount,
                    counts: snapshot.counts
                )
            )
            scheduleDemoReply(blockId: blockId, promptText: payload)
        }

        let echo = "\n\u{1B}[38;2;91;157;255m❯\u{1B}[0m \(payload)\n"
        appendScreenVT(blockId: blockId, text: echo)

        let resp = SendResponse(
            ok: true,
            blockId: blockId,
            idempotencyKey: request.idempotencyKey,
            status: "sent",
            bytesWritten: payload.utf8.count + (request.submit ? 1 : 0),
            mode2004: block.mode2004,
            draftCheckMs: 1,
            sentAt: now
        )
        sendIdempotency[request.idempotencyKey] = (digest, resp)
        return resp
    }

    private func scheduleDemoReply(blockId: String, promptText: String) {
        let short = String(promptText.prefix(72))
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            await self?.emitDemoReply(blockId: blockId, shortPrompt: short)
        }
    }

    private func emitDemoReply(blockId: String, shortPrompt: String) {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            return
        }
        generatedCounter += 1
        let now = RexTime.nowISO()
        let replyText =
            "Acknowledged in offline Demo mode: `\(shortPrompt)`. All local guards (`mode2004`, full UUIDv7 ID, idempotency key) passed."
        let turn = TranscriptTurn(
            turnId: "turn:demo-\(generatedCounter)",
            blockId: blockId,
            role: "assistant",
            text: replyText,
            timestamp: now,
            streaming: false,
            model: snapshot.blocks[idx].agent == .codex ? "gpt-5.3-codex" : "claude-opus-4-6",
            tools: [],
            durationMs: 740
        )
        transcripts[blockId]?.turns.append(turn)
        continuation.yield(.transcriptAppend(blockId: blockId, turns: [turn]))

        snapshot.blocks[idx].state = .done
        snapshot.blocks[idx].progress = 100
        snapshot.blocks[idx].lastWords = "Demo reply ready: \(shortPrompt)"
        snapshot.blocks[idx].updatedAt = now
        let updated = snapshot.blocks[idx]
        syncPaneState(blockId: blockId, state: .done)
        recomputeAndBump()
        continuation.yield(
            .blockUpsert(
                revision: snapshot.revision,
                block: updated,
                attentionCount: snapshot.attentionCount,
                counts: snapshot.counts
            )
        )
        appendScreenVT(
            blockId: blockId,
            text: "\u{1B}[32m✓\u{1B}[0m \(replyText)\n\u{1B}[2m> Ready…\u{1B}[0m\n"
        )
    }

    public func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws
        -> KeyResponse
    {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        if key == .ctrlC {
            appendScreenVT(blockId: blockId, text: "^C\n\u{1B}[33mInterrupted\u{1B}[0m\n")
            if snapshot.blocks[idx].state == .working {
                snapshot.blocks[idx].state = .idle
                snapshot.blocks[idx].progress = nil
                snapshot.blocks[idx].lastWords = "Interrupted (^C)"
                snapshot.blocks[idx].updatedAt = RexTime.nowISO()
                let updated = snapshot.blocks[idx]
                syncPaneState(blockId: blockId, state: .idle)
                recomputeAndBump()
                continuation.yield(
                    .blockUpsert(
                        revision: snapshot.revision,
                        block: updated,
                        attentionCount: snapshot.attentionCount,
                        counts: snapshot.counts
                    )
                )
            }
        } else {
            appendScreenVT(blockId: blockId, text: "\u{1B}[2m[\(key.rawValue)]\u{1B}[0m ")
        }
        return KeyResponse(ok: true, blockId: blockId, key: key.rawValue, bytesWritten: 1)
    }

    public func answerPrompt(
        blockId: String,
        request: PromptAnswerRequest
    ) async throws -> PromptAnswerResponse {
        if let prev = promptIdempotency[request.idempotencyKey] {
            return PromptAnswerResponse(
                ok: true,
                blockId: prev.blockId,
                promptId: prev.promptId,
                optionId: prev.optionId,
                status: "deduped",
                verified: true,
                waitMs: 0
            )
        }

        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }),
            let prompt = snapshot.blocks[idx].prompt
        else {
            throw notFound(blockId)
        }
        guard prompt.promptId == request.promptId, prompt.fingerprint == request.fingerprint else {
            throw RexAPIError(
                statusCode: 409,
                code: "prompt_changed",
                message: "Prompt changed on screen before answer could be applied.",
                retryable: false,
                draftPreview: nil
            )
        }
        guard let option = prompt.options.first(where: { $0.optionId == request.optionId }) else {
            throw notFound(request.optionId)
        }
        if option.requiresConfirm && !request.confirmed {
            throw RexAPIError(
                statusCode: 409,
                code: "confirm_required",
                message: "Option '\(option.shortLabel)' requires confirmation.",
                retryable: false,
                draftPreview: nil
            )
        }

        // Enforce 300ms Claude key-drop guard contract.
        let waitMs = max(0, prompt.armDelayMs)
        if waitMs > 0 {
            try? await Task.sleep(for: .milliseconds(waitMs))
        }

        let now = RexTime.nowISO()
        let denied = option.style == .danger
        let nextState: BlockState = denied ? .idle : .working

        snapshot.blocks[idx].prompt = nil
        snapshot.blocks[idx].blockedKind = nil
        snapshot.blocks[idx].elevatedChildStatus = false
        snapshot.blocks[idx].state = nextState
        snapshot.blocks[idx].progress = denied ? nil : 18
        snapshot.blocks[idx].unread = false
        snapshot.blocks[idx].unreadCount = 0
        snapshot.blocks[idx].updatedAt = now
        snapshot.blocks[idx].lastWords =
            denied
            ? "Denied: \(option.label)"
            : "Approved '\(option.shortLabel)' — running…"
        syncPaneState(blockId: blockId, state: nextState)
        recomputeAndBump()

        appendScreenVT(
            blockId: blockId,
            text:
                "\n\u{1B}[32m✓\u{1B}[0m Selected \u{1B}[1m\(option.label)\u{1B}[0m (verified after \(waitMs)ms guard)\n"
        )
        if transcripts[blockId] != nil {
            generatedCounter += 1
            let note = TranscriptTurn(
                turnId: "turn:demo-\(generatedCounter)",
                blockId: blockId,
                role: "system",
                text:
                    "Prompt resolved: **\(option.label)**\(request.customText.map { " — \($0)" } ?? "")",
                timestamp: now,
                streaming: false,
                model: nil,
                tools: [],
                durationMs: waitMs
            )
            transcripts[blockId]?.turns.append(note)
            continuation.yield(.transcriptAppend(blockId: blockId, turns: [note]))
        }

        continuation.yield(.snapshot(snapshot))

        let resp = PromptAnswerResponse(
            ok: true,
            blockId: blockId,
            promptId: request.promptId,
            optionId: request.optionId,
            status: "accepted",
            verified: true,
            waitMs: waitMs
        )
        promptIdempotency[request.idempotencyKey] = resp
        return resp
    }

    public func ownBlock(
        blockId: String,
        take: Bool,
        cols: Int?,
        rows: Int?
    ) async throws -> OwnBlockResponse {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        snapshot.blocks[idx].ownerClientId =
            take
            ? "client:019af8a0-9099-7000-8000-000000000099"
            : "client:019af8a0-9001-7000-8000-000000000001"
        if take, let cols, let rows {
            snapshot.blocks[idx].cols = cols
            snapshot.blocks[idx].rows = rows
        }
        let b = snapshot.blocks[idx]
        return OwnBlockResponse(
            ok: true,
            blockId: blockId,
            owned: take,
            ownerClientId: b.ownerClientId,
            cols: b.cols,
            rows: b.rows
        )
    }

    public func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        snapshot.blocks[idx].cols = cols
        snapshot.blocks[idx].rows = rows
        return ResizeResponse(ok: true, blockId: blockId, cols: cols, rows: rows)
    }

    public func fetchDiff(blockId: String) async throws -> DiffResponse {
        diffs[blockId]
            ?? DiffResponse(ok: true, blockId: blockId, git: nil, truncated: false, files: [])
    }

    public func focusOnMac(blockId: String) async throws -> FocusMacResponse {
        FocusMacResponse(
            ok: true,
            blockId: blockId,
            clientId: actionsResponse.clientId ?? "client:019af8a0-9001-7000-8000-000000000001"
        )
    }

    public func fetchActions(query: String) async throws -> ActionsResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered =
            q.isEmpty
            ? actionsResponse.actions
            : actionsResponse.actions.filter {
                $0.label.lowercased().contains(q)
                    || $0.name.lowercased().contains(q)
                    || $0.description.lowercased().contains(q)
            }
        return ActionsResponse(
            ok: true,
            clientId: actionsResponse.clientId,
            clientLabel: actionsResponse.clientLabel,
            actions: filtered
        )
    }

    public func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse {
        guard let item = actionsResponse.actions.first(where: { $0.name == name }) else {
            throw RexAPIError(
                statusCode: 403,
                code: "verb_not_allowed",
                message: "Verb '\(name)' is not allowlisted.",
                retryable: false,
                draftPreview: nil
            )
        }
        if item.destructive && !confirmed {
            throw RexAPIError(
                statusCode: 409,
                code: "confirm_required",
                message: "Action '\(item.label)' requires explicit confirmation.",
                retryable: false,
                draftPreview: nil
            )
        }
        return ActionPerformResponse(ok: true, action: name, performedAt: RexTime.nowISO())
    }

    public func createSession(label: String?, cwd: String?, preset: AgentKind) async throws
        -> WorkspaceCreateResponse
    {
        generatedCounter += 1
        let suffix = String(format: "%012d", generatedCounter)
        let sessionId = "session:019af8a0-1900-7000-8000-\(suffix)"
        let windowId = "window:019af8a0-1910-7000-8000-\(suffix)"
        let blockId = "block:019af8a0-2900-7000-8000-\(suffix)"
        let sLabel = (label?.isEmpty == false ? label! : "workspace-\(generatedCounter)")
        let dir = (cwd?.isEmpty == false ? cwd! : "/Users/dev/Developer/proj/\(sLabel)")

        let block = makeBlock(
            blockId: blockId,
            sessionId: sessionId,
            windowId: windowId,
            sessionLabel: sLabel,
            windowLabel: "Main",
            preset: preset,
            cwd: dir
        )
        let pane = PaneRect(
            blockId: blockId,
            layer: "tiled",
            x: 0, y: 0, w: 1, h: 1,
            focused: true,
            state: .idle,
            agent: preset,
            title: block.title
        )
        let window = WindowGroup(
            windowId: windowId,
            sessionId: sessionId,
            label: "Main",
            index: 0,
            focusedBlockId: blockId,
            panes: [pane]
        )
        snapshot.sessions.append(
            SessionGroup(
                sessionId: sessionId,
                label: sLabel,
                revision: 1,
                activeWindowId: windowId,
                windows: [window]
            )
        )
        snapshot.blocks.append(block)
        seedNewBlockContent(block)
        recomputeAndBump()
        continuation.yield(.snapshot(snapshot))
        return WorkspaceCreateResponse(
            ok: true,
            sessionId: sessionId,
            windowId: windowId,
            blockId: blockId
        )
    }

    public func createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        guard let sIdx = snapshot.sessions.firstIndex(where: { $0.sessionId == sessionId }) else {
            throw notFound(sessionId)
        }
        generatedCounter += 1
        let suffix = String(format: "%012d", generatedCounter)
        let windowId = "window:019af8a0-1920-7000-8000-\(suffix)"
        let blockId = "block:019af8a0-2920-7000-8000-\(suffix)"
        let wLabel =
            (label?.isEmpty == false
                ? label! : "Window \(snapshot.sessions[sIdx].windows.count + 1)")
        let sLabel = snapshot.sessions[sIdx].label
        let dir = (cwd?.isEmpty == false ? cwd! : "/Users/dev/Developer/proj/\(sLabel)")

        let block = makeBlock(
            blockId: blockId,
            sessionId: sessionId,
            windowId: windowId,
            sessionLabel: sLabel,
            windowLabel: wLabel,
            preset: preset,
            cwd: dir
        )
        let pane = PaneRect(
            blockId: blockId,
            layer: "tiled",
            x: 0, y: 0, w: 1, h: 1,
            focused: true,
            state: .idle,
            agent: preset,
            title: block.title
        )
        let window = WindowGroup(
            windowId: windowId,
            sessionId: sessionId,
            label: wLabel,
            index: snapshot.sessions[sIdx].windows.count,
            focusedBlockId: blockId,
            panes: [pane]
        )
        snapshot.sessions[sIdx].windows.append(window)
        snapshot.sessions[sIdx].activeWindowId = windowId
        snapshot.blocks.append(block)
        seedNewBlockContent(block)
        recomputeAndBump()
        continuation.yield(.snapshot(snapshot))
        return WorkspaceCreateResponse(
            ok: true,
            sessionId: sessionId,
            windowId: windowId,
            blockId: blockId
        )
    }

    public func splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        guard let source = snapshot.blocks.first(where: { $0.blockId == blockId }),
            let sIdx = snapshot.sessions.firstIndex(where: { $0.sessionId == source.sessionId }),
            let wIdx = snapshot.sessions[sIdx].windows.firstIndex(where: {
                $0.windowId == source.windowId
            }),
            let pIdx = snapshot.sessions[sIdx].windows[wIdx].panes.firstIndex(where: {
                $0.blockId == blockId
            })
        else {
            throw notFound(blockId)
        }

        generatedCounter += 1
        let suffix = String(format: "%012d", generatedCounter)
        let newBlockId = "block:019af8a0-2930-7000-8000-\(suffix)"
        let block = makeBlock(
            blockId: newBlockId,
            sessionId: source.sessionId,
            windowId: source.windowId,
            sessionLabel: source.sessionLabel,
            windowLabel: source.windowLabel,
            preset: preset,
            cwd: cwd ?? source.cwd
        )

        var oldPane = snapshot.sessions[sIdx].windows[wIdx].panes[pIdx]
        oldPane.focused = false
        let newPane: PaneRect
        if direction == "down" {
            let halfH = oldPane.h / 2.0
            oldPane.h = halfH
            newPane = PaneRect(
                blockId: newBlockId,
                layer: "tiled",
                x: oldPane.x,
                y: oldPane.y + halfH,
                w: oldPane.w,
                h: halfH,
                focused: true,
                state: .idle,
                agent: preset,
                title: block.title
            )
        } else {
            let halfW = oldPane.w / 2.0
            oldPane.w = halfW
            newPane = PaneRect(
                blockId: newBlockId,
                layer: "tiled",
                x: oldPane.x + halfW,
                y: oldPane.y,
                w: halfW,
                h: oldPane.h,
                focused: true,
                state: .idle,
                agent: preset,
                title: block.title
            )
        }

        snapshot.sessions[sIdx].windows[wIdx].panes[pIdx] = oldPane
        snapshot.sessions[sIdx].windows[wIdx].panes.append(newPane)
        snapshot.sessions[sIdx].windows[wIdx].focusedBlockId = newBlockId
        snapshot.blocks.append(block)
        seedNewBlockContent(block)
        recomputeAndBump()
        continuation.yield(.snapshot(snapshot))

        return WorkspaceCreateResponse(
            ok: true,
            sessionId: source.sessionId,
            windowId: source.windowId,
            blockId: newBlockId
        )
    }

    public func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse {
        guard let idx = snapshot.blocks.firstIndex(where: { $0.blockId == blockId }) else {
            throw notFound(blockId)
        }
        let target = snapshot.blocks[idx]
        if (target.state == .working || target.state == .blocked) && !confirmed {
            throw RexAPIError(
                statusCode: 409,
                code: "confirm_required",
                message: "Pane is active (\(target.state.rawValue)); confirm to close.",
                retryable: false,
                draftPreview: nil
            )
        }

        snapshot.blocks.remove(at: idx)
        var emptyRemaining = false
        if let sIdx = snapshot.sessions.firstIndex(where: { $0.sessionId == target.sessionId }) {
            for wIdx in snapshot.sessions[sIdx].windows.indices {
                snapshot.sessions[sIdx].windows[wIdx].panes.removeAll { $0.blockId == blockId }
            }
            snapshot.sessions[sIdx].windows.removeAll { $0.panes.isEmpty }
            emptyRemaining = snapshot.sessions[sIdx].windows.isEmpty
        }
        recomputeAndBump()
        continuation.yield(
            .blockRemoved(
                revision: snapshot.revision,
                blockId: blockId,
                sessionId: target.sessionId,
                windowId: target.windowId,
                attentionCount: snapshot.attentionCount,
                counts: snapshot.counts
            )
        )
        continuation.yield(
            .sessionsChanged(revision: snapshot.revision, sessions: snapshot.sessions))
        return CloseBlockResponse(
            ok: true,
            blockId: blockId,
            emptySessionRemaining: emptyRemaining
        )
    }

    public func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse
    {
        let start = Date()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            return SearchResponse(
                ok: true,
                query: query,
                scope: scope.rawValue,
                capped: false,
                elapsedMs: 0,
                rosterHits: [],
                transcriptHits: []
            )
        }

        var rosterHits: [RosterSearchHit] = []
        if scope == .all || scope == .roster {
            for b in snapshot.blocks {
                if let match = matchBlock(b, query: q) {
                    rosterHits.append(match)
                }
            }
            rosterHits.sort { $0.score > $1.score }
        }

        var transcriptHits: [TranscriptSearchHit] = []
        if scope == .all || scope == .transcripts {
            let byID = Dictionary(uniqueKeysWithValues: snapshot.blocks.map { ($0.blockId, $0) })
            for (blockId, tr) in transcripts {
                guard let b = byID[blockId] else { continue }
                for turn in tr.turns where turn.role == "user" || turn.role == "assistant" {
                    let lower = turn.text.lowercased()
                    guard let range = lower.range(of: q) else { continue }
                    let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                    let windowStart = max(0, offset - 36)
                    let startIdx = turn.text.index(turn.text.startIndex, offsetBy: windowStart)
                    let endIdx = turn.text.index(
                        startIdx,
                        offsetBy: min(
                            140, turn.text.distance(from: startIdx, to: turn.text.endIndex))
                    )
                    let snippet = String(turn.text[startIdx..<endIdx])
                        .replacingOccurrences(of: "\n", with: " ")
                    let matchStart = offset - windowStart
                    transcriptHits.append(
                        TranscriptSearchHit(
                            blockId: blockId,
                            turnId: turn.turnId,
                            role: turn.role,
                            title: b.title,
                            agent: b.agent,
                            timestamp: turn.timestamp,
                            snippet: snippet,
                            matchStart: max(0, matchStart),
                            matchLength: q.count
                        )
                    )
                }
            }
        }

        let elapsed = max(1, Int(Date().timeIntervalSince(start) * 1000))
        return SearchResponse(
            ok: true,
            query: query,
            scope: scope.rawValue,
            capped: rosterHits.count > limit || transcriptHits.count > limit,
            elapsedMs: elapsed,
            rosterHits: Array(rosterHits.prefix(limit)),
            transcriptHits: Array(transcriptHits.prefix(limit))
        )
    }

    public func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?
    ) async {
        subscribedStreams[blockId] = streamId
        if let screen = try? await fetchScreen(blockId: blockId, lines: 2000, unwrap: true) {
            continuation.yield(
                .terminalReady(
                    blockId: blockId,
                    streamId: streamId,
                    cols: fitMode ? (cols ?? screen.cols) : screen.cols,
                    rows: fitMode ? (rows ?? screen.rows) : screen.rows,
                    mode2004: screen.mode2004,
                    altScreen: screen.altScreen,
                    ownerClientId: screen.ownerClientId,
                    reset: true
                )
            )
            continuation.yield(
                .terminalData(
                    blockId: blockId,
                    streamId: streamId,
                    payload: Data(screen.content.utf8)
                )
            )
        }
    }

    public func unsubscribeTerminal(blockId: String, streamId: UInt8) async {
        subscribedStreams.removeValue(forKey: blockId)
    }

    public func sendTerminalRawInput(blockId: String, data: String) async {
        let printable = data.replacingOccurrences(of: "\u{1B}", with: "ESC")
        appendScreenVT(blockId: blockId, text: printable)
    }

    public func subscribeTranscript(blockId: String) async {}
    public func unsubscribeTranscript(blockId: String) async {}
    public func subscribeVoice() async {}
    public func unsubscribeVoice() async {}

    // MARK: - File Attach

    /// Fakes an upload with visible progress. A name starting with `fail` fails, so the retry
    /// path can be exercised without a bridge.
    public func uploadBlockFile(
        blockId: String,
        fileURL: URL,
        fileName: String,
        contentType: String,
        progress: @escaping BlockFileUploader.ProgressHandler
    ) async throws -> BlockFileUploadResponse {
        let byteCount = try BlockFileUploader.fileSize(at: fileURL)
        guard byteCount <= BlockFileUploadPolicy.maxBytes else {
            throw BlockFileUploadPolicy.tooLargeError(byteCount: byteCount)
        }

        let steps = 10
        for step in 1...steps {
            try await Task.sleep(for: .milliseconds(80))
            progress(Double(step) / Double(steps))
        }

        if fileName.lowercased().hasPrefix("fail") {
            throw RexAPIError(
                statusCode: 502,
                code: "rex_unavailable",
                message: "Demo: the Mac-side copy failed.",
                retryable: true,
                draftPreview: nil
            )
        }

        let diskName = fileName.replacingOccurrences(of: "/", with: "_")
        return BlockFileUploadResponse(
            blockId: blockId,
            name: diskName,
            bytes: byteCount,
            path: "/demo/files/\(diskName)"
        )
    }

    // MARK: - Internal Helpers

    private func appendScreenVT(blockId: String, text: String) {
        if var screen = screens[blockId] {
            screen.content += text
            screens[blockId] = screen
        }
        if let sid = subscribedStreams[blockId] {
            continuation.yield(
                .terminalData(blockId: blockId, streamId: sid, payload: Data(text.utf8))
            )
        }
    }

    private func recomputeAndBump() {
        snapshot.blocks = PulseSorting.sortBlocks(snapshot.blocks)
        snapshot.counts = PulseSorting.computeCounts(for: snapshot.blocks)
        snapshot.attentionCount = PulseSorting.computeAttentionCount(for: snapshot.blocks)
        snapshot.revision += 1
        snapshot.generatedAt = RexTime.nowISO()
    }

    private func syncPaneState(blockId: String, state: BlockState) {
        for sIdx in snapshot.sessions.indices {
            for wIdx in snapshot.sessions[sIdx].windows.indices {
                for pIdx in snapshot.sessions[sIdx].windows[wIdx].panes.indices
                where snapshot.sessions[sIdx].windows[wIdx].panes[pIdx].blockId == blockId {
                    snapshot.sessions[sIdx].windows[wIdx].panes[pIdx].state = state
                }
            }
        }
    }

    private func makeBlock(
        blockId: String,
        sessionId: String,
        windowId: String,
        sessionLabel: String,
        windowLabel: String,
        preset: AgentKind,
        cwd: String
    ) -> BlockSummary {
        let app: String =
            switch preset {
            case .claude: "claude-code"
            case .codex: "codex"
            case .agy: "antigravity"
            case .shell: "zsh"
            }
        return BlockSummary(
            blockId: blockId,
            sessionId: sessionId,
            windowId: windowId,
            sessionLabel: sessionLabel,
            windowLabel: windowLabel,
            title: "\(preset.displayName) · \(windowLabel)",
            agent: preset,
            agentApp: app,
            state: .idle,
            blockedKind: nil,
            progress: nil,
            lastWords: preset == .shell
                ? "dev@my-mac \(sessionLabel) %" : "Ready for instruction…",
            cwd: cwd,
            repo: sessionLabel,
            branch: "main",
            dirty: false,
            diffAdded: 0,
            diffRemoved: 0,
            ports: [],
            hasTranscript: preset != .shell,
            transcriptProfile: preset == .claude
                ? "~/.claude" : (preset == .codex ? "~/.codex" : nil),
            voiceAttached: false,
            lastExit: 0,
            mode2004: true,
            cols: 120,
            rows: 36,
            ownerClientId: "client:019af8a0-9001-7000-8000-000000000001",
            pinned: false,
            muted: false,
            unread: false,
            unreadCount: 0,
            updatedAt: RexTime.nowISO(),
            prompt: nil,
            elevatedChildStatus: false,
            flavor: "terminal"
        )
    }

    private func seedNewBlockContent(_ block: BlockSummary) {
        screens[block.blockId] = ScreenResponse(
            ok: true,
            blockId: block.blockId,
            format: "vt",
            cols: block.cols,
            rows: block.rows,
            cursorX: 0,
            cursorY: 2,
            cursorVisible: true,
            mode2004: true,
            altScreen: false,
            ownerClientId: block.ownerClientId,
            snapshotSeq: 1,
            content:
                "\u{1B}[32m●\u{1B}[0m Started \u{1B}[1m\(block.title)\u{1B}[0m in \u{1B}[36m\(block.cwd)\u{1B}[0m\n\u{1B}[2m> Ready…\u{1B}[0m\n"
        )
        if block.hasTranscript {
            transcripts[block.blockId] = TranscriptResponse(
                ok: true,
                blockId: block.blockId,
                source: "demo",
                profilePath: block.transcriptProfile,
                sessionFile: nil,
                hasMore: false,
                nextCursor: nil,
                totalTurns: 0,
                turns: []
            )
        }
    }

    private func matchBlock(_ b: BlockSummary, query q: String) -> RosterSearchHit? {
        func make(field: String, snippet: String, score: Double) -> RosterSearchHit {
            RosterSearchHit(
                blockId: b.blockId,
                sessionId: b.sessionId,
                title: b.title,
                sessionLabel: b.sessionLabel,
                windowLabel: b.windowLabel,
                agent: b.agent,
                state: b.state,
                branch: b.branch,
                ports: b.ports,
                matchField: field,
                snippet: snippet,
                score: score
            )
        }

        if b.title.lowercased().contains(q) {
            return make(field: "title", snippet: b.title, score: 1.0)
        }
        if let branch = b.branch, branch.lowercased().contains(q) {
            return make(field: "branch", snippet: branch, score: 0.92)
        }
        let cleanedPort = q.hasPrefix(":") ? String(q.dropFirst()) : q
        if let port = b.ports.first(where: { String($0).contains(cleanedPort) }),
            !cleanedPort.isEmpty
        {
            return make(field: "port", snippet: ":\(port)", score: 0.90)
        }
        if b.sessionLabel.lowercased().contains(q) || b.windowLabel.lowercased().contains(q) {
            return make(
                field: "session",
                snippet: "\(b.sessionLabel) › \(b.windowLabel)",
                score: 0.85
            )
        }
        if let repo = b.repo, repo.lowercased().contains(q) {
            return make(field: "repo", snippet: repo, score: 0.80)
        }
        if b.lastWords.lowercased().contains(q) {
            return make(field: "lastWords", snippet: b.lastWords, score: 0.72)
        }
        return nil
    }

    private func notFound(_ id: String) -> RexAPIError {
        RexAPIError(
            statusCode: 404,
            code: "not_found",
            message: "Unknown ID: \(id)",
            retryable: false,
            draftPreview: nil
        )
    }
}
