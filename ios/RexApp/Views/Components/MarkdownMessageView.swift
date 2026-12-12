import SwiftUI
import UIKit

/// Lightweight native markdown renderer splitting fenced code blocks into copyable
/// horizontally scrollable panels while rendering inline markdown cleanly via `AttributedString`.
struct MarkdownMessageView: View {
    @Environment(\.rexTheme) private var theme
    let text: String
    var fontSize: CGFloat = 15

    private enum Segment: Identifiable {
        case prose(id: Int, content: String)
        case code(id: Int, language: String, content: String)

        var id: Int {
            switch self {
            case .prose(let id, _): id
            case .code(let id, _, _): id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Self.parseSegments(text)) { segment in
                switch segment {
                case .prose(_, let content):
                    proseView(content)
                case .code(_, let lang, let code):
                    CodeBlockCard(language: lang, code: code)
                }
            }
        }
    }

    private func proseView(_ content: String) -> some View {
        let lines = content.components(separatedBy: "\n")
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.isEmpty {
                    Color.clear.frame(height: 2)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 7) {
                        Text("•")
                            .font(.system(size: fontSize, weight: .bold))
                            .foregroundStyle(theme.textDim)
                        inlineText(String(line.dropFirst(2)))
                    }
                } else if line.hasPrefix("### ") {
                    inlineText(String(line.dropFirst(4)), weight: .semibold, size: fontSize)
                } else if line.hasPrefix("## ") {
                    inlineText(String(line.dropFirst(3)), weight: .semibold, size: fontSize + 1)
                } else {
                    inlineText(rawLine)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineText(
        _ raw: String,
        weight: Font.Weight = .regular,
        size: CGFloat? = nil
    ) -> some View {
        let resolvedSize = size ?? fontSize
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var attr = try? AttributedString(markdown: raw, options: options) {
            for run in attr.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    attr[run.range].font = .system(
                        size: max(12, resolvedSize - 1.5),
                        weight: .medium,
                        design: .monospaced
                    )
                    attr[run.range].foregroundColor = theme.accent
                    attr[run.range].backgroundColor = theme.bgElevated
                }
            }
            return Text(attr)
                .font(.system(size: resolvedSize, weight: weight))
                .foregroundStyle(theme.text)
                .lineSpacing(3)
        }
        return Text(raw)
            .font(.system(size: resolvedSize, weight: weight))
            .foregroundStyle(theme.text)
            .lineSpacing(3)
    }

    private static func parseSegments(_ input: String) -> [Segment] {
        var result: [Segment] = []
        var nextID = 0
        let lines = input.components(separatedBy: "\n")
        var inCode = false
        var codeLang = ""
        var buffer: [String] = []

        func flushProse() {
            let joined = buffer.joined(separator: "\n").trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: nextID, content: joined))
                nextID += 1
            }
            buffer.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let joined = buffer.joined(separator: "\n")
            result.append(.code(id: nextID, language: codeLang, content: joined))
            nextID += 1
            buffer.removeAll(keepingCapacity: true)
            codeLang = ""
        }

        for line in lines {
            if line.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushProse()
                    codeLang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    inCode = true
                }
            } else {
                buffer.append(line)
            }
        }

        if inCode {
            flushCode()
        } else {
            flushProse()
        }

        return result
    }
}

private struct CodeBlockCard: View {
    @Environment(\.rexTheme) private var theme
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(copied ? theme.statusDone : theme.textDim)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(theme.bgElevated)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(theme.textStrong)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(theme.bgInput)
        }
        .clipShape(RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RexMetrics.radiusMd, style: .continuous)
                .stroke(theme.border, lineWidth: RexMetrics.hairline)
        )
    }
}
