import Foundation
import RexCore

/// Offline `TerminalBackend` backed by `demo-screens.json` from `RexFixturesBundle.bundle`.
///
/// Emits realistic `.epochBegan`, `.seed(.vt(...))`, `.role`, and `.fidelity` events with zero
/// sockets, and echoes typed keyboard input cleanly for interactive demo mode (`CockpitEnvironment.demo`).
public actor DemoTerminalBackend: TerminalBackend {
    private struct ActiveDemoSession {
        let blockId: String
        var intent: TerminalOwnershipIntent
        var grid: TerminalGrid
        var baseScreen: ScreenResponse
        var echoedOutput: Data
        let continuation: AsyncStream<TerminalSessionEvent>.Continuation
        var sessionToken: UUID?
    }

    private let explicitScreens: [String: ScreenResponse]?
    private let fallbackTransport: DemoOfflineTransport?
    private var sessions: [String: ActiveDemoSession] = [:]

    /// Initializes the demo terminal backend.
    ///
    /// - Parameter bundle: Optional bundle override containing `demo-screens.json`.
    ///   When `nil`, screens are loaded automatically from `RexFixturesBundle.bundle` via `DemoOfflineTransport`.
    public init(bundle: Bundle? = nil) {
        if let bundle, let loaded = Self.loadScreens(from: bundle) {
            self.explicitScreens = loaded
            self.fallbackTransport = nil
        } else if let bundle {
            self.explicitScreens = nil
            self.fallbackTransport = DemoOfflineTransport(bundle: bundle)
        } else {
            self.explicitScreens = nil
            self.fallbackTransport = DemoOfflineTransport()
        }
    }

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities
    ) async -> AsyncStream<TerminalSessionEvent> {
        if let existing = sessions.removeValue(forKey: blockId) {
            existing.continuation.finish()
        }

        let screen = await resolveScreen(blockId: blockId, sessionId: sessionId)
        let grid: TerminalGrid
        if intent != .watch, let initialCapacity, initialCapacity.cols > 0, initialCapacity.rows > 0
        {
            grid = initialCapacity
        } else {
            grid = TerminalGrid(
                cols: max(1, screen.cols),
                rows: max(1, screen.rows),
                cellWidthPx: 8,
                cellHeightPx: 16
            )
        }

        var continuation: AsyncStream<TerminalSessionEvent>.Continuation!
        let stream = AsyncStream<TerminalSessionEvent>(bufferingPolicy: .unbounded) { cont in
            continuation = cont
        }

        let session = ActiveDemoSession(
            blockId: blockId,
            intent: intent,
            grid: grid,
            baseScreen: screen,
            echoedOutput: Data(),
            continuation: continuation
        )
        sessions[blockId] = session

        emitSeed(for: session)
        continuation.yield(.role(intent == .watch ? .watching : .driver))
        continuation.yield(.fidelity(screen.altScreen ? .approximate(.altScreen) : .exact))

        return stream
    }

    public func closeSession(blockId: String) async {
        guard let session = sessions.removeValue(forKey: blockId) else { return }
        session.continuation.finish()
    }

    public func openSession(
        blockId: String,
        sessionId: String,
        intent: TerminalOwnershipIntent,
        initialCapacity: TerminalGrid?,
        capabilities: SurfaceCapabilities,
        sessionToken: UUID
    ) async -> AsyncStream<TerminalSessionEvent> {
        let stream = await openSession(
            blockId: blockId,
            sessionId: sessionId,
            intent: intent,
            initialCapacity: initialCapacity,
            capabilities: capabilities
        )
        sessions[blockId]?.sessionToken = sessionToken
        return stream
    }

    /// Closes only the session opened with `sessionToken` (see `TerminalBackend`).
    public func closeSession(blockId: String, sessionToken: UUID) async {
        guard let session = sessions[blockId], session.sessionToken == sessionToken else { return }
        await closeSession(blockId: blockId)
    }

    public func setIntent(_ intent: TerminalOwnershipIntent, for blockId: String) async {
        guard var session = sessions[blockId] else { return }
        session.intent = intent
        sessions[blockId] = session
        session.continuation.yield(.role(intent == .watch ? .watching : .driver))
    }

    public func updateCapacity(_ grid: TerminalGrid, for blockId: String) async {
        guard grid.cols > 0, grid.rows > 0, var session = sessions[blockId] else { return }
        guard session.intent != .watch, session.grid != grid else { return }
        session.grid = grid
        sessions[blockId] = session
        session.continuation.yield(.grid(grid))
    }

    public func sendInput(_ data: Data, to blockId: String) async {
        guard !data.isEmpty, var session = sessions[blockId] else { return }
        let echoed = Self.formatEcho(for: data)
        guard !echoed.isEmpty else { return }
        session.echoedOutput.append(echoed)
        sessions[blockId] = session
        session.continuation.yield(.output(echoed))
    }

    public func requestResync(for blockId: String) async {
        guard let session = sessions[blockId] else { return }
        emitSeed(for: session)
        session.continuation.yield(
            .fidelity(session.baseScreen.altScreen ? .approximate(.altScreen) : .exact)
        )
    }

    // MARK: - Helpers

    private func resolveScreen(blockId: String, sessionId: String) async -> ScreenResponse {
        if let screen = explicitScreens?[blockId] {
            return screen
        }
        if let transport = fallbackTransport,
            let screen = try? await transport.fetchScreen(
                blockId: blockId, lines: 2000, unwrap: true)
        {
            return screen
        }
        return ScreenResponse(
            ok: true,
            blockId: blockId,
            format: "vt",
            cols: 120,
            rows: 36,
            cursorX: 0,
            cursorY: 1,
            cursorVisible: true,
            mode2004: true,
            altScreen: false,
            ownerClientId: "client:demo",
            snapshotSeq: 1,
            content: "\u{1B}[36mdev@my-mac\u{1B}[0m \(sessionId) % "
        )
    }

    private func emitSeed(for session: ActiveDemoSession) {
        let screen = session.baseScreen
        var seed = Data()

        if screen.altScreen {
            seed.append(Data("\u{1B}[?1049h".utf8))
        }

        let normalizedContent = Self.normalizeLineEndings(screen.content)
        seed.append(Data(normalizedContent.utf8))

        if !session.echoedOutput.isEmpty {
            seed.append(session.echoedOutput)
        }

        if screen.mode2004 {
            seed.append(Data("\u{1B}[?2004h".utf8))
        }
        if !screen.cursorVisible {
            seed.append(Data("\u{1B}[?25l".utf8))
        }

        session.continuation.yield(.epochBegan(session.grid))
        session.continuation.yield(.seed(.vt(seed)))
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        // Fixtures store Unix `\n`; VT emulators require `\r\n` to return to column 0.
        var out = ""
        out.reserveCapacity(text.count + 32)
        var previousWasCR = false

        for scalar in text.unicodeScalars {
            if scalar == "\n" && !previousWasCR {
                out.append("\r\n")
            } else {
                out.unicodeScalars.append(scalar)
            }
            previousWasCR = (scalar == "\r")
        }

        return out
    }

    private static func formatEcho(for input: Data) -> Data {
        var out = Data()
        out.reserveCapacity(input.count + 4)

        for byte in input {
            switch byte {
            case 0x0D:  // CR / Enter
                out.append(contentsOf: [0x0D, 0x0A])
            case 0x7F, 0x08:  // DEL / BS
                out.append(contentsOf: [0x08, 0x20, 0x08])
            case 0x03:  // Ctrl-C
                out.append(contentsOf: Array("^C\r\n".utf8))
            case 0x04:  // Ctrl-D
                out.append(contentsOf: Array("^D\r\n".utf8))
            default:
                out.append(byte)
            }
        }

        return out
    }

    private static func loadScreens(from bundle: Bundle) -> [String: ScreenResponse]? {
        let fixturesURL = bundle.url(
            forResource: "demo-screens",
            withExtension: "json",
            subdirectory: "Fixtures"
        )
        let url = fixturesURL ?? bundle.url(forResource: "demo-screens", withExtension: "json")

        guard let url, let data = try? Data(contentsOf: url) else {
            return nil
        }

        return try? JSONDecoder().decode(DemoScreensFixture.self, from: data).byBlockId
    }
}
