import Foundation
import Observation

/// Platform-neutral audio session seam owned by the host app across LiveKit `Room` instances.
/// iOS conforms `AudioSessionManager` (`AVAudioSession`); macOS defaults to
/// `NoOpVoiceAudioSessionController` because CoreAudio / LiveKit manage system audio directly.
@MainActor
public protocol VoiceAudioSessionControlling: AnyObject {
    var routeLabel: String { get }
    var routeIcon: String { get }
    var onReactivated: (() -> Void)? { get set }

    func acquireForVoice(activateHardware: Bool)
    func acquireForDictation()
    func release()
    func refreshRouteLabel()
}

/// Default no-op audio session controller suitable for macOS and headless tests.
@Observable
@MainActor
public final class NoOpVoiceAudioSessionController: VoiceAudioSessionControlling {
    public private(set) var routeLabel: String
    public private(set) var routeIcon: String
    public var onReactivated: (() -> Void)?

    public init(
        routeLabel: String = "System Audio",
        routeIcon: String = "speaker.wave.2.fill"
    ) {
        self.routeLabel = routeLabel
        self.routeIcon = routeIcon
    }

    public func acquireForVoice(activateHardware: Bool) {}

    public func acquireForDictation() {}

    public func release() {}

    public func refreshRouteLabel() {}
}
