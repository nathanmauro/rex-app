import SwiftUI

/// Compact row of upload chips above the composer field.
struct ComposerAttachmentChips: View {
    let attachments: [ComposerAttachment]
    let onRetry: (UUID) -> Void
    let onRemove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    AttachmentChip(
                        attachment: attachment,
                        onRetry: { onRetry(attachment.id) },
                        onRemove: { onRemove(attachment.id) }
                    )
                }
            }
            .padding(.horizontal, 12)
        }
    }
}

/// One file: status, name, a failure reason, and retry/remove.
struct AttachmentChip: View {
    @Environment(\.rexTheme) private var theme
    let attachment: ComposerAttachment
    let onRetry: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let isFailed = isFailure(attachment.status)

        return HStack(spacing: 6) {
            statusIcon(attachment.status)

            VStack(alignment: .leading, spacing: 0) {
                Text(attachment.fileName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textStrong)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if case .failed(let reason) = attachment.status {
                    Text(reason)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(theme.statusError)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 150, alignment: .leading)
            // Snug to the name, capped at 150, whatever width the parent offers.
            .fixedSize(horizontal: true, vertical: false)

            if isFailed {
                chipButton(
                    systemImage: "arrow.clockwise",
                    tint: theme.accent,
                    label: "Retry upload of \(attachment.fileName)"
                ) {
                    onRetry()
                }
            }

            chipButton(
                systemImage: "xmark",
                tint: theme.textDim,
                label: "Remove \(attachment.fileName)"
            ) {
                onRemove()
            }
        }
        .padding(.leading, 9)
        .padding(.vertical, 2)
        .background(
            isFailed ? theme.statusErrorTint : theme.bgElevated,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .stroke(
                    isFailed ? theme.statusError.opacity(0.5) : theme.border,
                    lineWidth: RexMetrics.hairline
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityStatus)
    }

    @ViewBuilder
    private func statusIcon(_ status: ComposerAttachment.Status) -> some View {
        switch status {
        case .queued:
            Image(systemName: "clock")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(theme.textDim)
                .frame(width: 14, height: 14)
        case .uploading(let fraction):
            ProgressRing(fraction: fraction, tint: theme.accent, track: theme.border)
                .frame(width: 14, height: 14)
        case .uploaded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.statusDone)
                .frame(width: 14, height: 14)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(theme.statusError)
                .frame(width: 14, height: 14)
        }
    }

    private func chipButton(
        systemImage: String,
        tint: Color,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func isFailure(_ status: ComposerAttachment.Status) -> Bool {
        if case .failed = status {
            return true
        }
        return false
    }

    private var accessibilityStatus: String {
        switch attachment.status {
        case .queued:
            return "\(attachment.fileName), waiting to upload"
        case .uploading(let fraction):
            return "\(attachment.fileName), uploading \(Int(fraction * 100)) percent"
        case .uploaded:
            return "\(attachment.fileName), uploaded, path added to draft"
        case .failed(let reason):
            return "\(attachment.fileName), failed: \(reason)"
        }
    }
}

/// Determinate ring; `ProgressView(value:)` renders as a bar, too wide for a chip.
private struct ProgressRing: View {
    let fraction: Double
    let tint: Color
    let track: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(track, lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0.04, fraction))
                .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: RexMetrics.durFast), value: fraction)
        }
    }
}
