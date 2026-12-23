import Foundation
import Observation
import RexCore

public enum VoiceVisualState: Equatable, Sendable {
    case off
    case starting
    case listening
    case speaking
    case ptt
    case error
}

/// Top-level voice coordinator integrating `BosunRealtimeClient`, `BosunLiveKitEngine`,
/// `VoiceAudioSessionControlling`, and `DemoVoiceEngine`.
///
/// INVARIANT #10:
/// - Starts NOTHING on launch.
/// - Opening the Voice Sheet or handling `rexapp://voice` NEVER calls `claim()` or opens mic.
/// - Foreground / `scenePhase` transitions NEVER auto-claim `bosun.active`.
@Observable
@MainActor
public final class VoiceCoordinator {
    public let audioManager: any VoiceAudioSessionControlling
    private let liveKit: BosunLiveKitEngine

    public var placeState: VoicePlaceState = .initialOff
    public var captions: [VoiceCaptionSegment] = []
    public var warnings: [VoiceWarning] = []
    public var visualState: VoiceVisualState = .off
    public var amplitude: Double = 0
    public var userMuted = false
    public var speakerMutedBargeIn = false
    public var pttActive = false
    public var attachStatus: BosunAttachStatus?
    public var attachMessage: String?
    public var conflictCurrent: String?
    public var errorMessage: String?

    public var deviceId: String {
        didSet {
            UserDefaults.standard.set(deviceId, forKey: "dev.nathan.rex.voiceDeviceId")
        }
    }

    public var deviceKind: String {
        didSet {
            UserDefaults.standard.set(deviceKind, forKey: "dev.nathan.rex.voiceDeviceKind")
        }
    }

    public var preferPTT: Bool {
        didSet {
            UserDefaults.standard.set(preferPTT, forKey: "dev.nathan.rex.voicePreferPTT")
        }
    }

    public var liveKitSDKAvailable: Bool { BosunLiveKitEngine.sdkLinked }
    public var isConnected: Bool {
        visualState == .listening || visualState == .speaking || visualState == .ptt
            || visualState == .starting
    }

    private var realtimeClient: BosunRealtimeClient?
    private var sseTask: Task<Void, Never>?
    private var demoWaveTask: Task<Void, Never>?
    private var transportMode: TransportMode = .demo
    private var bridgeURLString = "http://127.0.0.1:7460"
    private var demoCounter = 10

    public init(
        audioManager: any VoiceAudioSessionControlling = NoOpVoiceAudioSessionController(),
        defaultDeviceId: String? = nil,
        defaultDeviceKind: String? = nil
    ) {
        #if os(macOS)
            let fallbackDevice = defaultDeviceId ?? "mac-app"
            let fallbackKind = defaultDeviceKind ?? "mac"
        #else
            let fallbackDevice = defaultDeviceId ?? "ipad-app"
            let fallbackKind = defaultDeviceKind ?? "ipad"
        #endif

        self.audioManager = audioManager
        let savedDevice = UserDefaults.standard.string(forKey: "dev.nathan.rex.voiceDeviceId")
        self.deviceId = (savedDevice?.isEmpty == false) ? savedDevice! : fallbackDevice
        let savedKind = UserDefaults.standard.string(forKey: "dev.nathan.rex.voiceDeviceKind")
        self.deviceKind = (savedKind?.isEmpty == false) ? savedKind! : fallbackKind
        self.preferPTT = UserDefaults.standard.bool(forKey: "dev.nathan.rex.voicePreferPTT")

        self.liveKit = BosunLiveKitEngine(audioManager: audioManager)

        self.liveKit.onStateChange = { [weak self] lkState in
            self?.syncFromLiveKit(lkState)
        }
    }

    /// Updates endpoint configuration without starting audio or claiming `bosun.active`.
    public func configure(mode: TransportMode, bridgeURL: String) {
        transportMode = mode
        bridgeURLString = bridgeURL
        realtimeClient = mode == .bridge ? BosunRealtimeClient(baseURLString: bridgeURL) : nil
    }

    public func applyPlaceUpdate(_ next: VoicePlaceState) {
        placeState = next
        if let err = next.error, !err.isEmpty {
            errorMessage = err
        }
    }

    public func appendCaption(_ segment: VoiceCaptionSegment) {
        if let idx = captions.firstIndex(where: { $0.id == segment.id }) {
            captions[idx] = segment
        } else {
            captions.append(segment)
            if captions.count > 120 {
                captions.removeFirst(captions.count - 120)
            }
        }
    }

    public func appendWarning(_ warning: VoiceWarning) {
        warnings.append(warning)
        if warnings.count > 12 {
            warnings.removeFirst(warnings.count - 12)
        }
    }

    public func dismissWarning(_ id: String) {
        warnings.removeAll { $0.id == id }
    }

    /// Explicit user tap: `"Talk here"`.
    public func talkHere() async {
        errorMessage = nil
        speakerMutedBargeIn = false

        if transportMode == .demo {
            startDemoVoice(asPTT: false)
            return
        }

        guard let client = realtimeClient else {
            errorMessage = "Full-duplex Bosun voice requires Bridge mode."
            visualState = .error
            return
        }

        guard BosunRealtimeClient.isValidDeviceID(deviceId) else {
            errorMessage =
                "Device ID '\(deviceId)' must match Bosun allowlist (e.g. ipad-app or test-ios-rex)."
            visualState = .error
            return
        }

        visualState = .starting
        placeState.place = .starting
        startSSEIfNeeded(client: client)

        do {
            let claimResp = try await client.claim()
            placeState.place = claimResp.place
            let token = try await client.fetchToken(device: deviceId, kind: deviceKind)
            if token.demo == true {
                startDemoVoice(asPTT: false)
                return
            }
            await liveKit.connect(credentials: token, claimOnJoin: true)
        } catch {
            errorMessage = error.localizedDescription
            visualState = .error
        }
    }

    /// Long-press capsule or hold PTT button.
    public func beginPTT() {
        guard !pttActive else { return }
        pttActive = true
        speakerMutedBargeIn = false
        errorMessage = nil

        if transportMode == .demo {
            startDemoVoice(asPTT: true)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.isConnected {
                await self.talkHere()
            } else {
                await self.liveKit.setUserMuted(false)
                await self.liveKit.claimExplicitly()
            }
            if self.pttActive && self.visualState != .error {
                self.visualState = .ptt
            }
        }
    }

    public func endPTT() {
        guard pttActive else { return }
        pttActive = false

        if transportMode == .demo {
            demoCounter += 1
            appendCaption(
                VoiceCaptionSegment(
                    id: "seg:ptt-\(demoCounter)",
                    role: "user",
                    text: "Summarize the two blocked panes and check git diff status.",
                    closed: true,
                    at: RexTime.nowISO(),
                    blockId: placeState.attachedBlockId
                )
            )
            visualState = .speaking
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                guard let self, self.visualState == .speaking else { return }
                self.demoCounter += 1
                self.appendCaption(
                    VoiceCaptionSegment(
                        id: "seg:ptt-\(self.demoCounter)",
                        role: "assistant",
                        text:
                            "Bridge WS needs approval for bun test (+142 / -28), and LiveKit Handover wants your pick on the 2-second rejoin timer.",
                        closed: true,
                        at: RexTime.nowISO(),
                        blockId: self.placeState.attachedBlockId
                    )
                )
                self.visualState = .listening
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.liveKit.setUserMuted(true)
            self.userMuted = true
            if self.visualState == .ptt {
                self.visualState = .listening
            }
        }
    }

    public func toggleMute() async {
        userMuted.toggle()
        if transportMode == .demo {
            amplitude = userMuted ? 0 : 0.25
            return
        }
        await liveKit.setUserMuted(userMuted)
    }

    /// Barge-in cuts speaker playback ONLY; never sends Esc to the coding agent.
    public func bargeIn() {
        speakerMutedBargeIn.toggle()
        if transportMode == .demo {
            if speakerMutedBargeIn && visualState == .speaking {
                visualState = .listening
            }
            return
        }
        if speakerMutedBargeIn {
            liveKit.triggerBargeInSpeakerMute()
        } else {
            liveKit.releaseBargeInSpeakerMute()
        }
    }

    public func disconnect() async {
        pttActive = false
        userMuted = false
        speakerMutedBargeIn = false
        demoWaveTask?.cancel()
        demoWaveTask = nil
        sseTask?.cancel()
        sseTask = nil
        await liveKit.disconnect()
        placeState.place = .off
        placeState.call = .closed
        placeState.active = ""
        placeState.helper = false
        amplitude = 0
        visualState = .off
        errorMessage = nil
    }

    public func setMode(
        _ mode: VoiceMode,
        block: BlockSummary?,
        take: Bool = false
    ) async {
        attachMessage = nil
        conflictCurrent = nil

        if transportMode == .demo {
            placeState.mode = mode
            if mode == .session, let block {
                placeState.attachedBlockId = block.blockId
                placeState.attachedSessionId = block.sessionId
                attachStatus = .started
                attachMessage = "Attached to \(block.title) (Demo mode)."
            } else {
                placeState.attachedBlockId = nil
                placeState.attachedSessionId = nil
                attachStatus = .started
                attachMessage = "Operator mode: cross-session Bosun brain."
            }
            return
        }

        guard let client = realtimeClient else {
            placeState.mode = mode
            attachStatus = .failed
            attachMessage = "Session attach requires Bridge mode."
            return
        }

        do {
            let resp = try await client.attach(
                mode: mode,
                sessionId: block?.sessionId,
                blockId: block?.blockId,
                take: take,
                expect: conflictCurrent
            )
            attachStatus = resp.status
            attachMessage = resp.message
            conflictCurrent = resp.current
            placeState.mode = resp.mode
            placeState.attachedBlockId = resp.blockId
            placeState.attachedSessionId = resp.sessionId
        } catch {
            attachStatus = .failed
            attachMessage = error.localizedDescription
        }
    }

    /// Separate guarded action: sends Esc to stop the active agent (requires confirmation in UI).
    public func stopAgentGuarded(blockId: String?) async -> String {
        if transportMode == .demo {
            demoCounter += 1
            appendCaption(
                VoiceCaptionSegment(
                    id: "seg:sys-\(demoCounter)",
                    role: "system",
                    text: "Sent guarded Esc to stop active agent turn.",
                    closed: true,
                    at: RexTime.nowISO(),
                    blockId: blockId
                )
            )
            return "Sent guarded Esc (Demo)."
        }

        guard let client = realtimeClient else {
            return "Bridge unavailable."
        }
        do {
            let resp = try await client.stopAgent(blockId: blockId, confirmed: true)
            return resp.message ?? "Sent guarded Esc."
        } catch {
            return error.localizedDescription
        }
    }

    /// Safely handles app foregrounding without EVER auto-claiming `bosun.active`.
    public func refreshRouteOnForeground() {
        audioManager.refreshRouteLabel()
    }

    // MARK: - Demo Voice Engine

    private func startDemoVoice(asPTT: Bool) {
        placeState.place = .room
        placeState.call = .live
        placeState.audio = .phone
        placeState.helper = true
        placeState.active = deviceId
        visualState = asPTT ? .ptt : .listening

        demoWaveTask?.cancel()
        demoWaveTask = Task { @MainActor [weak self] in
            var phase: Double = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(90))
                guard let self else { return }
                if self.visualState == .off || self.visualState == .error {
                    self.amplitude = 0
                    return
                }
                if self.userMuted && !self.pttActive && self.visualState == .listening {
                    self.amplitude = 0.04
                    continue
                }
                phase += 0.42
                let wave = 0.35 + 0.30 * sin(phase) + 0.22 * sin(phase * 2.3)
                let scale: Double =
                    self.visualState == .ptt ? 1.0 : (self.visualState == .speaking ? 0.9 : 0.65)
                self.amplitude = min(1.0, max(0.08, wave * scale))
            }
        }
    }

    private func startSSEIfNeeded(client: BosunRealtimeClient) {
        guard sseTask == nil else { return }
        sseTask = Task { @MainActor [weak self] in
            for await event in client.eventStream() {
                guard let self else { return }
                switch event {
                case .place(let p):
                    self.applyPlaceUpdate(p)
                case .caption(let c):
                    self.appendCaption(c)
                case .warning(let w):
                    self.appendWarning(w)
                }
            }
            self?.sseTask = nil
        }
    }

    private func syncFromLiveKit(_ lk: BosunLiveKitEngine.StateSnapshot) {
        placeState.helper = lk.helperPresent
        placeState.active = lk.activeIdentity
        if let call = VoiceCallState(rawValue: lk.callState) {
            placeState.call = call
        }
        amplitude = lk.amplitude
        userMuted = lk.userMuted
        speakerMutedBargeIn = lk.speakerMutedForBargeIn

        switch lk.phase {
        case .off:
            visualState = .off
        case .connecting, .reconnecting:
            visualState = .starting
        case .connected:
            placeState.place = lk.helperPresent ? .room : placeState.place
            if pttActive {
                visualState = .ptt
            } else if lk.activeIdentity == deviceId {
                visualState = lk.amplitude > 0.35 && userMuted ? .speaking : .listening
            } else {
                visualState = .listening
            }
        case .error(let msg):
            errorMessage = msg
            visualState = .error
        }
    }
}
