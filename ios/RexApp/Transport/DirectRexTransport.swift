import Foundation

/// Direct zero-bridge transport connecting straight to Rex Server `tsnet` endpoint
/// (`wss://my-mac-rex.example.ts.net/api/control` subprotocol `rex.control.v1`, rev 37,
/// plus `/api/data` subprotocol `rex.data.terminal.v1`).
/// Uses verbatim `snake_case`, uncompressed `<512 B` `hello`, `OscNormalizer` child elevation,
/// DEC 2004 check, and `DirectRexFraming` (`GHOSTSNP` skip + APC nonce auth + `UInt64` resume).
actor DirectRexTransport: RexTransport {
    nonisolated let mode: TransportMode = .direct
    nonisolated let displayEndpoint: String
    nonisolated let events: AsyncStream<RexTransportEvent>

    private let baseURL: URL
    private let session: URLSession
    private let continuation: AsyncStream<RexTransportEvent>.Continuation
    private let metaDefaultsKey = "dev.nathan.rex.directLocalMeta.v1"

    private var controlTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private var isStopped = true
    private var nextRPCID = 1
    private var pendingRPCs: [String: CheckedContinuation<Data, Error>] = [:]
    private var clientID: String?
    private var reconnectToken: String?
    private var serverVersion = "1.0.2-preview.2"
    private var snapshotRevision: UInt64 = 0
    private var bootstrapSeq: Int = 0

    private var sessionsByID: [String: SessionGroup] = [:]
    private var blocksByID: [String: BlockSummary] = [:]
    private var detailsByID: [String: DemoBlockDetailBody] = [:]

    private var dataStreams: [String: DataStreamHandle] = [:]
    private var consecutiveFailures = 0
    private var backoffMs: Double = 500

    private struct DataStreamHandle {
        let blockId: String
        let streamId: UInt8
        var socket: URLSessionWebSocketTask?
        var task: Task<Void, Never>?
        var reconnectToken: Data?
        var bytesConsumed: UInt64 = 0
    }

    init(baseURLString: String) {
        let resolved = TransportURLHelper.normalizedBaseURL(baseURLString)
        self.baseURL = resolved
        self.displayEndpoint = resolved.absoluteString

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: config)

        var cont: AsyncStream<RexTransportEvent>.Continuation!
        self.events = AsyncStream { cont = $0 }
        self.continuation = cont
    }

    deinit {
        continuation.finish()
    }

    func connect() async {
        isStopped = false
        consecutiveFailures = 0
        backoffMs = 500
        reconnectTask?.cancel()
        await openControlSocket()
    }

    func disconnect() async {
        isStopped = true
        reconnectTask?.cancel()
        receiveTask?.cancel()
        controlTask?.cancel(with: .normalClosure, reason: nil)
        controlTask = nil

        for (_, handle) in dataStreams {
            handle.task?.cancel()
            // Send WS close 1000 only when truly unsubscribing.
            handle.socket?.cancel(with: .normalClosure, reason: nil)
        }
        dataStreams.removeAll()
        failAllPendingRPCs(RexAPIError.network("Direct Rex socket closed."))
        continuation.yield(.connectionChanged(.disconnected))
    }

    func handleForegroundWake() async {
        guard !isStopped else {
            return
        }
        if controlTask == nil {
            await openControlSocket()
            return
        }
        let started = Date()
        do {
            _ = try await callRPC(method: "server.version", payload: [:])
            let rtt = max(1, Int(Date().timeIntervalSince(started) * 1000))
            continuation.yield(.connectionChanged(.connected(rttMs: rtt)))
        } catch {
            await handleControlDrop(error)
        }
    }

    // MARK: - Control Socket (`rex.control.v1`, rev 37)

    private func openControlSocket() async {
        guard !isStopped else {
            return
        }

        continuation.yield(
            .connectionChanged(
                consecutiveFailures == 0 ? .connecting : .reconnecting(attempt: consecutiveFailures)
            )
        )

        let url = TransportURLHelper.webSocketURL(fromBase: baseURL, path: "/api/control")
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        // Uncompressed handshake requirement (`hello` < 512 bytes, no permessage-deflate).
        req.setValue("", forHTTPHeaderField: "Sec-WebSocket-Extensions")
        req.setValue("rex.control.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let task = session.webSocketTask(with: req)
        controlTask = task
        task.resume()

        // Strictly < 512 B snake_case hello frame (api_revision: 37).
        var hello: [String: Any] = [
            "type": "hello",
            "api_revision": 37,
            "client": [
                "kind": "app",
                "platform": "other",
                "name": "rex-app",
                "version": "0.1.0",
            ],
        ]
        if let token = reconnectToken {
            hello["reconnect_token"] = token
        }

        let started = Date()
        do {
            let helloData = try JSONSerialization.data(withJSONObject: hello)
            guard helloData.count < 512, let helloText = String(data: helloData, encoding: .utf8)
            else {
                throw RexAPIError(
                    statusCode: 400,
                    code: "invalid_request",
                    message: "Direct Rex hello frame exceeded 512 bytes.",
                    retryable: false,
                    draftPreview: nil
                )
            }
            try await task.send(.string(helloText))

            let first = try await task.receive()
            guard case .string(let welcomeText) = first,
                let welcomeData = welcomeText.data(using: .utf8),
                let obj = try JSONSerialization.jsonObject(with: welcomeData) as? [String: Any],
                obj["type"] as? String == "welcome"
            else {
                throw RexAPIError.network("Expected rex.control.v1 welcome frame.")
            }

            if let clientObj = obj["client"] as? [String: Any] {
                clientID = clientObj["id"] as? String
                reconnectToken = clientObj["reconnect_token"] as? String
            }

            let rtt = max(1, Int(Date().timeIntervalSince(started) * 1000))
            consecutiveFailures = 0
            backoffMs = 500
            continuation.yield(.connectionChanged(.connected(rttMs: rtt)))

            receiveTask = Task { [weak self] in
                await self?.controlReceiveLoop(task: task)
            }

            if let snapshot = try? await bootstrapState() {
                continuation.yield(.snapshot(snapshot))
            }
        } catch {
            if controlTask === task {
                await handleControlDrop(error)
            }
        }
    }

    private func controlReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && controlTask === task {
            do {
                let message = try await task.receive()
                let data: Data? =
                    switch message {
                    case .string(let s): s.data(using: .utf8)
                    case .data(let d): d
                    @unknown default: nil
                    }
                guard let data,
                    let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let type = obj["type"] as? String
                else {
                    continue
                }
                handleControlObject(type: type, obj: obj, rawData: data)
            } catch {
                if controlTask === task && !isStopped {
                    await handleControlDrop(error)
                }
                return
            }
        }
    }

    private func handleControlObject(type: String, obj: [String: Any], rawData: Data) {
        if type == "response", let id = obj["id"] as? String {
            guard let cont = pendingRPCs.removeValue(forKey: id) else {
                return
            }
            if let err = obj["error"] as? [String: Any] {
                let code = err["code"] as? String ?? "rex_error"
                let msg = err["message"] as? String ?? "Rex RPC error"
                let status = err["status"] as? Int ?? 500
                cont.resume(
                    throwing: RexAPIError(
                        statusCode: status,
                        code: code,
                        message: msg,
                        retryable: status >= 500,
                        draftPreview: nil
                    )
                )
            } else {
                cont.resume(returning: rawData)
            }
            return
        }

        if type == "event" {
            let seq = obj["seq"] as? Int ?? 0
            if seq > 0 && seq <= bootstrapSeq {
                return
            }
            let eventName = obj["event"] as? String ?? ""
            if eventName == "block_owner_changed",
                let payload = obj["payload"] as? [String: Any],
                let blockId = payload["block_id"] as? String
            {
                let owner = payload["owner_client_id"] as? String
                if var block = blocksByID[blockId] {
                    block.ownerClientId = owner
                    blocksByID[blockId] = block
                    emitUpsert(block)
                }
            } else if eventName.hasPrefix("session.") || eventName.hasPrefix("block.")
                || eventName.hasPrefix("terminal.")
            {
                Task { [weak self] in
                    if let snap = try? await self?.bootstrapState() {
                        self?.continuation.yield(.snapshot(snap))
                    }
                }
            }
        }
    }

    private func handleControlDrop(_ error: Error) async {
        receiveTask?.cancel()
        receiveTask = nil
        controlTask?.cancel(with: .goingAway, reason: nil)
        controlTask = nil
        failAllPendingRPCs(error)

        guard !isStopped else {
            return
        }
        consecutiveFailures += 1
        if consecutiveFailures >= 4 {
            continuation.yield(
                .connectionChanged(
                    .unreachable(
                        message:
                            "Direct Rex unreachable at \(TransportURLHelper.hostAndPort(of: baseURL))."
                    )
                )
            )
        } else {
            continuation.yield(.connectionChanged(.reconnecting(attempt: consecutiveFailures)))
        }

        let delay = min(10_000.0, backoffMs) * Double.random(in: 0.8...1.2)
        backoffMs = min(10_000.0, backoffMs * 2.0)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay)))
            await self?.openControlSocket()
        }
    }

    private func failAllPendingRPCs(_ error: Error) {
        let copy = pendingRPCs
        pendingRPCs.removeAll()
        for (_, cont) in copy {
            cont.resume(throwing: error)
        }
    }

    private func callRPC(method: String, payload: [String: Any]) async throws -> [String: Any] {
        guard let task = controlTask else {
            throw RexAPIError(
                statusCode: 503,
                code: "rex_unavailable",
                message: "Direct Rex control socket is disconnected.",
                retryable: true,
                draftPreview: nil
            )
        }
        let id = String(nextRPCID)
        nextRPCID += 1
        let frame: [String: Any] = [
            "type": "request",
            "id": id,
            "method": method,
            "payload": payload,
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw RexAPIError.network("Failed to encode RPC request.")
        }

        let rawData: Data = try await withCheckedThrowingContinuation { cont in
            pendingRPCs[id] = cont
            Task {
                do {
                    try await task.send(.string(text))
                } catch {
                    self.cancelPendingRPC(id: id, error: error)
                }
            }
        }
        return (try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]) ?? [:]
    }

    private func cancelPendingRPC(id: String, error: Error) {
        if let cont = pendingRPCs.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    // MARK: - Bootstrap & Normalization

    private func bootstrapState() async throws -> StateSnapshot {
        let resp = try await callRPC(
            method: "session.bootstrap",
            payload: [
                "attach_all": true,
                "event_scope": "all",
                "server_status": true,
            ]
        )
        bootstrapSeq = resp["seq"] as? Int ?? bootstrapSeq
        let payload = resp["payload"] as? [String: Any] ?? [:]

        if let status = payload["server_status"] as? [String: Any],
            let ver = status["rex_version"] as? String ?? status["version"] as? String
        {
            serverVersion = ver
        }

        // Live rev-37 wire shape (#15):
        // - `selected_session` wraps `{ session, view }`
        // - `attach_all.sessions` (or top-level `sessions`) holds lightweight `{ session_id, label }`
        //   entries whose full `view` requires a follow-up `session.attach` / `session.view`.
        var hydratedByID: [String: (label: String, view: [String: Any])] = [:]
        var orderedIDs: [String] = []

        func remember(_ id: String, label: String, view: [String: Any]?) {
            if !orderedIDs.contains(id) {
                orderedIDs.append(id)
            }
            if let view {
                hydratedByID[id] = (label, view)
            } else if hydratedByID[id] == nil {
                hydratedByID[id] = (label, [:])
            }
        }

        if let selected = payload["selected_session"] as? [String: Any] {
            let meta = selected["session"] as? [String: Any] ?? selected
            if let sid = meta["session_id"] as? String ?? meta["id"] as? String {
                let lbl = meta["label"] as? String ?? meta["name"] as? String ?? "session"
                let view = selected["view"] as? [String: Any]
                remember(sid, label: lbl, view: view)
            }
        }

        let attachAllObj = payload["attach_all"] as? [String: Any]
        let rawSessions =
            (attachAllObj?["sessions"] as? [[String: Any]])
            ?? (payload["sessions"] as? [[String: Any]]) ?? []
        for sObj in rawSessions {
            guard let sid = sObj["session_id"] as? String ?? sObj["id"] as? String else {
                continue
            }
            let lbl = sObj["label"] as? String ?? sObj["name"] as? String ?? "session"
            let inlineView =
                sObj["view"] as? [String: Any]
                ?? (sObj["windows"] != nil ? sObj : nil)
            remember(sid, label: lbl, view: inlineView)
        }

        let localMeta = loadLocalMeta()
        var nextSessions: [SessionGroup] = []
        var nextBlocks: [BlockSummary] = []

        for sessionId in orderedIDs {
            let entry = hydratedByID[sessionId]
            let sessionLabel = entry?.label ?? "session"
            var view = entry?.view ?? [:]
            if view["windows"] == nil {
                // Attach non-selected sessions explicitly so `view` is populated and `data.connect` works.
                if let attached = try? await callRPC(
                    method: "session.attach",
                    payload: ["session_id": sessionId]
                ), let aPayload = attached["payload"] as? [String: Any] {
                    view = aPayload["view"] as? [String: Any] ?? aPayload
                }
                if view["windows"] == nil,
                    let viewed = try? await callRPC(
                        method: "session.view",
                        payload: ["session_id": sessionId]
                    ), let vPayload = viewed["payload"] as? [String: Any]
                {
                    view = vPayload["view"] as? [String: Any] ?? vPayload
                }
            }

            let revision: UInt64 =
                (view["revision"] as? NSNumber)?.uint64Value
                ?? (view["revision"] as? Int).map { UInt64(max(0, $0)) }
                ?? 0
            let activeWin = view["active_window_id"] as? String
            let rawWindows = view["windows"] as? [[String: Any]] ?? []

            var blockCatalog: [String: [String: Any]] = [:]
            if let viewBlocks = view["blocks"] as? [[String: Any]] {
                for b in viewBlocks {
                    if let bid = b["block_id"] as? String ?? b["id"] as? String {
                        blockCatalog[bid] = b
                    }
                }
            }

            var windows: [WindowGroup] = []
            for (wIdx, wObj) in rawWindows.enumerated() {
                guard let windowId = wObj["window_id"] as? String ?? wObj["id"] as? String else {
                    continue
                }
                let winLabel =
                    wObj["label"] as? String ?? wObj["title"] as? String ?? "Window \(wIdx + 1)"
                let focusedId = wObj["focused_block_id"] as? String
                if let wBlocks = wObj["blocks"] as? [[String: Any]] {
                    for b in wBlocks {
                        if let bid = b["block_id"] as? String ?? b["id"] as? String {
                            blockCatalog[bid] = b
                        }
                    }
                }

                let rawLayers = wObj["layers"] as? [[String: Any]] ?? []
                var panes: [PaneRect] = []
                let paneSources = Self.extractLayerPanes(
                    layers: rawLayers,
                    fallbackBlocks: wObj["blocks"] as? [[String: Any]] ?? [],
                    blockCatalog: blockCatalog
                )

                for (layerKind, bObj) in paneSources {
                    guard let blockId = bObj["block_id"] as? String ?? bObj["id"] as? String else {
                        continue
                    }
                    if let flavor = bObj["flavor"] as? String, flavor != "terminal" {
                        continue
                    }
                    let title = bObj["title"] as? String ?? "Terminal"
                    let meta =
                        localMeta[blockId]
                        ?? BlockMeta(pinned: false, muted: false, unread: false, unreadCount: 0)
                    let process = await fetchProcessDirect(sessionId: sessionId, blockId: blockId)
                    let oscRaw = await fetchOscDirect(sessionId: sessionId, blockId: blockId)
                    let normalized = OscNormalizer.normalize(
                        records: oscRaw,
                        process: process,
                        fallbackApp: process?.foreground?.name ?? "zsh"
                    )
                    let modes = await fetchModesDirect(sessionId: sessionId, blockId: blockId)
                    let ports = await fetchPortsDirect(sessionId: sessionId, blockId: blockId)
                    let cols = bObj["cols"] as? Int ?? 120
                    let rows = bObj["rows"] as? Int ?? 40
                    let agent = Self.inferAgent(app: normalized.effectiveApp, title: title)
                    let cwd = process?.foreground?.cwd ?? process?.child?.cwd ?? "~"

                    let summary = BlockSummary(
                        blockId: blockId,
                        sessionId: sessionId,
                        windowId: windowId,
                        sessionLabel: sessionLabel,
                        windowLabel: winLabel,
                        title: title,
                        agent: agent,
                        agentApp: normalized.effectiveApp,
                        state: normalized.effectiveState,
                        blockedKind: normalized.blockedKind,
                        progress: normalized.progress,
                        lastWords: normalized.message ?? cwd,
                        cwd: cwd,
                        repo: nil,
                        branch: nil,
                        dirty: false,
                        diffAdded: 0,
                        diffRemoved: 0,
                        ports: ports.map(\.port).sorted(),
                        hasTranscript: false,
                        transcriptProfile: nil,
                        voiceAttached: false,
                        lastExit: process?.lastExit,
                        mode2004: modes.bracketedPaste2004,
                        cols: cols,
                        rows: rows,
                        ownerClientId: bObj["owner_client_id"] as? String,
                        pinned: meta.pinned,
                        muted: meta.muted,
                        unread: meta.unread,
                        unreadCount: meta.unreadCount,
                        updatedAt: normalized.annotatedRecords.last?.updatedAt ?? RexTime.nowISO(),
                        prompt: nil,
                        elevatedChildStatus: normalized.elevatedChildStatus,
                        flavor: "terminal"
                    )
                    nextBlocks.append(summary)
                    blocksByID[blockId] = summary
                    detailsByID[blockId] = DemoBlockDetailBody(
                        process: process
                            ?? ProcessInfoModel(
                                lastExit: nil,
                                home: nil,
                                child: nil,
                                foreground: nil,
                                ancestors: []
                            ),
                        oscHistory: normalized.annotatedRecords,
                        ports: ports,
                        modes: modes,
                        size: TerminalSize(
                            cols: cols,
                            rows: rows,
                            cellWidthPx: 7,
                            cellHeightPx: 14
                        )
                    )

                    let rect = bObj["rect"] as? [String: Any] ?? bObj
                    panes.append(
                        PaneRect(
                            blockId: blockId,
                            layer: layerKind == "floating" ? "floating" : "tiled",
                            x: rect["x"] as? Double ?? 0,
                            y: rect["y"] as? Double ?? 0,
                            w: rect["w"] as? Double ?? 1,
                            h: rect["h"] as? Double ?? 1,
                            focused: blockId == focusedId,
                            state: normalized.effectiveState,
                            agent: agent,
                            title: title
                        )
                    )
                }

                windows.append(
                    WindowGroup(
                        windowId: windowId,
                        sessionId: sessionId,
                        label: winLabel,
                        index: wIdx,
                        focusedBlockId: focusedId,
                        panes: panes
                    )
                )
            }

            let group = SessionGroup(
                sessionId: sessionId,
                label: sessionLabel,
                revision: revision,
                activeWindowId: activeWin,
                windows: windows
            )
            nextSessions.append(group)
            sessionsByID[sessionId] = group
        }

        let sorted = PulseSorting.sortBlocks(nextBlocks)
        snapshotRevision += 1
        return StateSnapshot(
            protocolVersion: "rex-bridge.v1",
            mode: "live",
            revision: snapshotRevision,
            generatedAt: RexTime.nowISO(),
            host: HostInfo(
                hostId: "host:direct-rex",
                hostName: baseURL.host ?? "rex-direct",
                tailnetUrl: displayEndpoint,
                directRexUrl: displayEndpoint,
                rexApiRevision: 37,
                rexServerVersion: serverVersion,
                rexConnected: controlTask != nil
            ),
            attentionCount: PulseSorting.computeAttentionCount(for: sorted),
            counts: PulseSorting.computeCounts(for: sorted),
            sessions: nextSessions,
            blocks: sorted,
            voice: .initialOff
        )
    }

    private func fetchProcessDirect(sessionId: String, blockId: String) async -> ProcessInfoModel? {
        guard
            let resp = try? await callRPC(
                method: "com.superlogical.terminal.process",
                payload: ["session_id": sessionId, "block_id": blockId]
            ),
            let p = resp["payload"] as? [String: Any]
        else {
            return nil
        }

        func node(_ raw: [String: Any]?) -> ProcessNode? {
            guard let raw, let pid = raw["pid"] as? Int else { return nil }
            let name = raw["name"] as? String ?? "process"
            return ProcessNode(
                pid: pid,
                name: name,
                argv0: raw["argv0"] as? String ?? name,
                path: raw["path"] as? String,
                cwd: raw["cwd"] as? String
            )
        }

        let ancestors = (p["ancestors"] as? [[String: Any]] ?? []).compactMap(node)
        return ProcessInfoModel(
            lastExit: p["last_exit"] as? Int,
            home: p["home"] as? String,
            child: node(p["child"] as? [String: Any]),
            foreground: node(p["foreground"] as? [String: Any]),
            ancestors: ancestors
        )
    }

    private func fetchOscDirect(sessionId: String, blockId: String) async -> [OscStatusRecord] {
        guard
            let resp = try? await callRPC(
                method: "com.superlogical.terminal.program_status",
                payload: ["session_id": sessionId, "block_id": blockId]
            ),
            let p = resp["payload"] as? [String: Any],
            let records = p["records"] as? [[String: Any]]
        else {
            return []
        }

        return records.map { r in
            let owner = r["owner"] as? [String: Any]
            let state = BlockState(rawValue: r["state"] as? String ?? "idle") ?? .idle
            let kind = (r["kind"] as? String).flatMap(PromptKind.init(rawValue:))
            let app = r["app"] as? String ?? ""
            return OscStatusRecord(
                id: r["id"] as? String,
                state: state,
                kind: kind,
                app: app,
                effectiveApp: r["effective_app"] as? String ?? app,
                progress: r["progress"] as? Int,
                message: r["message"] as? String,
                updatedAt: r["updated_at"] as? String ?? RexTime.nowISO(),
                ownerPid: owner?["pid"] as? Int ?? 0,
                ownerName: owner?["name"] as? String ?? "",
                stale: false,
                elevated: false
            )
        }
    }

    private func fetchModesDirect(sessionId: String, blockId: String) async -> TerminalModes {
        guard
            let resp = try? await callRPC(
                method: "com.superlogical.terminal.modes",
                payload: ["session_id": sessionId, "block_id": blockId]
            ),
            let p = resp["payload"] as? [String: Any]
        else {
            return TerminalModes(
                bracketedPaste2004: true,
                altScreen: false,
                applicationCursor: false,
                focusEvents: false,
                mouseTracking: false,
                kittyKeyboard: false
            )
        }
        return TerminalModes(
            bracketedPaste2004: p["bracketed_paste"] as? Bool ?? p["mode_2004"] as? Bool ?? true,
            altScreen: p["alt_screen"] as? Bool ?? false,
            applicationCursor: p["application_cursor"] as? Bool ?? false,
            focusEvents: p["focus_events"] as? Bool ?? false,
            mouseTracking: p["mouse_tracking"] as? Bool ?? false,
            kittyKeyboard: p["kitty_keyboard"] as? Bool ?? false
        )
    }

    private func fetchPortsDirect(sessionId: String, blockId: String) async -> [ListeningPort] {
        guard
            let resp = try? await callRPC(
                method: "com.superlogical.terminal.ports",
                payload: ["session_id": sessionId, "block_id": blockId]
            ),
            let p = resp["payload"] as? [String: Any],
            let list = p["ports"] as? [[String: Any]]
        else {
            return []
        }
        let host = baseURL.host ?? "127.0.0.1"
        return list.compactMap { item in
            guard let port = item["port"] as? Int else { return nil }
            return ListeningPort(
                port: port,
                protocolName: "tcp",
                address: item["address"] as? String ?? "127.0.0.1",
                pid: item["pid"] as? Int ?? 0,
                processName: item["process_name"] as? String ?? "server",
                url: "http://\(host):\(port)"
            )
        }
    }

    // MARK: - Terminal Data Socket (`rex.data.terminal.v1`)

    func subscribeTerminal(
        blockId: String,
        streamId: UInt8,
        fitMode: Bool,
        cols: Int?,
        rows: Int?
    ) async {
        await unsubscribeTerminal(blockId: blockId, streamId: streamId)

        guard let block = blocksByID[blockId] else {
            return
        }

        if fitMode {
            _ = try? await ownBlock(blockId: blockId, take: true, cols: cols, rows: rows)
        }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runDataStream(
                sessionId: block.sessionId,
                blockId: blockId,
                streamId: streamId
            )
        }
        dataStreams[blockId] = DataStreamHandle(
            blockId: blockId,
            streamId: streamId,
            socket: nil,
            task: task,
            reconnectToken: nil,
            bytesConsumed: 0
        )
    }

    private func runDataStream(sessionId: String, blockId: String, streamId: UInt8) async {
        do {
            // Seed history via terminal.format (unwrap: true) so soft wraps stay intact.
            let screen = try await fetchScreen(blockId: blockId, lines: 2000, unwrap: true)
            continuation.yield(
                .terminalReady(
                    blockId: blockId,
                    streamId: streamId,
                    cols: screen.cols,
                    rows: screen.rows,
                    mode2004: screen.mode2004,
                    altScreen: screen.altScreen,
                    ownerClientId: screen.ownerClientId,
                    reset: true
                )
            )
            if !screen.content.isEmpty {
                continuation.yield(
                    .terminalData(
                        blockId: blockId,
                        streamId: streamId,
                        payload: Data(screen.content.utf8)
                    )
                )
            }

            let existing = dataStreams[blockId]
            let isResume = existing?.reconnectToken != nil
            let handshakeFrame: Data

            if let token = existing?.reconnectToken,
                let resume = DirectRexFraming.encodeResume(
                    reconnectToken: token,
                    bytesConsumed: existing?.bytesConsumed ?? 0
                )
            {
                handshakeFrame = resume
            } else {
                let ticketResp = try await callRPC(
                    method: "data.connect",
                    payload: [
                        "session_id": sessionId,
                        "block_id": blockId,
                        "kind": "terminal",
                    ]
                )
                guard let payload = ticketResp["payload"] as? [String: Any],
                    let ticketStr = payload["ticket"] as? String,
                    let ticketBytes = DirectRexFraming.decodeTicketBase64URL(ticketStr),
                    let hello = DirectRexFraming.encodeHello(ticket16Bytes: ticketBytes)
                else {
                    throw RexAPIError.network("Missing or malformed data.connect ticket.")
                }
                handshakeFrame = hello
            }

            let url = TransportURLHelper.webSocketURL(fromBase: baseURL, path: "/api/data")
            var req = URLRequest(url: url)
            req.setValue("", forHTTPHeaderField: "Sec-WebSocket-Extensions")
            req.setValue("rex.data.terminal.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
            let socket = session.webSocketTask(with: req)
            dataStreams[blockId]?.socket = socket
            socket.resume()

            try await socket.send(.data(handshakeFrame))
            let reply = try await socket.receive()
            guard case .data(let replyData) = reply,
                let serverHandshake = DirectRexFraming.decodeServerHandshake(replyData)
            else {
                throw RexAPIError.network("Malformed rex.data.terminal.v1 handshake.")
            }

            let welcome: DirectRexFraming.WelcomeFrame
            switch serverHandshake {
            case .welcome(let frame):
                welcome = frame
            case .reject(let rawCode, let reason):
                if reason == .closedOrUndercount || reason == .malformedOrOvercount {
                    dataStreams[blockId]?.reconnectToken = nil
                    dataStreams[blockId]?.bytesConsumed = 0
                }
                throw RexAPIError.network("Data stream rejected (0x\(String(rawCode, radix: 16))).")
            }

            dataStreams[blockId]?.reconnectToken = welcome.reconnectToken
            var demuxer = DirectRexStreamDemuxer(
                channelNonce: welcome.channelNonce,
                initialBytesConsumed: isResume ? (existing?.bytesConsumed ?? 0) : 0,
                expectSnapshot: !isResume
            )

            while !Task.isCancelled {
                let msg = try await socket.receive()
                guard case .data(let chunk) = msg else {
                    continue
                }
                let out = demuxer.ingest(chunk)
                dataStreams[blockId]?.bytesConsumed = demuxer.bytesConsumed

                for apc in out.apcEvents {
                    if apc.type == "resize" {
                        // Trust control `block_owner_changed` over stale APC `resize.owner`.
                        continuation.yield(
                            .terminalMeta(
                                blockId: blockId,
                                streamId: streamId,
                                cols: apc.cols,
                                rows: apc.rows,
                                mode2004: nil,
                                altScreen: nil,
                                ownerClientId: nil,
                                exitCode: nil
                            )
                        )
                    } else if apc.type == "child_exited" {
                        continuation.yield(
                            .terminalMeta(
                                blockId: blockId,
                                streamId: streamId,
                                cols: nil,
                                rows: nil,
                                mode2004: nil,
                                altScreen: nil,
                                ownerClientId: nil,
                                exitCode: apc.exitCode
                            )
                        )
                    }
                }

                if !out.vtBytes.isEmpty {
                    continuation.yield(
                        .terminalData(blockId: blockId, streamId: streamId, payload: out.vtBytes)
                    )
                }
            }
        } catch {
            if !Task.isCancelled {
                continuation.yield(
                    .terminalError(
                        blockId: blockId,
                        streamId: streamId,
                        message: error.localizedDescription
                    )
                )
            }
        }
    }

    func unsubscribeTerminal(blockId: String, streamId: UInt8) async {
        guard let handle = dataStreams.removeValue(forKey: blockId) else {
            return
        }
        handle.task?.cancel()
        handle.socket?.cancel(with: .normalClosure, reason: nil)
    }

    func sendTerminalRawInput(blockId: String, data: String) async {
        guard let block = blocksByID[blockId] else {
            return
        }
        _ = try? await callRPC(
            method: "com.superlogical.terminal.input",
            payload: [
                "session_id": block.sessionId,
                "block_id": blockId,
                "args": ["parts": [["paste": data]]],
            ]
        )
    }

    func subscribeTranscript(blockId: String) async {}
    func unsubscribeTranscript(blockId: String) async {}
    func subscribeVoice() async {}
    func unsubscribeVoice() async {}

    // MARK: - RexTransport Methods

    func fetchHealth() async throws -> HealthResponse {
        let resp = try await callRPC(method: "server.version", payload: [:])
        let payload = resp["payload"] as? [String: Any] ?? [:]
        let version =
            payload["rex_version"] as? String
            ?? payload["version"] as? String
            ?? serverVersion
        serverVersion = version
        return HealthResponse(
            ok: true,
            protocolVersion: "rex.control.v1",
            version: version,
            mode: "live",
            rexConnected: true,
            rexApiRevision: 37,
            rexServerVersion: version,
            bosunAvailable: false,
            sttAvailable: false,
            hostName: baseURL.host ?? "rex-direct",
            uptimeMs: 0,
            now: RexTime.nowISO()
        )
    }

    func fetchState() async throws -> StateSnapshot {
        try await bootstrapState()
    }

    func fetchBlockDetail(blockId: String) async throws -> BlockDetailResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        let body =
            detailsByID[blockId]
            ?? DemoBlockDetailBody(
                process: ProcessInfoModel(
                    lastExit: nil,
                    home: nil,
                    child: nil,
                    foreground: nil,
                    ancestors: []
                ),
                oscHistory: [],
                ports: [],
                modes: TerminalModes(
                    bracketedPaste2004: block.mode2004,
                    altScreen: false,
                    applicationCursor: false,
                    focusEvents: false,
                    mouseTracking: false,
                    kittyKeyboard: false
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

    func updateBlockMeta(
        blockId: String,
        pinned: Bool?,
        muted: Bool?,
        unread: Bool?
    ) async throws -> MetaUpdateResponse {
        var all = loadLocalMeta()
        var current =
            all[blockId]
            ?? BlockMeta(pinned: false, muted: false, unread: false, unreadCount: 0)
        if let pinned { current.pinned = pinned }
        if let muted { current.muted = muted }
        if let unread {
            current.unread = unread
            if !unread { current.unreadCount = 0 }
        }
        all[blockId] = current
        saveLocalMeta(all)
        if var block = blocksByID[blockId] {
            block.meta = current
            blocksByID[blockId] = block
        }
        snapshotRevision += 1
        continuation.yield(
            .metaUpdated(revision: snapshotRevision, blockId: blockId, meta: current))
        return MetaUpdateResponse(ok: true, blockId: blockId, meta: current)
    }

    func fetchTranscript(blockId: String, limit: Int) async throws -> TranscriptResponse {
        TranscriptResponse(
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

    func fetchScreen(blockId: String, lines: Int, unwrap: Bool) async throws -> ScreenResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Unknown block.",
                retryable: false,
                draftPreview: nil
            )
        }
        let resp = try await callRPC(
            method: "com.superlogical.terminal.format",
            payload: [
                "session_id": block.sessionId,
                "block_id": blockId,
                "args": [
                    "format": "vt",
                    "lines": lines,
                    "unwrap": unwrap,
                ],
            ]
        )
        let p = resp["payload"] as? [String: Any] ?? [:]
        return ScreenResponse(
            ok: true,
            blockId: blockId,
            format: "vt",
            cols: p["cols"] as? Int ?? block.cols,
            rows: p["rows"] as? Int ?? block.rows,
            cursorX: p["cursor_x"] as? Int ?? 0,
            cursorY: p["cursor_y"] as? Int ?? 0,
            cursorVisible: p["cursor_visible"] as? Bool ?? true,
            mode2004: block.mode2004,
            altScreen: false,
            ownerClientId: block.ownerClientId,
            snapshotSeq: resp["seq"] as? Int ?? 0,
            content: p["content"] as? String ?? p["text"] as? String ?? ""
        )
    }

    func sendMessage(blockId: String, request sendReq: SendRequest) async throws -> SendResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        let modes = await fetchModesDirect(sessionId: block.sessionId, blockId: blockId)
        if sendReq.text.contains("\n") && !modes.bracketedPaste2004 && !sendReq.flattenNewlines
            && !sendReq.allowUnsafeNewlines
        {
            throw RexAPIError(
                statusCode: 409,
                code: "mode_2004_off",
                message: "Multi-line paste refused because DEC bracketed paste mode 2004 is OFF.",
                retryable: false,
                draftPreview: nil
            )
        }

        let payloadText =
            sendReq.flattenNewlines
            ? sendReq.text.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            : sendReq.text
        var parts: [[String: String]] = [["paste": payloadText]]
        if sendReq.submit {
            // Rex key name is strictly `enter` (never `return`).
            parts.append(["key": "enter"])
        }
        let started = Date()
        let resp = try await callRPC(
            method: "com.superlogical.terminal.input",
            payload: [
                "session_id": block.sessionId,
                "block_id": blockId,
                "args": ["parts": parts],
            ]
        )
        let p = resp["payload"] as? [String: Any] ?? [:]
        return SendResponse(
            ok: true,
            blockId: blockId,
            idempotencyKey: sendReq.idempotencyKey,
            status: "sent",
            bytesWritten: p["bytes_written"] as? Int ?? payloadText.utf8.count,
            mode2004: modes.bracketedPaste2004,
            draftCheckMs: max(1, Int(Date().timeIntervalSince(started) * 1000)),
            sentAt: RexTime.nowISO()
        )
    }

    func sendKey(blockId: String, key: NamedKey, idempotencyKey: String) async throws -> KeyResponse
    {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        let resp = try await callRPC(
            method: "com.superlogical.terminal.input",
            payload: [
                "session_id": block.sessionId,
                "block_id": blockId,
                "args": ["parts": [["key": key.rawValue]]],
            ]
        )
        let p = resp["payload"] as? [String: Any] ?? [:]
        return KeyResponse(
            ok: true,
            blockId: blockId,
            key: key.rawValue,
            bytesWritten: p["bytes_written"] as? Int ?? 1
        )
    }

    func answerPrompt(
        blockId: String,
        request: PromptAnswerRequest
    ) async throws -> PromptAnswerResponse {
        throw RexAPIError(
            statusCode: 409,
            code: "bridge_required",
            message:
                "Server-verified prompt answers require rex-bridge. Use guarded Terminal keys in Direct mode.",
            retryable: false,
            draftPreview: nil
        )
    }

    func ownBlock(
        blockId: String,
        take: Bool,
        cols: Int?,
        rows: Int?
    ) async throws -> OwnBlockResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        if take {
            _ = try await callRPC(
                method: "session.own_block",
                payload: [
                    "session_id": block.sessionId,
                    "block_id": blockId,
                    "mode": "take",
                ]
            )
            if let cols, let rows {
                _ = try? await resizeBlock(blockId: blockId, cols: cols, rows: rows)
            }
            return OwnBlockResponse(
                ok: true,
                blockId: blockId,
                owned: true,
                ownerClientId: clientID,
                cols: cols ?? block.cols,
                rows: rows ?? block.rows
            )
        } else {
            _ = try await callRPC(
                method: "session.disown_block",
                payload: [
                    "session_id": block.sessionId,
                    "block_id": blockId,
                ]
            )
            return OwnBlockResponse(
                ok: true,
                blockId: blockId,
                owned: false,
                ownerClientId: nil,
                cols: block.cols,
                rows: block.rows
            )
        }
    }

    func resizeBlock(blockId: String, cols: Int, rows: Int) async throws -> ResizeResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        _ = try await callRPC(
            method: "com.superlogical.terminal.resize",
            payload: [
                "session_id": block.sessionId,
                "block_id": blockId,
                "args": ["cols": cols, "rows": rows],
            ]
        )
        return ResizeResponse(ok: true, blockId: blockId, cols: cols, rows: rows)
    }

    func fetchDiff(blockId: String) async throws -> DiffResponse {
        // Rex Server has no git API in Direct mode.
        DiffResponse(ok: true, blockId: blockId, git: nil, truncated: false, files: [])
    }

    func focusOnMac(blockId: String) async throws -> FocusMacResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        _ = try await callRPC(
            method: "client.perform",
            payload: [
                "action": "session.select",
                "session_id": block.sessionId,
                "window_id": block.windowId,
                "block_id": blockId,
            ]
        )
        return FocusMacResponse(ok: true, blockId: blockId, clientId: clientID ?? "client:mac")
    }

    func fetchActions(query: String) async throws -> ActionsResponse {
        let allowlisted = Self.directActions
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered =
            q.isEmpty
            ? allowlisted
            : allowlisted.filter {
                $0.label.lowercased().contains(q) || $0.name.lowercased().contains(q)
            }
        return ActionsResponse(
            ok: true,
            clientId: clientID,
            clientLabel: baseURL.host,
            actions: filtered
        )
    }

    func performAction(
        name: String,
        sessionId: String?,
        windowId: String?,
        blockId: String?,
        confirmed: Bool
    ) async throws -> ActionPerformResponse {
        guard let item = Self.directActions.first(where: { $0.name == name }) else {
            throw RexAPIError(
                statusCode: 403,
                code: "verb_not_allowed",
                message: "Action '\(name)' is not in the allowlist.",
                retryable: false,
                draftPreview: nil
            )
        }
        if item.destructive && !confirmed {
            throw RexAPIError(
                statusCode: 409,
                code: "confirm_required",
                message: "Action '\(name)' requires explicit confirmation.",
                retryable: false,
                draftPreview: nil
            )
        }
        var payload: [String: Any] = ["action": name]
        if let sessionId { payload["session_id"] = sessionId }
        if let windowId { payload["window_id"] = windowId }
        if let blockId { payload["block_id"] = blockId }
        _ = try await callRPC(method: "client.perform", payload: payload)
        return ActionPerformResponse(ok: true, action: name, performedAt: RexTime.nowISO())
    }

    private func buildShellBlockSpec(cwd: String?, preset: AgentKind) -> [String: Any] {
        var spec: [String: Any] = ["flavor": "com.superlogical.terminal.shell"]
        var options: [String: Any] = [:]
        if let cleanCwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanCwd.isEmpty {
            options["cwd"] = cleanCwd
        }
        if preset != .shell {
            options["login"] = true
            options["initial_input"] = "\(preset.rawValue)\n"
        }
        if !options.isEmpty {
            spec["options"] = options
        }
        return spec
    }

    private func extractCreatedIds(
        from payload: [String: Any],
        fallbackSessionId: String = "",
        fallbackWindowId: String = ""
    ) -> WorkspaceCreateResponse {
        let initialWindows = payload["initial_windows"] as? [[String: Any]]
        let firstWindow = initialWindows?.first
        let sessionObj = payload["session"] as? [String: Any]
        let windowObj = payload["window"] as? [String: Any]
        let blockObj = payload["block"] as? [String: Any]
        let sessionId =
            (payload["session_id"] as? String)
            ?? (sessionObj?["session_id"] as? String)
            ?? fallbackSessionId
        let windowId =
            (payload["window_id"] as? String)
            ?? (windowObj?["window_id"] as? String)
            ?? (firstWindow?["window_id"] as? String)
            ?? fallbackWindowId
        let blockId =
            (payload["block_id"] as? String)
            ?? (blockObj?["block_id"] as? String)
            ?? (payload["block_ids"] as? [String])?.first
            ?? (firstWindow?["block_ids"] as? [String])?.first
            ?? (payload["created_block_ids"] as? [String])?.first
            ?? ""
        return WorkspaceCreateResponse(
            ok: true,
            sessionId: sessionId,
            windowId: windowId,
            blockId: blockId
        )
    }

    func createSession(label: String?, cwd: String?, preset: AgentKind) async throws
        -> WorkspaceCreateResponse
    {
        let blockSpec = buildShellBlockSpec(cwd: cwd, preset: preset)
        var payload: [String: Any] = [
            "initial_windows": [["layout": ["block": blockSpec]]]
        ]
        if let label, !label.isEmpty { payload["label"] = label }
        let resp = try await callRPC(method: "session.create", payload: payload)
        let p = resp["payload"] as? [String: Any] ?? [:]
        let created = extractCreatedIds(from: p)
        if !created.sessionId.isEmpty {
            _ = try? await callRPC(
                method: "session.attach",
                payload: ["session_id": created.sessionId]
            )
        }
        return created
    }

    func createWindow(
        sessionId: String,
        label: String?,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        let blockSpec = buildShellBlockSpec(cwd: cwd, preset: preset)
        var payload: [String: Any] = [
            "session_id": sessionId,
            "layout": ["block": blockSpec],
            "focus": false,
        ]
        if let label, !label.isEmpty { payload["window_label"] = label }
        let resp = try await callRPC(method: "session.new_window", payload: payload)
        let p = resp["payload"] as? [String: Any] ?? [:]
        return extractCreatedIds(from: p, fallbackSessionId: sessionId)
    }

    func splitBlock(
        blockId: String,
        direction: String,
        cwd: String?,
        preset: AgentKind
    ) async throws -> WorkspaceCreateResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        let inheritedCwd = cwd ?? (block.cwd.isEmpty ? nil : block.cwd)
        let blockSpec = buildShellBlockSpec(cwd: inheritedCwd, preset: preset)
        let wireDirection = direction == "right" ? "horizontal" : "vertical"
        let resp = try await callRPC(
            method: "session.new_split",
            payload: [
                "session_id": block.sessionId,
                "anchor_id": blockId,
                "direction": wireDirection,
                "side": "after",
                "layout": ["block": blockSpec],
                "focus": false,
            ]
        )
        let p = resp["payload"] as? [String: Any] ?? [:]
        return extractCreatedIds(
            from: p,
            fallbackSessionId: block.sessionId,
            fallbackWindowId: block.windowId
        )
    }

    func closeBlock(blockId: String, confirmed: Bool) async throws -> CloseBlockResponse {
        guard let block = blocksByID[blockId] else {
            throw RexAPIError(
                statusCode: 404,
                code: "not_found",
                message: "Block not found.",
                retryable: false,
                draftPreview: nil
            )
        }
        if (block.state == .working || block.state == .blocked) && !confirmed {
            throw RexAPIError(
                statusCode: 409,
                code: "confirm_required",
                message: "Pane is active; confirm before closing.",
                retryable: false,
                draftPreview: nil
            )
        }
        _ = try await callRPC(
            method: "block.close",
            payload: ["session_id": block.sessionId, "block_id": blockId]
        )
        return CloseBlockResponse(ok: true, blockId: blockId, emptySessionRemaining: false)
    }

    func search(query: String, scope: SearchScope, limit: Int) async throws -> SearchResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hits: [RosterSearchHit] = blocksByID.values.compactMap { block in
            guard !q.isEmpty else { return nil }
            if block.title.lowercased().contains(q) {
                return RosterSearchHit(
                    blockId: block.blockId,
                    sessionId: block.sessionId,
                    title: block.title,
                    sessionLabel: block.sessionLabel,
                    windowLabel: block.windowLabel,
                    agent: block.agent,
                    state: block.state,
                    branch: block.branch,
                    ports: block.ports,
                    matchField: "title",
                    snippet: block.title,
                    score: 1.0
                )
            }
            if block.sessionLabel.lowercased().contains(q) {
                return RosterSearchHit(
                    blockId: block.blockId,
                    sessionId: block.sessionId,
                    title: block.title,
                    sessionLabel: block.sessionLabel,
                    windowLabel: block.windowLabel,
                    agent: block.agent,
                    state: block.state,
                    branch: block.branch,
                    ports: block.ports,
                    matchField: "session",
                    snippet: "\(block.sessionLabel) › \(block.windowLabel)",
                    score: 0.8
                )
            }
            return nil
        }
        return SearchResponse(
            ok: true,
            query: query,
            scope: "roster",
            capped: false,
            elapsedMs: 1,
            rosterHits: Array(hits.prefix(limit)),
            transcriptHits: []
        )
    }

    // MARK: - Helpers

    private func emitUpsert(_ block: BlockSummary) {
        let all = PulseSorting.sortBlocks(Array(blocksByID.values))
        snapshotRevision += 1
        continuation.yield(
            .blockUpsert(
                revision: snapshotRevision,
                block: block,
                attentionCount: PulseSorting.computeAttentionCount(for: all),
                counts: PulseSorting.computeCounts(for: all)
            )
        )
    }

    private func loadLocalMeta() -> [String: BlockMeta] {
        guard let data = UserDefaults.standard.data(forKey: metaDefaultsKey),
            let decoded = try? JSONDecoder().decode([String: BlockMeta].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func saveLocalMeta(_ map: [String: BlockMeta]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: metaDefaultsKey)
        }
    }

    /// Extracts pane descriptors from Rex rev-37 `layers[]`, supporting both `layer.layout`
    /// recursive split trees (`{ rect, block_id }` leaves) and flat `blocks`/`panes` arrays.
    static func extractLayerPanes(
        layers: [[String: Any]],
        fallbackBlocks: [[String: Any]],
        blockCatalog: [String: [String: Any]]
    ) -> [(String, [String: Any])] {
        guard !layers.isEmpty else {
            return fallbackBlocks.map { ("tiled", $0) }
        }
        var results: [(String, [String: Any])] = []

        func walkLayout(_ node: [String: Any], kind: String) {
            if let bid = node["block_id"] as? String ?? node["id"] as? String,
                node["first"] == nil && node["second"] == nil && node["children"] == nil
            {
                var merged = blockCatalog[bid] ?? [:]
                for (k, v) in node {
                    merged[k] = v
                }
                results.append((kind, merged))
                return
            }
            if let first = node["first"] as? [String: Any] {
                walkLayout(first, kind: kind)
            }
            if let second = node["second"] as? [String: Any] {
                walkLayout(second, kind: kind)
            }
            if let children = node["children"] as? [[String: Any]] {
                for child in children {
                    walkLayout(child, kind: kind)
                }
            }
        }

        for layerObj in layers {
            let kind = layerObj["kind"] as? String ?? "tiled"
            if let layout = layerObj["layout"] as? [String: Any] {
                walkLayout(layout, kind: kind)
            } else if let items = layerObj["blocks"] as? [[String: Any]]
                ?? layerObj["panes"] as? [[String: Any]]
            {
                for item in items {
                    if let bid = item["block_id"] as? String ?? item["id"] as? String,
                        var merged = blockCatalog[bid]
                    {
                        for (k, v) in item {
                            merged[k] = v
                        }
                        results.append((kind, merged))
                    } else {
                        results.append((kind, item))
                    }
                }
            }
        }
        return results
    }

    private static func inferAgent(app: String, title: String) -> AgentKind {
        let hay = (app + " " + title).lowercased()
        if hay.contains("claude") { return .claude }
        if hay.contains("codex") { return .codex }
        if hay.contains("antigravity") || hay.contains("agy") { return .agy }
        return .shell
    }

    private static let directActions: [RexActionItem] = [
        RexActionItem(
            name: "session.select", category: "session", label: "Show session on Mac",
            description: "Focuses this pane in Rex.app on Mac.", requiresBlock: true,
            destructive: false
        ),
        RexActionItem(
            name: "pane.split.right", category: "pane", label: "Split pane right",
            description: "Opens a horizontal split next to this pane.", requiresBlock: true,
            destructive: false
        ),
        RexActionItem(
            name: "pane.split.down", category: "pane", label: "Split pane down",
            description: "Opens a vertical split below this pane.", requiresBlock: true,
            destructive: false
        ),
        RexActionItem(
            name: "pane.zoom.toggle", category: "pane", label: "Toggle pane zoom",
            description: "Expands or restores the pane on Mac.", requiresBlock: true,
            destructive: false
        ),
        RexActionItem(
            name: "pane.scroll.bottom", category: "pane", label: "Jump Mac pane to bottom",
            description: "Scrolls desktop terminal to the latest line.", requiresBlock: true,
            destructive: false
        ),
        RexActionItem(
            name: "pane.close", category: "pane", label: "Close pane",
            description: "Terminates the block (requires confirmation).", requiresBlock: true,
            destructive: true
        ),
    ]
}
