import Foundation
import RexCore

#if canImport(LiveKit)
    import LiveKit
#endif

/// Full-duplex Bosun LiveKit v2 engine wrapping `livekit/client-sdk-swift` 2.20.1 behind
/// `#if canImport(LiveKit)` so arbitration logic and RPC state machine stay clean & testable.
/// Follows `BosunPad/CallController.swift` verbatim:
/// - Default identity `"ipad-app"`, kind `"ipad"` (strictly inside Bosun allowlist)
/// - Single app-owned `AudioSessionManager` across `Room` instances
/// - `bosun.active` / `bosun.epoch` / `bosun.call` participant attribute arbitration
/// - Inactive device stays subscribed to `voice` at `volume = 0` with `mic` muted (`DTX=true`)
/// - RPC `claim`: `"join"` on connect/reconnect, `"tap"` ONLY on explicit user button press!
/// - Barge-in cuts local speaker volume only (never sends Esc to the agent).
@MainActor
public final class BosunLiveKitEngine: NSObject {
    public static var sdkLinked: Bool {
        #if canImport(LiveKit)
            return true
        #else
            return false
        #endif
    }

    public enum Phase: Equatable, Sendable {
        case off
        case connecting
        case connected
        case reconnecting
        case error(String)
    }

    public struct StateSnapshot: Equatable, Sendable {
        public var phase: Phase = .off
        public var helperPresent = false
        public var activeIdentity = ""
        public var epoch = ""
        public var callState = ""
        public var userMuted = false
        public var speakerMutedForBargeIn = false
        public var amplitude: Double = 0
        public var lastClaimReply = ""
        public var reconnectAttempt = 0

        public init(
            phase: Phase = .off,
            helperPresent: Bool = false,
            activeIdentity: String = "",
            epoch: String = "",
            callState: String = "",
            userMuted: Bool = false,
            speakerMutedForBargeIn: Bool = false,
            amplitude: Double = 0,
            lastClaimReply: String = "",
            reconnectAttempt: Int = 0
        ) {
            self.phase = phase
            self.helperPresent = helperPresent
            self.activeIdentity = activeIdentity
            self.epoch = epoch
            self.callState = callState
            self.userMuted = userMuted
            self.speakerMutedForBargeIn = speakerMutedForBargeIn
            self.amplitude = amplitude
            self.lastClaimReply = lastClaimReply
            self.reconnectAttempt = reconnectAttempt
        }
    }

    public var onStateChange: ((StateSnapshot) -> Void)?

    private let audioManager: any VoiceAudioSessionControlling
    private let helperIdentityName = "bosun-voice"
    public private(set) var deviceIdentity = "ipad-app"
    public private(set) var state = StateSnapshot()

    private var userStopped = true
    private var lastCredentials: VoiceTokenResponse?
    private var retryTask: Task<Void, Never>?
    private var reconcileTask: Task<Void, Never>?
    private var backoffSec: Double = 0.5
    private var mediaFlowObserved = false

    #if canImport(LiveKit)
        private var room: Room?
        private var voiceTrack: RemoteAudioTrack?
        private var applyTask: Task<Void, Never>?
    #endif

    public init(audioManager: any VoiceAudioSessionControlling) {
        self.audioManager = audioManager
        super.init()
    }

    public func connect(credentials: VoiceTokenResponse, claimOnJoin: Bool) async {
        userStopped = false
        deviceIdentity = credentials.identity
        lastCredentials = credentials
        retryTask?.cancel()
        state.phase = .connecting
        state.speakerMutedForBargeIn = false
        mediaFlowObserved = false
        publishState()

        audioManager.acquireForVoice(activateHardware: true)

        #if canImport(LiveKit)
            await teardownRoomOnly()

            let room = Room(delegate: self)
            self.room = room

            let roomOptions = RoomOptions(
                adaptiveStream: false,
                dynacast: false,
                reportRemoteTrackStatistics: true
            )
            let connectOptions = ConnectOptions(autoSubscribe: true, reconnectAttempts: 10)

            do {
                try await room.connect(
                    url: credentials.url,
                    token: credentials.token,
                    connectOptions: connectOptions,
                    roomOptions: roomOptions
                )
            } catch {
                guard !userStopped else { return }
                if (error as? LiveKitError)?.type == .duplicateIdentity {
                    state.phase = .error(
                        "Identity '\(deviceIdentity)' is active on another device. Override in Settings (e.g. test-ios-rex)."
                    )
                    userStopped = true
                    audioManager.release()
                    publishState()
                    return
                }
                state.phase = .error("LiveKit connect failed: \(error.localizedDescription)")
                publishState()
                scheduleRetry()
                return
            }

            guard self.room === room, !userStopped else {
                await room.disconnect()
                return
            }

            state.phase = .connected
            publishState()

            await publishMutedMic(on: room)
            readHelper(in: room)
            startHelperReconcileLoop()

            if claimOnJoin {
                await sendClaim(reason: "tap")
            } else {
                await sendClaim(reason: "join")
            }
        #else
            state.phase = .error(
                "LiveKit Swift SDK not linked in this build. HTTP/SSE Bosun signaling & Demo voice remain available."
            )
            publishState()
        #endif
    }

    public func disconnect() async {
        userStopped = true
        retryTask?.cancel()
        retryTask = nil
        reconcileTask?.cancel()
        reconcileTask = nil
        backoffSec = 0.5
        mediaFlowObserved = false

        #if canImport(LiveKit)
            await teardownRoomOnly()
        #endif

        audioManager.release()
        state = StateSnapshot(phase: .off)
        publishState()
    }

    /// Explicit user tap: send `claim` (`reason: "tap"`) and wake if helper is asleep.
    public func claimExplicitly() async {
        state.speakerMutedForBargeIn = false
        if state.callState == "asleep" {
            await sendWake()
        }
        await sendClaim(reason: "tap")
    }

    public func setUserMuted(_ muted: Bool) async {
        state.userMuted = muted
        publishState()
        #if canImport(LiveKit)
            scheduleApplyActive()
        #endif
    }

    /// Barge-in cuts inbound speaker playback ONLY — never interrupts the coding agent.
    public func triggerBargeInSpeakerMute() {
        state.speakerMutedForBargeIn = true
        #if canImport(LiveKit)
            voiceTrack?.volume = 0
        #endif
        publishState()
    }

    public func releaseBargeInSpeakerMute() {
        state.speakerMutedForBargeIn = false
        #if canImport(LiveKit)
            scheduleApplyActive()
        #endif
        publishState()
    }

    /// Resets reconnect backoff ONLY when real media flows (invariant #10).
    public func noteMediaFlow(level: Double) {
        if level > 0.01 && !mediaFlowObserved {
            mediaFlowObserved = true
            backoffSec = 0.5
            state.reconnectAttempt = 0
        }
        state.amplitude = min(1.0, max(0.0, level))
        publishState()
    }

    private func sendClaim(reason: String) async {
        #if canImport(LiveKit)
            let reply = await performHelperRPC(
                method: "claim",
                payload: #"{"reason":"\#(reason)"}"#
            )
            state.lastClaimReply = "\(reason): \(reply ?? "skipped")"
            publishState()
        #else
            state.lastClaimReply = "\(reason): sdk-not-linked"
            publishState()
        #endif
    }

    private func sendWake() async {
        #if canImport(LiveKit)
            _ = await performHelperRPC(method: "wake", payload: "{}")
        #endif
    }

    private func scheduleRetry() {
        guard !userStopped, let creds = lastCredentials else {
            return
        }
        state.reconnectAttempt += 1
        let delay = backoffSec
        backoffSec = min(10.0, backoffSec * 2.0)
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !self.userStopped else { return }
            // Never send `"tap"` on automatic reconnect — strictly `"join"`.
            await self.connect(credentials: creds, claimOnJoin: false)
        }
    }

    private func publishState() {
        onStateChange?(state)
    }

    #if canImport(LiveKit)
        private var helperIdentity: Participant.Identity {
            Participant.Identity(from: helperIdentityName)
        }

        private var micPublication: LocalTrackPublication? {
            room?.localParticipant.trackPublications.values
                .compactMap { $0 as? LocalTrackPublication }
                .first { $0.name == "mic" }
        }

        private func teardownRoomOnly() async {
            if let existing = room {
                room = nil
                voiceTrack = nil
                await existing.disconnect()
            }
        }

        private func publishMutedMic(on room: Room) async {
            let capture = AudioCaptureOptions(
                echoCancellation: true,
                autoGainControl: true,
                noiseSuppression: true,
                highpassFilter: true
            )
            let track = await LocalAudioTrack.createTrack(name: "mic", options: capture)
            let publishOptions = AudioPublishOptions(name: "mic", dtx: true)
            do {
                _ = try await room.localParticipant.publish(
                    audioTrack: track,
                    options: publishOptions
                )
            } catch {
                state.phase = .error("Mic publish failed: \(error.localizedDescription)")
                publishState()
            }
            scheduleApplyActive()
        }

        private func scheduleApplyActive() {
            let prev = applyTask
            applyTask = Task { @MainActor [weak self] in
                await prev?.value
                await self?.applyActiveNow()
            }
        }

        private func applyActiveNow() async {
            let isHere = state.activeIdentity == deviceIdentity
            let micLive = isHere && !state.userMuted

            if let pub = micPublication {
                if micLive, pub.isMuted {
                    try? await pub.unmute()
                } else if !micLive, !pub.isMuted {
                    try? await pub.mute()
                }
            }
            let speakerOn = isHere && !state.speakerMutedForBargeIn
            voiceTrack?.volume = speakerOn ? 1 : 0
        }

        private func readHelper(in room: Room) {
            guard let helper = room.remoteParticipants[helperIdentity] else {
                state.helperPresent = false
                state.activeIdentity = ""
                state.callState = ""
                state.epoch = ""
                publishState()
                scheduleApplyActive()
                return
            }
            state.helperPresent = true
            updateAttributes(helper.attributes)
            if let track = helper.audioTracks.compactMap({ $0.track as? RemoteAudioTrack }).first {
                voiceTrack = track
                scheduleApplyActive()
            }
        }

        private func updateAttributes(_ attrs: [String: String]) {
            state.activeIdentity = attrs["bosun.active"] ?? ""
            state.epoch = attrs["bosun.epoch"] ?? ""
            state.callState = attrs["bosun.call"] ?? ""
            publishState()
            scheduleApplyActive()
        }

        private func performHelperRPC(method: String, payload: String) async -> String? {
            guard let room, room.connectionState == .connected,
                room.remoteParticipants[helperIdentity] != nil
            else {
                return nil
            }
            return try? await room.localParticipant.performRpc(
                destinationIdentity: helperIdentity,
                method: method,
                payload: payload,
                responseTimeout: 5
            )
        }

        private func startHelperReconcileLoop() {
            reconcileTask?.cancel()
            reconcileTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, let room = self.room, !self.userStopped else { return }
                    if self.state.helperPresent
                        && room.remoteParticipants[self.helperIdentity] == nil
                    {
                        self.readHelper(in: room)
                    } else if let helper = room.remoteParticipants[self.helperIdentity] {
                        let lvl = max(
                            Double(helper.audioLevel),
                            Double(room.localParticipant.audioLevel)
                        )
                        if lvl > 0.005 || self.state.amplitude > 0 {
                            self.noteMediaFlow(level: lvl)
                        }
                    }
                }
            }
        }
    #endif
}

#if canImport(LiveKit)
    extension BosunLiveKitEngine: RoomDelegate {
        public nonisolated func roomIsReconnecting(_ room: Room) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room else { return }
                self.state.phase = .reconnecting
                self.publishState()
            }
        }

        public nonisolated func roomDidReconnect(_ room: Room) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room else { return }
                self.state.phase = .connected
                self.publishState()
                self.readHelper(in: room)
                await self.sendClaim(reason: "join")
            }
        }

        public nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room else { return }
                self.room = nil
                self.voiceTrack = nil
                self.state.helperPresent = false
                guard !self.userStopped else { return }
                if error?.type == .duplicateIdentity {
                    self.userStopped = true
                    self.audioManager.release()
                    self.state.phase = .error(
                        "Duplicate LiveKit identity '\(self.deviceIdentity)'.")
                    self.publishState()
                    return
                }
                self.state.phase = .reconnecting
                self.publishState()
                self.scheduleRetry()
            }
        }

        public nonisolated func room(
            _ room: Room, participantDidConnect participant: RemoteParticipant
        ) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room, participant.identity == self.helperIdentity
                else {
                    return
                }
                self.readHelper(in: room)
                await self.sendClaim(reason: "join")
            }
        }

        public nonisolated func room(
            _ room: Room,
            participantDidDisconnect participant: RemoteParticipant
        ) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room, participant.identity == self.helperIdentity
                else {
                    return
                }
                self.readHelper(in: room)
            }
        }

        public nonisolated func room(
            _ room: Room,
            participant: Participant,
            didUpdateAttributes attributes: [String: String]
        ) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room, participant.identity == self.helperIdentity
                else {
                    return
                }
                self.updateAttributes(participant.attributes)
            }
        }

        public nonisolated func room(
            _ room: Room,
            participant: RemoteParticipant,
            didSubscribeTrack publication: RemoteTrackPublication
        ) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room else { return }
                guard participant.identity == self.helperIdentity else {
                    try? await publication.set(subscribed: false)
                    return
                }
                if let track = publication.track as? RemoteAudioTrack {
                    self.voiceTrack = track
                    self.scheduleApplyActive()
                }
            }
        }

        public nonisolated func room(
            _ room: Room,
            participant: LocalParticipant,
            didPublishTrack publication: LocalTrackPublication
        ) {
            Task { @MainActor [weak self] in
                guard let self, self.room === room, publication.name == "mic" else { return }
                self.scheduleApplyActive()
            }
        }
    }
#endif
