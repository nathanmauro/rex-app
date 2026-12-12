import AVFoundation
import Foundation
import Observation

#if canImport(LiveKit)
    import LiveKit
#endif

/// Single app-owned `AVAudioSession` controller kept alive across LiveKit `Room` instances.
/// Never starts on app launch — activates only when the user explicitly initiates voice or PTT.
@Observable
@MainActor
final class AudioSessionManager: VoiceAudioSessionControlling {
    private let session = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private var observing = false

    private(set) var isConfigured = false
    private(set) var isActive = false
    private(set) var isReleased = true
    private(set) var routeLabel = "Speaker"
    private(set) var routeIcon = "speaker.wave.2.fill"
    private(set) var lastError: String?

    var onReactivated: (() -> Void)?

    /// Configures and activates the audio session for full-duplex voice (called ONLY on user tap).
    func acquireForVoice(activateHardware: Bool = true) {
        isReleased = false
        lastError = nil

        #if canImport(LiveKit)
            AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
            do {
                try AudioManager.shared.set(microphoneMuteMode: .inputMixer)
            } catch {
                lastError = "Mute mode setup failed: \(error.localizedDescription)"
            }
        #endif

        configureCategory()
        if activateHardware {
            activate()
        }
        installObserversIfNeeded()
        refreshRouteLabel()
    }

    /// Configures category for one-shot dictation (`SFSpeechRecognizer`).
    func acquireForDictation() {
        isReleased = false
        lastError = nil
        configureCategory()
        activate()
        installObserversIfNeeded()
        refreshRouteLabel()
    }

    /// Explicitly deactivates the session on Disconnect / Stop so iOS clears the orange mic dot.
    func release() {
        isReleased = true
        guard isActive else {
            return
        }
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            isActive = false
        } catch {
            lastError = "Audio deactivate failed: \(error.localizedDescription)"
        }
        refreshRouteLabel()
    }

    func refreshRouteLabel() {
        let outputs = session.currentRoute.outputs
        guard let first = outputs.first else {
            routeLabel = "Speaker"
            routeIcon = "speaker.wave.2.fill"
            return
        }
        switch first.portType {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            routeLabel = first.portName.isEmpty ? "Bluetooth" : first.portName
            routeIcon = "airpodspro"
        case .headphones, .headsetMic:
            routeLabel = first.portName.isEmpty ? "Headphones" : first.portName
            routeIcon = "headphones"
        case .builtInSpeaker:
            routeLabel = "Speaker"
            routeIcon = "speaker.wave.2.fill"
        case .builtInReceiver:
            routeLabel = "iPhone"
            routeIcon = "iphone"
        case .airPlay:
            routeLabel = first.portName.isEmpty ? "AirPlay" : first.portName
            routeIcon = "airplayaudio"
        default:
            routeLabel = first.portName.isEmpty ? "Audio" : first.portName
            routeIcon = "hifispeaker.fill"
        }
    }

    private func configureCategory() {
        do {
            let options: AVAudioSession.CategoryOptions = [
                .defaultToSpeaker,
                .allowBluetoothHFP,
                .allowBluetoothA2DP,
            ]
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
            isConfigured = true
        } catch {
            lastError = "Audio session configure failed: \(error.localizedDescription)"
        }
    }

    private func activate() {
        do {
            try session.setActive(true)
            isActive = true
        } catch {
            lastError = "Audio session activate failed: \(error.localizedDescription)"
        }
    }

    private func installObserversIfNeeded() {
        guard !observing else {
            return
        }
        observing = true
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: .main
            ) { [weak self] note in
                let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleInterruption(rawType: rawType)
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: session,
                queue: .main
            ) { [weak self] note in
                let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor [weak self] in
                    self?.handleRouteChange(rawReason: rawReason)
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleMediaReset()
                }
            }
        )
    }

    private func handleInterruption(rawType: UInt?) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        switch type {
        case .began:
            isActive = false
        case .ended:
            // Stay released if the user explicitly tapped Disconnect / Stop.
            guard !isReleased else {
                return
            }
            activate()
            refreshRouteLabel()
            onReactivated?()
        @unknown default:
            break
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        if reason == .categoryChange, !isReleased, session.mode != .voiceChat {
            configureCategory()
        }
        refreshRouteLabel()
    }

    private func handleMediaReset() {
        configureCategory()
        guard !isReleased else {
            return
        }
        activate()
        refreshRouteLabel()
        onReactivated?()
    }
}
