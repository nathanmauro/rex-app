import SwiftUI
import UIKit

/// Pure-Swift native ANSI VT viewport (zero WKWebView).
/// - High-FPS `LazyVStack` of immutable `AttributedString` lines
/// - Pinch-to-zoom font (`9pt..22pt`, default `12.5pt` phone / `13.5pt` iPad)
/// - Watch mode by default (never calls `own_block`); explicit Fit toggle
/// - Floating jump-to-latest pill in `44pt` right gutter (immune to `terminal_ready` reset)
struct NativeTerminalView: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass

    let buffer: TerminalBuffer
    let hasFloatingPrompt: Bool
    var isHerdr: Bool = false
    let onToggleFit: (Bool, Int, Int) -> Void

    @State private var fontSize: CGFloat = 12.5
    @State private var didInitFont = false
    @State private var pinchStartFont: CGFloat?
    @State private var wrapLines = true
    @AppStorage(KeyBarPrefs.shownKey) private var showQuickKeys = true
    @State private var copiedToast = false
    @State private var viewportSize: CGSize = .zero

    private let bottomAnchorID = "rex-terminal-bottom-anchor"
    private let minFont: CGFloat = 9.0
    private let maxFont: CGFloat = 22.0

    var body: some View {
        VStack(spacing: 0) {
            toolbar

            GeometryReader { geo in
                ZStack(alignment: .bottomTrailing) {
                    theme.termBg

                    ScrollViewReader { proxy in
                        ScrollView(wrapLines ? .vertical : [.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: lineSpacing) {
                                ForEach(buffer.lines) { line in
                                    Text(line.attributedString(theme: theme, fontSize: fontSize))
                                        .lineLimit(wrapLines ? nil : 1)
                                        .fixedSize(horizontal: !wrapLines, vertical: true)
                                        .frame(
                                            maxWidth: wrapLines ? .infinity : nil,
                                            alignment: .leading
                                        )
                                }

                                Color.clear
                                    .frame(height: hasFloatingPrompt ? 168 : 20)
                                    .id(bottomAnchorID)
                                    .onAppear {
                                        buffer.setUserScrollingFromViewport(false)
                                    }
                                    .onDisappear {
                                        if !buffer.lines.isEmpty {
                                            buffer.setUserScrollingFromViewport(true)
                                        }
                                    }
                            }
                            .textSelection(.enabled)
                            .padding(.leading, 12)
                            .padding(.trailing, RexMetrics.terminalRightGutter)
                            .padding(.top, 10)
                            .padding(.bottom, 8)
                        }
                        .scrollDismissesKeyboard(.interactively)
                        .gesture(pinchGesture)
                        .onChange(of: buffer.generation) { _, _ in
                            if !buffer.isUserScrolling {
                                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                            }
                        }
                        .onAppear {
                            viewportSize = geo.size
                            if !didInitFont {
                                fontSize = sizeClass == .regular ? 13.5 : 12.5
                                didInitFont = true
                            }
                            if !buffer.isUserScrolling {
                                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                            }
                        }
                        .onChange(of: geo.size) { _, newSize in
                            viewportSize = newSize
                            if buffer.isFitMode {
                                let grid = estimatedGrid(for: newSize)
                                onToggleFit(true, grid.cols, grid.rows)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if buffer.isUserScrolling {
                                Button {
                                    buffer.isUserScrolling = false
                                    withAnimation(.easeOut(duration: RexMetrics.durBase)) {
                                        proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                                    }
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundStyle(theme.primaryText)
                                        .frame(width: 34, height: 34)
                                        .background(theme.accent, in: Circle())
                                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                                }
                                .frame(
                                    width: RexMetrics.terminalRightGutter,
                                    height: RexMetrics.touchTargetMin
                                )
                                .padding(.bottom, hasFloatingPrompt ? 174 : 14)
                                .accessibilityLabel("Jump to latest output")
                            }
                        }
                    }

                    if copiedToast {
                        Text("Copied terminal text")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.textStrong)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(theme.bgElevated, in: Capsule())
                            .overlay(Capsule().stroke(theme.borderStrong, lineWidth: 1))
                            .padding(.trailing, 14)
                            .padding(.bottom, 14)
                            .transition(.opacity)
                    }
                }
            }
        }
    }

    private var lineSpacing: CGFloat {
        max(1.5, fontSize * 0.14)
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            // Watch/Observe (default, read-only geometry) vs Fit/Take PTY (calls own_block + resize)
            if isHerdr && !buffer.isFitMode {
                HStack(spacing: 4) {
                    Circle()
                        .fill(theme.statusIdle)
                        .frame(width: 6, height: 6)
                    Text("Observe")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(theme.textDim)
            }

            Button {
                let nextFit = !buffer.isFitMode
                let grid = estimatedGrid(for: viewportSize)
                onToggleFit(nextFit, grid.cols, grid.rows)
            } label: {
                HStack(spacing: 4) {
                    if !isHerdr || buffer.isFitMode {
                        Circle()
                            .fill(buffer.isFitMode ? theme.accent : theme.statusIdle)
                            .frame(width: 6, height: 6)
                    }
                    Text(
                        buffer.isFitMode
                            ? (isHerdr ? "Release PTY" : "Fit")
                            : (isHerdr ? "Take PTY" : "Watch")
                    )
                    .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(buffer.isFitMode ? theme.accent : theme.text)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    buffer.isFitMode ? theme.accentTint : theme.bgElevated,
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(
                            buffer.isFitMode ? theme.accent.opacity(0.5) : theme.border,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)

            Text("\(buffer.cols)×\(buffer.rows)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(theme.textDim)

            if !buffer.mode2004 {
                Text("2004 OFF")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.statusWorking)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.statusWorkingTint, in: Capsule())
            }

            Spacer(minLength: 4)

            Button {
                wrapLines.toggle()
            } label: {
                Image(
                    systemName: wrapLines
                        ? "text.word.spacing" : "arrow.left.and.right.text.vertical"
                )
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(wrapLines ? theme.accent : theme.textDim)
                .frame(width: 30, height: 26)
                .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(wrapLines ? "Disable line wrap" : "Enable line wrap")

            Menu {
                Button("Smaller font") { fontSize = max(minFont, fontSize - 1.5) }
                Button("Reset font") { fontSize = sizeClass == .regular ? 13.5 : 12.5 }
                Button("Larger font") { fontSize = min(maxFont, fontSize + 1.5) }
            } label: {
                Text("\(String(format: "%.0f", fontSize))pt")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textDim)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
            }

            Button {
                UIPasteboard.general.string = buffer.copyAllPlainText()
                withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                    copiedToast = true
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    withAnimation(.easeOut(duration: RexMetrics.durBase)) {
                        copiedToast = false
                    }
                }
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textDim)
                    .frame(width: 30, height: 26)
                    .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Copy terminal buffer")

            Button {
                withAnimation(.easeOut(duration: RexMetrics.durFast)) {
                    showQuickKeys.toggle()
                }
            } label: {
                Image(systemName: showQuickKeys ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(showQuickKeys ? theme.accent : theme.textDim)
                    .frame(width: 30, height: 26)
                    .background(theme.bgElevated, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showQuickKeys ? "Hide key bar" : "Show key bar")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(theme.bgPanel)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.border)
                .frame(height: RexMetrics.hairline)
        }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStartFont ?? fontSize
                if pinchStartFont == nil {
                    pinchStartFont = fontSize
                }
                let scaled = start * value.magnification
                fontSize = min(maxFont, max(minFont, scaled))
            }
            .onEnded { _ in
                pinchStartFont = nil
            }
    }

    private func estimatedGrid(for size: CGSize) -> (cols: Int, rows: Int) {
        let usableWidth = max(240, size.width - 12 - RexMetrics.terminalRightGutter)
        let usableHeight = max(160, size.height - 20)
        let charWidth = max(5.0, fontSize * 0.61)
        let rowHeight = max(10.0, fontSize * 1.32)
        let cols = max(40, min(240, Int(usableWidth / charWidth)))
        let rows = max(12, min(120, Int(usableHeight / rowHeight)))
        return (cols, rows)
    }
}
