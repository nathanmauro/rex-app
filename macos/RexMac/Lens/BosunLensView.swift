import RexCore
import RexCoreUI
import RexVoice
import SwiftUI

/// Native SwiftUI Bosun voice lens (§3.1).
/// Strictly obeys Invariant #10: NEVER auto-claims `bosun.active` or opens the microphone on appear;
/// requires an explicit user click on Connect. Uses `Text(verbatim:)` for all captions/messages.
struct BosunLensView: View {
    let voiceCoordinator: VoiceCoordinator
    let block: BlockSummary?
    let theme: RexTheme
    /// Frozen demo clock; `nil` means wall-clock time.
    var referenceDate: Date?

    @State private var confirmingStopAgent = false
    @State private var stopFeedback: String?

    private var ringColor: Color {
        switch voiceCoordinator.visualState {
        case .off: theme.statusIdle
        case .starting: theme.statusWorking
        case .listening: theme.statusDone
        case .speaking: theme.accent
        case .ptt: theme.primary
        case .error: theme.statusError
        }
    }

    private var statusTitle: String {
        switch voiceCoordinator.visualState {
        case .off: "Disconnected"
        case .starting: "Connecting…"
        case .listening: voiceCoordinator.userMuted ? "Connected · Muted" : "Listening"
        case .speaking: voiceCoordinator.speakerMutedBargeIn ? "Barge-in muted" : "Bosun speaking"
        case .ptt: "Push-to-talk"
        case .error: "Voice error"
        }
    }

    private var isAttachedToCurrentBlock: Bool {
        guard let block else { return false }
        return voiceCoordinator.placeState.mode == .session
            && voiceCoordinator.placeState.attachedBlockId == block.blockId
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    connectionCard
                    modeCard
                    guardedStopCard
                    warningsSection
                    captionsSection
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.bgPanel)
    }

    // MARK: - Status Ring & Explicit Connect / Disconnect

    private var connectionCard: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                ZStack {
                    BosunAmplitudeRing(voice: voiceCoordinator, color: ringColor)

                    Circle()
                        .fill(theme.bgElevated)
                        .overlay(
                            Circle().strokeBorder(ringColor, lineWidth: 2)
                        )
                        .frame(width: 44, height: 44)

                    Image(systemName: voiceCoordinator.isConnected ? "waveform" : "mic.slash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ringColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: statusTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.textStrong)
                    Text(
                        verbatim:
                            "Place: \(voiceCoordinator.placeState.place.label) · Room: \(voiceCoordinator.placeState.room)"
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    if !voiceCoordinator.placeState.active.isEmpty {
                        Text(verbatim: "Active holder: \(voiceCoordinator.placeState.active)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                }

                Spacer(minLength: 4)
            }

            if let error = voiceCoordinator.errorMessage, !error.isEmpty {
                Text(verbatim: error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.statusError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(theme.statusErrorTint)
                    )
            }

            if voiceCoordinator.isConnected {
                // Labelled controls, then icon-only Mute, so "Disconnect" never truncates to "…".
                ViewThatFits(in: .horizontal) {
                    connectedControls(compactMute: false)
                    connectedControls(compactMute: true)
                }
            } else {
                Button {
                    Task { await voiceCoordinator.talkHere() }
                } label: {
                    Label("Connect Voice", systemImage: "mic.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(theme.primary)
                        )
                }
                .buttonStyle(.plain)
                .focusable(false)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.bgElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        )
    }

    private func connectedControls(compactMute: Bool) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await voiceCoordinator.disconnect() }
            } label: {
                Label("Disconnect", systemImage: "phone.down.fill")
                    .lineLimit(1)
                    .fixedSize()
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.statusError)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(theme.statusErrorTint)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(theme.statusError.opacity(0.45), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .focusable(false)

            Button {
                Task { await voiceCoordinator.toggleMute() }
            } label: {
                Label(
                    voiceCoordinator.userMuted ? "Unmute" : "Mute",
                    systemImage: voiceCoordinator.userMuted ? "mic.slash.fill" : "mic.fill"
                )
                .labelStyle(MuteLabelStyle(compact: compactMute))
                .lineLimit(1)
                .fixedSize()
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(
                    voiceCoordinator.userMuted ? theme.statusWorking : theme.textStrong
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            voiceCoordinator.userMuted
                                ? theme.statusWorkingTint : theme.bgHover
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.borderStrong, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .focusable(false)

            Button {
                voiceCoordinator.bargeIn()
            } label: {
                Image(
                    systemName: voiceCoordinator.speakerMutedBargeIn
                        ? "speaker.slash.fill" : "speaker.wave.2.fill"
                )
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(
                    voiceCoordinator.speakerMutedBargeIn
                        ? theme.statusWorking : theme.text
                )
                .frame(width: 32, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.bgHover)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(theme.borderStrong, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Barge-in: mute speaker playback only (never sends Esc)")
        }
    }

    // MARK: - Mode Switcher

    private var modeCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "VOICE MODE")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(theme.textDim)
                .tracking(0.6)

            // Side by side when the titles fit, stacked in a narrow rack.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    modeButtons
                }
                VStack(spacing: 6) {
                    modeButtons
                }
            }

            if let msg = voiceCoordinator.attachMessage, !msg.isEmpty {
                Text(verbatim: msg)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textDim)
            }

            if let conflict = voiceCoordinator.conflictCurrent, !conflict.isEmpty {
                HStack(spacing: 8) {
                    Text(verbatim: "Already attached to \(conflict)")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.statusWorking)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        Task { await voiceCoordinator.setMode(.session, block: block, take: true) }
                    } label: {
                        Text(verbatim: "Take here")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(theme.statusWorking)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5).fill(theme.statusWorkingTint)
                            )
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.bgElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var modeButtons: some View {
        modeButton(
            title: "Operator",
            subtitle: "Cross-session brain",
            icon: "brain",
            isSelected: voiceCoordinator.placeState.mode == .operator
        ) {
            Task { await voiceCoordinator.setMode(.operator, block: block) }
        }

        modeButton(
            title: "Attach to pane",
            subtitle: block?.title ?? "No pane",
            icon: "pin",
            isSelected: isAttachedToCurrentBlock,
            disabled: block == nil
        ) {
            Task { await voiceCoordinator.setMode(.session, block: block) }
        }
    }

    private func modeButton(
        title: String,
        subtitle: String,
        icon: String,
        isSelected: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? theme.accent : theme.textDim)
                    Text(verbatim: title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? theme.textStrong : theme.text)
                        .lineLimit(1)
                        .fixedSize()
                }
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(theme.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? theme.accentTint : theme.bgInput)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSelected ? theme.accent : theme.border, lineWidth: 1)
            )
            .opacity(disabled ? 0.5 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .focusable(false)
    }

    // MARK: - Guarded Stop Agent (Esc)

    private var guardedStopCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            if confirmingStopAgent {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.statusError)
                    Text(verbatim: "Send Esc to stop active agent turn?")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textStrong)
                    Spacer()
                }
                HStack(spacing: 8) {
                    Button {
                        confirmingStopAgent = false
                    } label: {
                        Text(verbatim: "Cancel")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.text)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(theme.bgHover))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6).strokeBorder(
                                    theme.borderStrong, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .focusable(false)

                    Button {
                        confirmingStopAgent = false
                        Task {
                            stopFeedback = await voiceCoordinator.stopAgentGuarded(
                                blockId: block?.blockId
                            )
                        }
                    } label: {
                        Text(verbatim: "Confirm")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(theme.statusError)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6).fill(theme.statusErrorTint)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .strokeBorder(theme.statusError.opacity(0.6), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            } else {
                Button {
                    stopFeedback = nil
                    confirmingStopAgent = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "stop.circle")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(verbatim: "Stop Agent (Esc)")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(verbatim: "Guarded")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.textDim)
                    }
                    .foregroundStyle(theme.statusError)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(theme.bgElevated)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(theme.statusError.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            if let stopFeedback, !stopFeedback.isEmpty {
                Text(verbatim: stopFeedback)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
            }
        }
    }

    // MARK: - Warnings

    @ViewBuilder
    private var warningsSection: some View {
        if !voiceCoordinator.warnings.isEmpty {
            VStack(spacing: 6) {
                ForEach(voiceCoordinator.warnings) { warning in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(theme.statusWorking)
                            .padding(.top, 2)
                        Text(verbatim: warning.message)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.text)
                        Spacer(minLength: 4)
                        Button {
                            voiceCoordinator.dismissWarning(warning.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(theme.textDim)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(theme.statusWorkingTint)
                    )
                }
            }
        }
    }

    // MARK: - Live Caption Stream

    private var captionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: "LIVE CAPTIONS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.textDim)
                    .tracking(0.6)
                Spacer()
                Text(verbatim: "\(voiceCoordinator.captions.count)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(theme.textDim)
            }

            if voiceCoordinator.captions.isEmpty {
                Text(verbatim: "No captions yet. Click Connect Voice when you want to talk.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.textDim)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(theme.bgInput)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(theme.border, lineWidth: 1)
                    )
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(voiceCoordinator.captions.reversed()) { segment in
                        captionRow(segment)
                    }
                }
            }
        }
    }

    private func captionRow(_ segment: VoiceCaptionSegment) -> some View {
        let isUser = segment.role.lowercased() == "user"
        let isSystem = segment.role.lowercased() == "system"
        let roleColor: Color =
            isUser
            ? theme.accent
            : (isSystem ? theme.statusWorking : theme.statusDone)

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: segment.role.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(roleColor)
                if !segment.closed {
                    Text(verbatim: "live")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(theme.statusWorking)
                }
                Spacer()
                let rel = RexTime.relativeString(
                    from: segment.at,
                    relativeTo: referenceDate ?? Date()
                )
                if !rel.isEmpty {
                    Text(verbatim: rel)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                }
            }
            Text(verbatim: segment.text)
                .font(.system(size: 12))
                .foregroundStyle(theme.text)
                .textSelection(.enabled)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.bgElevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.border, lineWidth: 1)
        )
    }
}

/// Meter-rate ring kept in its own view so `amplitude` only invalidates this leaf, not the
/// captions and cards around it.
private struct BosunAmplitudeRing: View {
    let voice: VoiceCoordinator
    let color: Color

    var body: some View {
        let scale = 1.0 + CGFloat(voice.amplitude) * 0.24
        Circle()
            .stroke(color.opacity(0.22), lineWidth: 5)
            .frame(width: 52, height: 52)
            .scaleEffect(scale)
            .animation(.easeOut(duration: 0.12), value: scale)
    }
}

private struct MuteLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            configuration.icon
        } else {
            HStack(spacing: 6) {
                configuration.icon
                configuration.title
            }
        }
    }
}
