import AppKit
import QuartzCore
import SwiftUI

/// Status dot (or ring) whose breathing runs on the CoreAnimation render server.
///
/// SwiftUI `.repeatForever` opacity loops re-evaluate and re-rasterise the surrounding subtree on
/// every frame and never pause for occluded windows, which kept idle CPU at 20-50%. A
/// `CABasicAnimation` costs the app process nothing once committed, and this view removes it
/// entirely under Reduce Motion or while the window is not visible.
struct BreathingDotView: NSViewRepresentable {
    let color: Color
    var size: CGFloat = 7
    var ringColor: Color?
    var ringWidth: CGFloat = 0
    var isBreathing: Bool = false
    var dimmedOpacity: Float = 0.35
    var period: CFTimeInterval = 1.0

    func makeNSView(context: Context) -> BreathingDotNSView {
        BreathingDotNSView()
    }

    func updateNSView(_ nsView: BreathingDotNSView, context: Context) {
        let style = BreathingDotNSView.Style(
            fill: NSColor(color).cgColor,
            ring: ringColor.map { NSColor($0).cgColor },
            ringWidth: ringWidth,
            size: size,
            dimmedOpacity: dimmedOpacity,
            period: period
        )
        nsView.apply(style: style, breathing: isBreathing)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: BreathingDotNSView,
        context: Context
    ) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class BreathingDotNSView: NSView {
    struct Style: Equatable {
        var fill: CGColor
        var ring: CGColor?
        var ringWidth: CGFloat
        var size: CGFloat
        var dimmedOpacity: Float
        var period: CFTimeInterval
    }

    static let animationKey = "rex.breathing"

    private let dotLayer = CALayer()
    private var style: Style?
    private var wantsBreathing = false
    private weak var observedWindow: NSWindow?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(dotLayer)

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(environmentChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let side = style?.size ?? NSView.noIntrinsicMetric
        return NSSize(width: side, height: side)
    }

    override var acceptsFirstResponder: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Purely decorative: let clicks reach the SwiftUI controls underneath.
        nil
    }

    /// True when the animation is attached; exposed for tests.
    var isAnimating: Bool {
        dotLayer.animation(forKey: Self.animationKey) != nil
    }

    func apply(style next: Style, breathing: Bool) {
        if style != next {
            let sizeChanged = style?.size != next.size
            let timingChanged =
                style?.period != next.period || style?.dimmedOpacity != next.dimmedOpacity
            style = next
            applyColors(next)
            if sizeChanged {
                invalidateIntrinsicContentSize()
                needsLayout = true
            }
            if timingChanged {
                dotLayer.removeAnimation(forKey: Self.animationKey)
            }
        }
        wantsBreathing = breathing
        refreshAnimation()
    }

    override func layout() {
        super.layout()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.frame = bounds
        dotLayer.cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        if let observedWindow {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeOcclusionStateNotification,
                object: observedWindow
            )
        }
        observedWindow = window
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(environmentChanged),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
        }
        refreshAnimation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        dotLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    @objc private func environmentChanged() {
        refreshAnimation()
    }

    private func applyColors(_ style: Style) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.backgroundColor = style.fill
        dotLayer.borderColor = style.ring
        dotLayer.borderWidth = style.ring == nil ? 0 : style.ringWidth
        CATransaction.commit()
    }

    private var shouldAnimate: Bool {
        guard wantsBreathing, let style, let window else {
            return false
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            return false
        }
        return window.occlusionState.contains(.visible) && style.period > 0
    }

    private func refreshAnimation() {
        guard shouldAnimate, let style else {
            dotLayer.removeAnimation(forKey: Self.animationKey)
            return
        }
        guard !isAnimating else {
            return
        }

        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = Float(1)
        pulse.toValue = style.dimmedOpacity
        pulse.duration = style.period
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.isRemovedOnCompletion = false
        dotLayer.add(pulse, forKey: Self.animationKey)
    }
}
