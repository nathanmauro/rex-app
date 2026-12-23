import RexCore
import RexCoreUI
import RexVoice
import SwiftUI

/// Bottom-pinned Bosun LiveKit voice attach pill and popover.
///
/// INVARIANT #10:
/// - Starts strictly `.off` with zero network or microphone activity on launch.
/// - Opening the popover (or handling `rexapp://voice`) NEVER calls `talkHere()` or claims mic.
/// - Connection / claim happens ONLY on explicit user click inside the popover.
struct BosunVoicePillView: View {
    @Bindable var voice: VoiceCoordinator
    let selectedBlock: BlockSummary?
    let theme: RexTheme
    let isDemoMode: Bool
    @Binding var isPopoverPresented: Bool
    let onReturnFocusHome: () -> Void
    let onOpenBosunLens: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingStopAgent = false
    @State private var stopAgentFeedback: String?

    var body: some View {
        NonFocusingButton(
            help: "Bosun Voice — \(statusSubtitle)",
            action: {
                isPopoverPresented.toggle()
                if !isPopoverPresented {
                    confirmingStopAgent = false
                    onReturnFocusHome()
                }
            }
        ) { hovered in
            HStack(spacing: 9) {
                voiceRingIndicator

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(verbatim: "Bosun Voice")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(voice.isConnected ? theme.textStrong : theme.text)
                            .lineLimit(1)

                        if voice.placeState.mode == .session,
                            voice.placeState.attachedBlockId != nil
                        {
                            Text(verbatim: "Session")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(theme.statusDone)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(theme.statusDoneTint)
                                .clipShape(Capsule())
                        }
                    }

                    Text(verbatim: statusSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(
                            voice.visualState == .error ? theme.statusError : theme.textDim
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Image(
                    systemName: voice.userMuted && voice.isConnected
                        ? "mic.slash.fill" : "chevron.up.chevron.down"
                )
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(
                    voice.userMuted && voice.isConnected ? theme.statusWorking : theme.textDim
                )
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(hovered || isPopoverPresented ? theme.bgHover : theme.bgElevated)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        ringColor.opacity(voice.visualState == .off ? 0.55 : 0.85),
                        lineWidth: voice.visualState == .ptt ? 1.5 : 1
                    )
            }
        }
        // Anchor near the trailing chevron: a centred 288pt popover on a 210-262pt sidebar pill
        // overhung the window's left edge.
        .popover(
            isPresented: $isPopoverPresented,
            attachmentAnchor: .point(UnitPoint(x: 0.88, y: 0)),
            arrowEdge: .top
        ) {
            voicePopoverContent
        }
        .onChange(of: isPopoverPresented) { _, presented in
            if !presented {
                confirmingStopAgent = false
                onReturnFocusHome()
            }
        }
    }

    private var voiceRingIndicator: some View {
        ZStack {
            if voice.visualState == .listening || voice.visualState == .speaking {
                VoiceAmplitudeRing(voice: voice, color: ringColor, reduceMotion: reduceMotion)
            }

            Circle()
                .fill(ringColor.opacity(voice.visualState == .off ? 0.12 : 0.22))
                .frame(width: 22, height: 22)
                .overlay {
                    BreathingDotView(
                        color: .clear,
                        size: 22,
                        ringColor: ringColor,
                        ringWidth: voice.visualState == .ptt ? 2.0 : 1.5,
                        isBreathing: voice.visualState == .starting,
                        dimmedOpacity: 0.32
                    )
                    .frame(width: 22, height: 22)
                }

            Image(systemName: iconName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(voice.visualState == .off ? theme.textDim : ringColor)
        }
        .frame(width: 24, height: 24)
    }

    private var voicePopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                voiceRingIndicator

                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: "Bosun Voice")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textStrong)

                    Text(verbatim: "\(voice.deviceId) · \(isDemoMode ? "Demo" : "LiveKit")")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }

                Spacer()

                NonFocusingButton(
                    help: "Open Bosun lens tab",
                    action: {
                        isPopoverPresented = false
                        onOpenBosunLens()
                        onReturnFocusHome()
                    }
                ) { hovered in
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovered ? theme.textStrong : theme.textDim)
                        .frame(width: 24, height: 24)
                        .background(hovered ? theme.bgHover : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }

            // Explicit connect / disconnect (never triggered automatically).
            NonFocusingButton(
                action: {
                    Task { @MainActor in
                        if voice.isConnected {
                            await voice.disconnect()
                        } else {
                            await voice.talkHere()
                        }
                    }
                }
            ) { hovered in
                HStack(spacing: 6) {
                    Image(systemName: voice.isConnected ? "phone.down.fill" : "mic.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(verbatim: voice.isConnected ? "Disconnect" : "Talk here")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(
                    voice.isConnected ? theme.statusError : theme.primaryText
                )
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    voice.isConnected
                        ? theme.statusErrorTint.opacity(hovered ? 1.0 : 0.8)
                        : theme.primary.opacity(hovered ? 0.9 : 1.0)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    if voice.isConnected {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(theme.statusError.opacity(0.45), lineWidth: 1)
                    }
                }
            }

            // Mode switcher: Operator vs Attach to active session.
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "ROUTING")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textDim)

                HStack(spacing: 4) {
                    modeButton(
                        title: "Operator",
                        subtitle: "All sessions",
                        selected: voice.placeState.mode == .operator,
                        disabled: false
                    ) {
                        Task { @MainActor in
                            await voice.setMode(.operator, block: nil)
                        }
                    }

                    modeButton(
                        title: "Attach pane",
                        subtitle: selectedBlock?.title ?? "None selected",
                        selected: voice.placeState.mode == .session
                            && voice.placeState.attachedBlockId == selectedBlock?.blockId
                            && selectedBlock != nil,
                        disabled: selectedBlock == nil
                    ) {
                        guard let selectedBlock else {
                            return
                        }
                        Task { @MainActor in
                            await voice.setMode(.session, block: selectedBlock)
                        }
                    }
                }

                if voice.attachStatus == .runningElsewhere, let selectedBlock {
                    HStack(spacing: 6) {
                        Text(verbatim: "Active on \(voice.conflictCurrent ?? "another session")")
                            .font(.system(size: 10.5))
                            .foregroundStyle(theme.statusWorking)
                            .lineLimit(1)
                        Spacer()
                        NonFocusingButton(action: {
                            Task { @MainActor in
                                await voice.setMode(.session, block: selectedBlock, take: true)
                            }
                        }) { hovered in
                            Text(verbatim: "Take over")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(hovered ? theme.accentTint : .clear)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                    .padding(.top, 2)
                }
            }

            // Mic Mute + Hold-to-Talk (PTT).
            HStack(spacing: 6) {
                NonFocusingButton(
                    disabled: !voice.isConnected,
                    action: {
                        Task { @MainActor in
                            await voice.toggleMute()
                        }
                    }
                ) { hovered in
                    HStack(spacing: 5) {
                        Image(systemName: voice.userMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11))
                        Text(verbatim: voice.userMuted ? "Unmute" : "Mute")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(
                        voice.userMuted ? theme.statusWorking : theme.textStrong
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(hovered ? theme.bgHover : theme.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(theme.border, lineWidth: 1)
                    }
                    .opacity(voice.isConnected ? 1.0 : 0.45)
                }

                // Press-and-hold PTT trigger (explicit user gesture).
                Text(verbatim: voice.pttActive ? "Release to send" : "Hold PTT")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(voice.pttActive ? theme.primaryText : theme.textStrong)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(voice.pttActive ? theme.accent : theme.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                voice.pttActive ? theme.accent : theme.border,
                                lineWidth: 1
                            )
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if !voice.pttActive {
                                    voice.beginPTT()
                                }
                            }
                            .onEnded { _ in
                                if voice.pttActive {
                                    voice.endPTT()
                                }
                            }
                    )
            }

            // Error banner if present.
            if let error = voice.errorMessage, !error.isEmpty {
                Text(verbatim: error)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.statusError)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.statusErrorTint)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            // Latest live caption line.
            if let latest = voice.captions.last {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: latest.role.uppercased())
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                    Text(verbatim: latest.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(theme.text)
                        .lineLimit(3)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.bgInput)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(theme.border, lineWidth: 1)
                }
            }

            Rectangle()
                .fill(theme.border)
                .frame(height: 1)

            // Guarded `Stop Agent (Esc)` with fixed-height in-place confirm.
            ZStack {
                if confirmingStopAgent {
                    HStack(spacing: 6) {
                        NonFocusingButton(action: {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                confirmingStopAgent = false
                            }
                        }) { hovered in
                            Text(verbatim: "Cancel")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(theme.textStrong)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(hovered ? theme.bgHover : theme.bgElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(theme.borderStrong, lineWidth: 1)
                                }
                        }

                        NonFocusingButton(action: {
                            confirmingStopAgent = false
                            let targetId =
                                voice.placeState.attachedBlockId ?? selectedBlock?.blockId
                            Task { @MainActor in
                                stopAgentFeedback = await voice.stopAgentGuarded(blockId: targetId)
                                try? await Task.sleep(for: .seconds(2.2))
                                stopAgentFeedback = nil
                            }
                        }) { hovered in
                            Text(verbatim: "Confirm Esc")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(theme.isLight ? Color.white : Color(hex: 0x1A0B0B))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(theme.statusBlocked.opacity(hovered ? 0.9 : 1.0))
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .transition(.opacity)
                } else {
                    NonFocusingButton(
                        help: "Send guarded Esc to stop active coding agent turn",
                        action: {
                            withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                                confirmingStopAgent = true
                            }
                        }
                    ) { hovered in
                        HStack(spacing: 6) {
                            Image(systemName: "stop.circle")
                                .font(.system(size: 11.5))
                            Text(verbatim: stopAgentFeedback ?? "Stop Agent (Esc)")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(theme.statusBlocked)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            hovered
                                ? theme.statusBlockedTint : theme.statusBlockedTint.opacity(0.45)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(theme.statusBlocked.opacity(0.35), lineWidth: 1)
                        }
                    }
                    .transition(.opacity)
                }
            }
            .frame(height: 32)
            .animation(.easeOut(duration: RexMetrics.durFast), value: confirmingStopAgent)
        }
        .padding(14)
        .frame(width: 288)
        .background(theme.bgPanel)
    }

    private func modeButton(
        title: String,
        subtitle: String,
        selected: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        NonFocusingButton(disabled: disabled, action: action) { hovered in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? theme.textStrong : theme.text)
                    .lineLimit(1)
                Text(verbatim: subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? theme.accentTint : (hovered ? theme.bgHover : theme.bgElevated)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        selected ? theme.accent.opacity(0.65) : theme.border,
                        lineWidth: 1
                    )
            }
            .opacity(disabled ? 0.45 : 1.0)
        }
    }

    private var ringColor: Color {
        switch voice.visualState {
        case .off:
            return theme.borderStrong
        case .starting:
            return theme.statusWorking
        case .listening:
            return theme.statusDone
        case .speaking:
            return theme.statusWorking
        case .ptt:
            return theme.accent
        case .error:
            return theme.statusError
        }
    }

    private var iconName: String {
        switch voice.visualState {
        case .off: "mic"
        case .starting: "waveform"
        case .listening: voice.userMuted ? "mic.slash" : "mic.fill"
        case .speaking: "speaker.wave.2.fill"
        case .ptt: "mic.fill"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var statusSubtitle: String {
        switch voice.visualState {
        case .off:
            return "Off · click to attach"
        case .starting:
            return "Connecting…"
        case .listening:
            return voice.userMuted ? "Muted · connected" : "Listening"
        case .speaking:
            return "Speaking"
        case .ptt:
            return "Push-to-talk active"
        case .error:
            return voice.errorMessage ?? "Voice error"
        }
    }

}

/// Meter-rate ring kept in its own view so `voice.amplitude` only invalidates this leaf, not the
/// pill's labels or the popover.
private struct VoiceAmplitudeRing: View {
    let voice: VoiceCoordinator
    let color: Color
    let reduceMotion: Bool

    var body: some View {
        Circle()
            .stroke(color.opacity(0.32), lineWidth: 2)
            .frame(width: 22, height: 22)
            .scaleEffect(reduceMotion ? 1.0 : scale)
            .animation(.easeOut(duration: 0.1), value: scale)
    }

    private var scale: CGFloat {
        switch voice.visualState {
        case .listening, .speaking:
            1.0 + CGFloat(min(1.0, max(0.0, voice.amplitude))) * 0.34
        case .ptt:
            1.18
        default:
            1.0
        }
    }
}
