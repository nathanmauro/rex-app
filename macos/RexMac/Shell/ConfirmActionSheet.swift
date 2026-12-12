import RexCoreUI
import SwiftUI

/// Confirmation dialog for closing a pane or destroying a session, highlighting active work
/// and undo availability (`Cmd+Shift+Z`).
struct ConfirmActionSheet: View {
    let action: PendingDestructiveAction
    let theme: RexTheme
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: hasActiveWork ? "exclamationmark.triangle.fill" : "trash")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(hasActiveWork ? theme.statusError : theme.statusBlocked)

                Text(verbatim: titleText)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
            }

            Text(verbatim: bodyText)
                .font(.system(size: 12.5))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)

            if hasActiveWork {
                Text(verbatim: "An agent is currently working or blocked in this target.")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.statusBlocked)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.statusBlockedTint)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            Text(verbatim: "Closed targets stay undoable for 30s with ⌘⇧T.")
                .font(.system(size: 11))
                .foregroundStyle(theme.textDim)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button(confirmButtonTitle, role: .destructive, action: onConfirm)
                    .buttonStyle(.borderedProminent)
                    .tint(theme.statusError)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 2)
        }
        .padding(20)
        .frame(width: 400)
        .background(theme.bgPanel)
    }

    private var hasActiveWork: Bool {
        switch action {
        case .closeBlock(_, _, let active): active
        case .destroySession(_, _, _, let active): active
        }
    }

    private var titleText: String {
        switch action {
        case .closeBlock(_, let title, _):
            "Close \"\(title)\"?"
        case .destroySession(_, let label, _, _):
            "Destroy session \"\(label)\"?"
        }
    }

    private var bodyText: String {
        switch action {
        case .closeBlock:
            "This closes the pane and ends its terminal process inside Rex Server."
        case .destroySession(_, _, let paneCount, _):
            "This closes all \(paneCount) pane\(paneCount == 1 ? "" : "s") in the session."
        }
    }

    private var confirmButtonTitle: String {
        switch action {
        case .closeBlock: "Close Pane"
        case .destroySession: "Destroy Session"
        }
    }
}
