import AVKit
import SwiftUI
import UIKit

/// Full-duplex Bosun Voice Sheet.
/// Displaying this sheet NEVER starts LiveKit or claims `bosun.active` automatically!
struct VoiceSheetView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let store: AppStore

    @State private var confirmStopAgent = false
    @State private var holdingPTT = false

    private var voice: VoiceCoordinator { store.voice }

    private var targetBlock: BlockSummary? {
        if let id = voice.placeState.attachedBlockId,
            let match = store.blocks.first(where: { $0.blockId == id })
        {
            return match
        }
        return store.currentDisplayBlock ?? store.blocks.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header: title + place pill + route picker
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Bosun Voice")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Text("\(voice.deviceId) · room \(voice.placeState.room)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }

                Spacer()

                placePill

                AudioRoutePickerRepresentable(tintColor: UIColor(theme.text))
                    .frame(width: 34, height: 34)
                    .background(theme.bgElevated, in: Circle())
                    .overlay(Circle().stroke(theme.border, lineWidth: 1))
                    .accessibilityLabel("Audio output route: \(voice.audioManager.routeLabel)")
            }
            .padding(.horizontal, RexMetrics.space5)
            .padding(.top, 18)
            .padding(.bottom, 12)

            // Operator | Session mode segmented toggle
            HStack(spacing: 4) {
                ForEach(VoiceMode.allCases, id: \.self) { mode in
                    let active = voice.placeState.mode == mode
                    Button {
                        Task { await voice.setMode(mode, block: targetBlock) }
                    } label: {
                        Text(mode.label)
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? theme.textStrong : theme.textDim)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(active ? theme.bgElevated : .clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(theme.bgPanel, in: Capsule())
            .overlay(Capsule().stroke(theme.border, lineWidth: 1))
            .padding(.horizontal, RexMetrics.space5)

            if voice.placeState.mode == .session {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                    Text(targetBlock?.title ?? "No pane selected")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.text)
                        .lineLimit(1)
                    Spacer()
                    if let status = voice.attachStatus {
                        Text(status.rawValue)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(
                                status == .runningElsewhere || status == .failed
                                    ? theme.statusWorking : theme.statusDone
                            )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.border, lineWidth: 1))
                .padding(.horizontal, RexMetrics.space5)
                .padding(.top, 8)
            }

            if voice.attachStatus == .runningElsewhere {
                HStack(spacing: 8) {
                    Text("Voice attach active elsewhere (\(voice.conflictCurrent ?? "other")).")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.statusWorking)
                    Spacer()
                    Button("Take") {
                        Task { await voice.setMode(.session, block: targetBlock, take: true) }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(theme.statusWorking, in: Capsule())
                }
                .padding(10)
                .background(theme.statusWorkingTint, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, RexMetrics.space5)
                .padding(.top, 6)
            }

            // Warnings (`input_busy`, `agent_blocked`, `turn_contaminated`)
            ForEach(voice.warnings) { warning in
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.statusWorking)
                    Text("\(warning.code): \(warning.message)")
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        voice.dismissWarning(warning.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.textDim)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(theme.statusWorkingTint, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, RexMetrics.space5)
                .padding(.top, 6)
            }

            if let err = voice.errorMessage {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.statusError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(theme.statusErrorTint, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, RexMetrics.space5)
                    .padding(.top, 8)
            }

            // Live audio route + scrolling captions
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: voice.audioManager.routeIcon)
                                .font(.system(size: 10))
                            Text("Route: \(voice.audioManager.routeLabel)")
                                .font(.system(size: 11, design: .monospaced))
                            Spacer()
                            Text(
                                store.transportMode == .demo
                                    ? "DemoVoiceEngine"
                                    : (voice.liveKitSDKAvailable
                                        ? "LiveKit 2.20.1" : "HTTP/SSE only")
                            )
                            .font(.system(size: 10, design: .monospaced))
                        }
                        .foregroundStyle(theme.textDim)
                        .padding(.bottom, 2)

                        if voice.captions.isEmpty {
                            Text("Silent until you tap Talk here or hold Push-to-Talk.")
                                .font(.system(size: 13))
                                .foregroundStyle(theme.textDim)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 28)
                        } else {
                            ForEach(voice.captions) { seg in
                                captionRow(seg)
                                    .id(seg.id)
                            }
                        }
                    }
                    .padding(12)
                }
                .background(theme.bgInput, in: RoundedRectangle(cornerRadius: RexMetrics.radiusLg))
                .overlay(
                    RoundedRectangle(cornerRadius: RexMetrics.radiusLg)
                        .stroke(theme.border, lineWidth: 1)
                )
                .padding(.horizontal, RexMetrics.space5)
                .padding(.top, 12)
                .onChange(of: voice.captions.count) { _, _ in
                    if let last = voice.captions.last {
                        withAnimation(.easeOut(duration: RexMetrics.durBase)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            // Primary controls
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    if !voice.isConnected {
                        Button {
                            Task { await voice.talkHere() }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "mic.fill")
                                Text("Talk here")
                            }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(theme.primary, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            Task { await voice.toggleMute() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: voice.userMuted ? "mic.slash.fill" : "mic.fill")
                                Text(voice.userMuted ? "Unmute" : "Mute")
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(
                                voice.userMuted ? theme.statusWorking : theme.statusDone
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(
                                voice.userMuted ? theme.statusWorkingTint : theme.statusDoneTint,
                                in: RoundedRectangle(cornerRadius: 12)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(
                                        (voice.userMuted ? theme.statusWorking : theme.statusDone)
                                            .opacity(0.5),
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)

                        // Barge-in cuts local speaker playback ONLY (never sends Esc!).
                        Button {
                            voice.bargeIn()
                        } label: {
                            HStack(spacing: 5) {
                                Image(
                                    systemName: voice.speakerMutedBargeIn
                                        ? "speaker.slash.fill" : "hand.raised.fill"
                                )
                                Text(voice.speakerMutedBargeIn ? "Muted spk" : "Barge-in")
                            }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(theme.textStrong)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(theme.borderStrong, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    // Hold to Talk (PTT)
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                        Text(holdingPTT ? "Speaking…" : "Hold to Talk")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(holdingPTT ? theme.primaryText : theme.accent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(
                        holdingPTT ? theme.accent : theme.accentTint,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(theme.accent.opacity(0.6), lineWidth: 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 12))
                    .onLongPressGesture(minimumDuration: 0.08, maximumDistance: 50) {
                    } onPressingChanged: { pressing in
                        if pressing {
                            holdingPTT = true
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            voice.beginPTT()
                        } else if holdingPTT {
                            holdingPTT = false
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            voice.endPTT()
                        }
                    }
                }

                // Bottom utility row: Disconnect + separate guarded Stop agent (Esc)
                HStack(spacing: 10) {
                    if voice.isConnected {
                        Button {
                            Task { await voice.disconnect() }
                        } label: {
                            Text("Disconnect")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(theme.text)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(theme.bgPanel, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(theme.border, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    // In-place confirm swap for separate guarded Stop agent (Esc) — zero layout jump!
                    ZStack {
                        if confirmStopAgent {
                            HStack(spacing: 6) {
                                Button("Cancel") {
                                    confirmStopAgent = false
                                }
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(theme.text)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(
                                    theme.bgElevated, in: RoundedRectangle(cornerRadius: 10))

                                Button("Confirm Esc") {
                                    confirmStopAgent = false
                                    Task {
                                        let msg = await voice.stopAgentGuarded(
                                            blockId: targetBlock?.blockId
                                        )
                                        store.showToast(msg)
                                    }
                                }
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(
                                    theme.statusError, in: RoundedRectangle(cornerRadius: 10))
                            }
                        } else {
                            Button {
                                confirmStopAgent = true
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "escape")
                                        .font(.system(size: 11, weight: .bold))
                                    Text("Stop agent (Esc)")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                                .foregroundStyle(theme.statusError)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .background(
                                    theme.statusErrorTint,
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(theme.statusError.opacity(0.45), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(height: 40)
                    .animation(.easeOut(duration: RexMetrics.durFast), value: confirmStopAgent)
                }
            }
            .padding(.horizontal, RexMetrics.space5)
            .padding(.vertical, 14)
        }
        .background(theme.bg.ignoresSafeArea())
    }

    private var placePill: some View {
        let color: Color =
            switch voice.placeState.place {
            case .room: theme.statusDone
            case .starting: theme.statusWorking
            case .mac, .phone, .other: theme.accent
            case .off: theme.statusIdle
            }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(voice.placeState.place.rawValue)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.45), lineWidth: 1))
    }

    private func captionRow(_ seg: VoiceCaptionSegment) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(seg.role == "user" ? "YOU" : (seg.role == "system" ? "SYS" : "BOS"))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(
                    seg.role == "user"
                        ? theme.accent
                        : (seg.role == "system" ? theme.statusWorking : theme.statusDone)
                )
                .frame(width: 28, alignment: .leading)
                .padding(.top, 2)

            Text(seg.text)
                .font(.system(size: 13))
                .foregroundStyle(seg.role == "system" ? theme.textDim : theme.textStrong)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AudioRoutePickerRepresentable: UIViewRepresentable {
    let tintColor: UIColor

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = tintColor
        picker.activeTintColor = UIColor(RexTheme.charcoal.accent)
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tintColor
    }
}
