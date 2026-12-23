import RexCoreUI
import SwiftUI

/// Compact modal dialog to rename a Rex pane/block.
struct RenameSheet: View {
    let currentTitle: String
    let theme: RexTheme
    let onCancel: () -> Void
    let onSave: (String) -> Void

    @State private var draft = ""
    @FocusState private var focused: Bool

    private var canSave: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: "Rename Pane")
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(theme.textStrong)

            TextField("Pane title", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit {
                    if canSave {
                        onSave(draft)
                    }
                }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(draft)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(theme.bgPanel)
        .onAppear {
            draft = currentTitle
            focused = true
        }
    }
}
