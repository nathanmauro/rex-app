import SwiftUI

struct StatusDot: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let state: BlockState
    var size: CGFloat = RexMetrics.statusDotSize
    @State private var pulseLow = false

    var body: some View {
        let color = theme.statusColor(for: state)
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(state == .working && !reduceMotion && pulseLow ? 0.38 : 1.0)
            .onAppear {
                updatePulse()
            }
            .onChange(of: state) { _, _ in
                updatePulse()
            }
            .accessibilityLabel(state.label)
    }

    private func updatePulse() {
        guard state == .working && !reduceMotion else {
            pulseLow = false
            return
        }
        withAnimation(
            .easeInOut(duration: RexMetrics.durBreathe / 2).repeatForever(autoreverses: true)
        ) {
            pulseLow = true
        }
    }
}
