import AVFoundation
import Foundation
import Observation
import Speech

/// Mode A voice helper: on-device hold-to-dictate (`SFSpeechRecognizer`) that inserts
/// transcribed text **unsent** into the composer draft, plus `AVSpeechSynthesizer` TTS
/// for "Read Last Turn Aloud". Starts nothing on launch.
@Observable
@MainActor
final class DictationManager: NSObject {
    private(set) var isDictating = false
    private(set) var partialText = ""
    private(set) var isSpeaking = false
    private(set) var errorMessage: String?

    private let audioManager: any VoiceAudioSessionControlling
    private let synthesizer = AVSpeechSynthesizer()
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var onTextUpdate: ((String, Bool) -> Void)?
    private var demoTask: Task<Void, Never>?

    init(audioManager: any VoiceAudioSessionControlling) {
        self.audioManager = audioManager
        super.init()
        self.synthesizer.delegate = self
    }

    func startDictation(isDemoMode: Bool, onUpdate: @escaping (String, Bool) -> Void) {
        guard !isDictating else {
            return
        }
        errorMessage = nil
        partialText = ""
        onTextUpdate = onUpdate

        if isDemoMode {
            isDictating = true
            demoTask = Task { @MainActor [weak self] in
                let steps = [
                    "Run",
                    "Run the",
                    "Run the unit tests",
                    "Run the unit tests and summarize failures",
                ]
                for step in steps {
                    try? await Task.sleep(for: .milliseconds(260))
                    guard let self, self.isDictating, !Task.isCancelled else { return }
                    self.partialText = step
                    self.onTextUpdate?(step, false)
                }
            }
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let auth = await Self.requestSpeechPermission()
            guard auth == .authorized else {
                self.errorMessage = "Speech recognition permission not granted."
                return
            }
            self.beginLiveRecognition()
        }
    }

    func stopDictation() {
        guard isDictating else {
            return
        }
        isDictating = false
        demoTask?.cancel()
        demoTask = nil

        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        let finalText = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalText.isEmpty {
            onTextUpdate?(finalText, true)
        }
        partialText = ""
        onTextUpdate = nil
    }

    func speakLastTurn(_ text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let cleaned =
            text
            .replacingOccurrences(of: "```", with: " ")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return
        }
        let utterance = AVSpeechUtterance(string: cleaned)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    private func beginLiveRecognition() {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            errorMessage = "On-device speech recognizer unavailable."
            return
        }

        audioManager.acquireForDictation()

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            errorMessage = "Mic capture failed: \(error.localizedDescription)"
            return
        }

        audioEngine = engine
        recognitionRequest = request
        isDictating = true

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errMsg = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let text {
                    self.partialText = text
                    self.onTextUpdate?(text, isFinal)
                }
                if errMsg != nil && self.isDictating {
                    self.errorMessage = errMsg
                    self.stopDictation()
                }
            }
        }
    }

    private static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }
}

extension DictationManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }
}
