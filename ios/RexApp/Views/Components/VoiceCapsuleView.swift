import SwiftUI
import UIKit

/// Persistent floating Voice Capsule.
/// - Tap = opens Voice Sheet UI ONLY (never auto-claims `bosun.active`).
/// - Long-press = instant Push-to-Talk (releases on lift).
struct VoiceCapsuleView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let voice: VoiceCoordinator
    let onTap: () -> Void

    @State private var isPressingPTT = false
    @State private var breatheLow = false

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                if voice.isConnected && !reduceMotion {
                    Circle()
                        .stroke(ringColor.opacity(0.35), lineWidth: 2)
                        .frame(
                            width: 24 + CGFloat(voice.amplitude) * 14,
                            height: 24 + CGFloat(voice.amplitude) * 14
                        )
                        .animation(.easeOut(duration: 0.09), value: voice.amplitude)
                }

                Circle()
                    .fill(ringColor.opacity(voice.visualState == .off ? 0.14 : 0.22))
                    .frame(width: 26, height: 26)

                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(voice.visualState == .off ? theme.textDim : ringColor)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 0) {
                Text(labelText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                if voice.isConnected {
                    WaveformMiniBars(amplitude: voice.amplitude, color: ringColor)
                        .frame(width: 44, height: 8)
                } else {
                    Text(voice.placeState.mode.label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.textDim)
                }
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(height: 46)
        .background(theme.bgElevated.opacity(0.96), in: Capsule())
        .overlay(
            Capsule()
                .stroke(
                    ringColor,
                    lineWidth: voice.visualState == .off ? 1 : (voice.visualState == .ptt ? 2 : 1.5)
                )
                .opacity(
                    voice.visualState == .starting && !reduceMotion && breatheLow ? 0.35 : 1.0
                )
        )
        .shadow(color: .black.opacity(theme.isLight ? 0.16 : 0.45), radius: 12, y: 4)
        .scaleEffect(isPressingPTT ? 1.04 : 1.0)
        .animation(.easeOut(duration: RexMetrics.durFast), value: isPressingPTT)
        .contentShape(Capsule())
        .onTapGesture {
            onTap()
        }
        .onLongPressGesture(minimumDuration: 0.28, maximumDistance: 40) {
            // Completed hold threshold handled by `onPressingChanged`.
        } onPressingChanged: { pressing in
            if pressing {
                // Delay activating PTT briefly so quick taps only open Voice Sheet.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(260))
                    if isPressingPTT {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        voice.beginPTT()
                    }
                }
                isPressingPTT = true
            } else {
                isPressingPTT = false
                if voice.pttActive {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    voice.endPTT()
                }
            }
        }
        .onChange(of: voice.visualState) { _, next in
            if next == .starting && !reduceMotion {
                withAnimation(
                    .easeInOut(duration: RexMetrics.durBreathe / 2).repeatForever(
                        autoreverses: true)
                ) {
                    breatheLow = true
                }
            } else {
                breatheLow = false
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Bosun voice, \(labelText). Tap to open voice sheet, hold to talk.")
        .accessibilityAddTraits(.isButton)
    }

    private var ringColor: Color {
        switch voice.visualState {
        case .off: theme.borderStrong
        case .starting: theme.statusWorking
        case .listening: theme.statusDone
        case .speaking: theme.statusWorking
        case .ptt: theme.accent
        case .error: theme.statusError
        }
    }

    private var iconName: String {
        switch voice.visualState {
        case .off: "waveform"
        case .starting: "antenna.radiowaves.left.and.right"
        case .listening: voice.userMuted ? "mic.slash.fill" : "mic.fill"
        case .speaking: "speaker.wave.2.fill"
        case .ptt: "mic.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var labelText: String {
        switch voice.visualState {
        case .off: "Voice"
        case .starting: "Joining…"
        case .listening: voice.userMuted ? "Muted" : "Live"
        case .speaking: "Bosun"
        case .ptt: "Talking"
        case .error: "Error"
        }
    }
}

struct WaveformMiniBars: View {
    let amplitude: Double
    let color: Color

    private let weights: [Double] = [0.45, 0.85, 1.0, 0.72, 0.92, 0.55]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<weights.count, id: \.self) { i in
                let h = max(2.0, min(8.0, 2.0 + amplitude * 6.5 * weights[i]))
                Capsule()
                    .fill(color)
                    .frame(width: 3, height: h)
            }
        }
        .animation(.easeOut(duration: 0.09), value: amplitude)
    }
}

/// Compact header-docked Voice trigger shown when a floating bottom `DockedPromptCard` is active
/// so voice stays 1 tap / long-press PTT away without colliding with prompt options or quick keys.
struct CompactVoiceHeaderButton: View {
    @Environment(\.rexTheme) private var theme

    let voice: VoiceCoordinator
    let onTap: () -> Void

    @State private var isPressingPTT = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(voice.visualState == .off ? theme.text : ringColor)
            Text(voice.isConnected ? activeLabel : "Voice")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textStrong)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(theme.bgElevated, in: Capsule())
        .overlay(
            Capsule()
                .stroke(
                    ringColor,
                    lineWidth: voice.visualState == .off ? 1 : 1.5
                )
        )
        .frame(minHeight: RexMetrics.touchTargetMin)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
        .onLongPressGesture(minimumDuration: 0.28, maximumDistance: 40) {
        } onPressingChanged: { pressing in
            if pressing {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(260))
                    if isPressingPTT {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        voice.beginPTT()
                    }
                }
                isPressingPTT = true
            } else {
                isPressingPTT = false
                if voice.pttActive {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    voice.endPTT()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Bosun voice. Tap to open voice sheet, hold to talk.")
        .accessibilityAddTraits(.isButton)
    }

    private var ringColor: Color {
        switch voice.visualState {
        case .off: theme.borderStrong
        case .starting: theme.statusWorking
        case .listening: theme.statusDone
        case .speaking: theme.statusWorking
        case .ptt: theme.accent
        case .error: theme.statusError
        }
    }

    private var iconName: String {
        switch voice.visualState {
        case .off: "waveform"
        case .starting: "antenna.radiowaves.left.and.right"
        case .listening: voice.userMuted ? "mic.slash.fill" : "mic.fill"
        case .speaking: "speaker.wave.2.fill"
        case .ptt: "mic.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var activeLabel: String {
        switch voice.visualState {
        case .starting: "Joining"
        case .listening: voice.userMuted ? "Muted" : "Live"
        case .speaking: "Bosun"
        case .ptt: "Talking"
        case .error: "Error"
        case .off: "Voice"
        }
    }
}
