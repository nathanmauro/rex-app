import SwiftUI

/// Syntax-tinted unified diff viewer (`+` green, `-` red, `@@` hunk headers).
struct DiffViewerView: View {
    @Environment(\.rexTheme) private var theme
    let file: DiffFile
    @State private var expanded = true

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.textDim)

                    Text(file.path)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textStrong)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 4)

                    if file.added > 0 {
                        Text("+\(file.added)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.statusDone)
                    }
                    if file.removed > 0 {
                        Text("-\(file.removed)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(theme.statusError)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(theme.bgElevated)
            }
            .buttonStyle(.plain)

            if expanded {
                if file.binary {
                    Text("Binary file changed")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(theme.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(theme.bgInput)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            let lines = file.patch.components(separatedBy: "\n")
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(
                                        .system(size: 11.5, weight: .regular, design: .monospaced)
                                    )
                                    .foregroundStyle(lineForeground(line))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 1.5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(lineBackground(line))
                            }
                        }
                        .textSelection(.enabled)
                        .padding(.vertical, 4)
                    }
                    .background(theme.bgInput)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                .stroke(theme.border, lineWidth: RexMetrics.hairline)
        )
    }

    private func lineForeground(_ line: String) -> Color {
        if line.hasPrefix("@@") {
            return theme.accent
        }
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return theme.statusDone
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return theme.statusError
        }
        return theme.text
    }

    private func lineBackground(_ line: String) -> Color {
        if line.hasPrefix("@@") {
            return theme.accentTint.opacity(0.65)
        }
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return theme.statusDoneTint.opacity(0.75)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return theme.statusErrorTint.opacity(0.75)
        }
        return .clear
    }
}
