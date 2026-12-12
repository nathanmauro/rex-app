import AppKit
import Foundation
import RexCore
import RexCoreUI
import SwiftUI
import WebKit

// MARK: - Focus-Gated WKWebView (§3.3)

/// `WKWebView` subclass that refuses first responder unless the window's focus gate explicitly
/// permits it (e.g. a real user click inside selectable transcript/diff text). Never steals focus
/// on async load, tab switch, or DOM updates.
public final class FocusGatedWKWebView: WKWebView {
    public var canAcceptFocus: () -> Bool = { false }
    public var onUserMouseDown: (() -> Void)?
    public var onReturnFocusToTerminal: (() -> Void)?

    public override func becomeFirstResponder() -> Bool {
        if let event = NSApp.currentEvent,
            event.type == .leftMouseDown || event.type == .rightMouseDown
                || event.type == .otherMouseDown,
            isEventInsideSelf(event)
        {
            onUserMouseDown?()
        }
        guard canAcceptFocus() else {
            return false
        }
        return super.becomeFirstResponder()
    }

    public override func mouseDown(with event: NSEvent) {
        if isEventInsideSelf(event) {
            onUserMouseDown?()
        }
        super.mouseDown(with: event)
    }

    public override func cancelOperation(_ sender: Any?) {
        onReturnFocusToTerminal?()
    }

    private func isEventInsideSelf(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else {
            return false
        }
        if let contentView = window.contentView,
            let hit = contentView.hitTest(event.locationInWindow)
        {
            return hit.isDescendant(of: self)
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        return bounds.contains(localPoint)
    }
}

// MARK: - Weak WKScriptMessageHandler Proxy

/// Avoids `WKUserContentController` -> `Coordinator` retain cycles.
final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?

    init(target: (any WKScriptMessageHandler)? = nil) {
        self.target = target
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Single Active + Single Prewarmed Spare Pool (§3.1)

@MainActor
final class LensWebSlot {
    let webView: FocusGatedWKWebView
    let schemeHandler: LensSchemeHandler
    let messageProxy: WeakScriptMessageProxy
    var isDocumentLoaded = false
    var lastThemeID: RexThemeID?
    var lastRenderedJSON: String?
    var renderedBlockId: String?
    var renderNonce: String?
    /// Inputs of the last payload push; `syncIfNeeded` skips re-encoding while they match.
    var lastSyncedRevision: UInt64?
    var lastSyncedThemeID: RexThemeID?
    var lastSyncedBlockId: String??

    init(
        webView: FocusGatedWKWebView,
        schemeHandler: LensSchemeHandler,
        messageProxy: WeakScriptMessageProxy
    ) {
        self.webView = webView
        self.schemeHandler = schemeHandler
        self.messageProxy = messageProxy
    }
}

/// Bounds consecutive WebContent process auto-remounts for a single `webRenderRevision` so a
/// crashing payload cannot spin up endless `WKWebView` instances (Security M5).
struct LensCrashGuard: Equatable, Sendable {
    static let maxAutoRemounts = 2

    private(set) var trackedRevision: UInt64?
    private(set) var trackedBlockId: String?
    private(set) var crashCountForRevision = 0
    private(set) var isFallbackActive = false

    /// Records a termination for `(revision, blockId)`.
    /// Returns `true` for the first 2 crashes (auto-remount allowed); `false` on the 3rd+ crash.
    mutating func recordTermination(revision: UInt64, blockId: String?) -> Bool {
        if trackedRevision != revision || trackedBlockId != blockId {
            trackedRevision = revision
            trackedBlockId = blockId
            crashCountForRevision = 0
            isFallbackActive = false
        }
        crashCountForRevision += 1
        if crashCountForRevision > Self.maxAutoRemounts {
            isFallbackActive = true
            return false
        }
        return true
    }

    /// Resets crash state when the user switches tabs, switches blocks, or refreshes.
    @discardableResult
    mutating func resetIfPayloadChanged(revision: UInt64, blockId: String?) -> Bool {
        guard trackedRevision != revision || trackedBlockId != blockId else {
            return false
        }
        trackedRevision = revision
        trackedBlockId = blockId
        crashCountForRevision = 0
        let exitedFallback = isFallbackActive
        isFallbackActive = false
        return exitedFallback
    }
}

/// Manages a single active `WKWebView` plus at most one prewarmed spare `WKWebView` so tab
/// switches and WebContent process crashes recover instantly without allocating one WebView per
/// tab (§3.1).
@MainActor
public final class LensWebViewPool {
    public static let shared = LensWebViewPool()
    static let intentHandlerName = "lensIntent"

    private var activeSlot: LensWebSlot?
    private var spareSlot: LensWebSlot?

    private init() {}

    func acquireActive(
        mediaCache: MediaCache,
        theme: RexTheme
    ) -> LensWebSlot {
        if let activeSlot {
            activeSlot.schemeHandler.updateMediaCache(mediaCache)
            ensureSpare(mediaCache: mediaCache, theme: theme)
            return activeSlot
        }

        let slot = takeSpareOrCreate(mediaCache: mediaCache, theme: theme)
        activeSlot = slot
        ensureSpare(mediaCache: mediaCache, theme: theme)
        return slot
    }

    /// Replaces a terminated active `WKWebView` with the prewarmed spare and warms a fresh spare.
    func replaceTerminated(
        _ terminated: WKWebView,
        mediaCache: MediaCache,
        theme: RexTheme
    ) -> LensWebSlot {
        discardTerminated(terminated)
        let replacement = takeSpareOrCreate(mediaCache: mediaCache, theme: theme)
        activeSlot = replacement
        ensureSpare(mediaCache: mediaCache, theme: theme)
        return replacement
    }

    /// Tears down a terminated active `WKWebView` without allocating a replacement (fallback mode).
    func discardTerminated(_ terminated: WKWebView) {
        if activeSlot?.webView === terminated {
            activeSlot?.webView.stopLoading()
            activeSlot?.webView.navigationDelegate = nil
            activeSlot?.webView.uiDelegate = nil
            activeSlot?.messageProxy.target = nil
            activeSlot?.webView.removeFromSuperview()
            activeSlot = nil
        }
    }

    private func takeSpareOrCreate(
        mediaCache: MediaCache,
        theme: RexTheme
    ) -> LensWebSlot {
        if let spare = spareSlot {
            spareSlot = nil
            spare.schemeHandler.updateMediaCache(mediaCache)
            return spare
        }
        return makeSlot(mediaCache: mediaCache, theme: theme)
    }

    private func ensureSpare(mediaCache: MediaCache, theme: RexTheme) {
        guard spareSlot == nil else { return }
        spareSlot = makeSlot(mediaCache: mediaCache, theme: theme)
    }

    private func makeSlot(mediaCache: MediaCache, theme: RexTheme) -> LensWebSlot {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.isElementFullscreenEnabled = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false

        let schemeHandler = LensSchemeHandler(mediaCache: mediaCache)
        config.setURLSchemeHandler(schemeHandler, forURLScheme: LensSchemeHandler.scheme)

        let controller = WKUserContentController()
        let proxy = WeakScriptMessageProxy()
        controller.add(proxy, name: Self.intentHandlerName)

        let themeScript = WKUserScript(
            source: Self.buildDocumentStartThemeScript(for: theme),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        controller.addUserScript(themeScript)
        config.userContentController = controller

        let webView = FocusGatedWKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.translatesAutoresizingMaskIntoConstraints = false

        #if DEBUG
            webView.isInspectable = true
        #else
            webView.isInspectable = false
        #endif

        let slot = LensWebSlot(
            webView: webView,
            schemeHandler: schemeHandler,
            messageProxy: proxy
        )
        slot.lastThemeID = theme.id
        webView.load(URLRequest(url: LensSchemeHandler.indexURL))
        return slot
    }

    /// Filters `RexTheme.cssVariables` through strict key and `#RRGGBB[AA]` hex validation (§3.5).
    public static func validatedCSSVariables(for theme: RexTheme) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in theme.cssVariables {
            guard isValidCSSVarName(key), RexTheme.isValidCSSHex(value) else {
                continue
            }
            result[key] = value
        }
        return result
    }

    private static func isValidCSSVarName(_ name: String) -> Bool {
        name.range(of: #"^--rex-[a-z0-9-]+$"#, options: .regularExpression) != nil
    }

    private static func buildDocumentStartThemeScript(for theme: RexTheme) -> String {
        let validated = validatedCSSVariables(for: theme)
        guard let data = try? JSONEncoder().encode(validated),
            let json = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        // Both keys (`^--rex-[a-z0-9-]+$`) and values (`^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$`)
        // are regex-validated above before JSON encoding.
        return """
            (function () {
              var vars = \(json);
              var root = document.documentElement;
              if (!root) return;
              for (var key in vars) {
                if (Object.prototype.hasOwnProperty.call(vars, key)) {
                  root.style.setProperty(key, vars[key]);
                }
              }
              root.dataset.rexScheme = \(theme.isLight ? "'light'" : "'dark'");
            })();
            """
    }
}

// MARK: - Container NSView Hosting the Pooled WKWebView

final class LensWebHostView: NSView {
    private weak var mountedWebView: FocusGatedWKWebView?
    private weak var pendingWebView: FocusGatedWKWebView?
    private var fallbackView: NSView?

    override var acceptsFirstResponder: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            return
        }
        if let pending = pendingWebView {
            pendingWebView = nil
            mount(pending)
        }
        if let mountedWebView {
            needsLayout = true
            mountedWebView.needsLayout = true
            mountedWebView.setNeedsDisplay(mountedWebView.bounds)
        }
    }

    func mount(_ webView: FocusGatedWKWebView) {
        hideCrashFallback()
        // Only defer when stealing an already-mounted webview from another host while off-window;
        // mounting an unowned webview immediately lets AppKit attach its remote CALayerHost when
        // the host enters the window.
        if window == nil, let currentSuperview = webView.superview, currentSuperview !== self {
            pendingWebView = webView
            return
        }
        pendingWebView = nil
        guard mountedWebView !== webView || webView.superview !== self else {
            return
        }
        mountedWebView?.removeFromSuperview()
        webView.removeFromSuperview()
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        mountedWebView = webView
    }

    func showCrashFallback(message: String, theme: RexTheme) {
        mountedWebView?.removeFromSuperview()
        mountedWebView = nil
        fallbackView?.removeFromSuperview()

        let container = NSView(frame: .zero)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(theme.bg).cgColor

        let titleField = NSTextField(labelWithString: "Lens view paused")
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = NSColor(theme.textStrong)
        titleField.alignment = .center

        let detailField = NSTextField(wrappingLabelWithString: message)
        detailField.font = .systemFont(ofSize: 12, weight: .regular)
        detailField.textColor = NSColor(theme.textDim)
        detailField.alignment = .center
        detailField.maximumNumberOfLines = 4

        let stack = NSStackView(views: [titleField, detailField])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: leadingAnchor),
            container.trailingAnchor.constraint(equalTo: trailingAnchor),
            container.topAnchor.constraint(equalTo: topAnchor),
            container.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            stack.leadingAnchor.constraint(
                greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: container.trailingAnchor, constant: -24),
        ])
        fallbackView = container
    }

    func hideCrashFallback() {
        fallbackView?.removeFromSuperview()
        fallbackView = nil
    }

    /// Detaches the pooled webview only if this host still owns it; another host may already
    /// have re-parented it.
    func unmountIfOwned() {
        pendingWebView = nil
        if let webView = mountedWebView, webView.superview === self {
            webView.removeFromSuperview()
        }
        mountedWebView = nil
    }
}

private struct RexSplitDraggingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while a split divider is being dragged; the lens webview defers payload syncs.
    var rexSplitDragging: Bool {
        get { self[RexSplitDraggingKey.self] }
        set { self[RexSplitDraggingKey.self] = newValue }
    }
}

// MARK: - SwiftUI Representable

struct LensWebView: NSViewRepresentable {
    let store: LensStore
    let block: BlockSummary?
    let theme: RexTheme
    let renderRevision: UInt64
    let canAcceptFocus: () -> Bool
    let onUserMouseDown: (() -> Void)?
    let onReturnFocusToTerminal: () -> Void
    let onJumpToPTY: (String) -> Void
    let onOpenURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> LensWebHostView {
        let host = LensWebHostView(frame: .zero)
        context.coordinator.hostView = host
        context.coordinator.attachActiveSlot()
        context.coordinator.syncIfNeeded(force: true)
        return host
    }

    func updateNSView(_ nsView: LensWebHostView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.hostView = nsView
        context.coordinator.attachActiveSlot()
        // Divider drags re-run this per frame; the payload is pushed once the drag ends.
        guard !context.environment.rexSplitDragging else {
            return
        }
        context.coordinator.syncIfNeeded(force: false)
    }

    static func dismantleNSView(_ nsView: LensWebHostView, coordinator: Coordinator) {
        nsView.unmountIfOwned()
        coordinator.detachIfOwner()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
        WKScriptMessageHandler
    {
        static let crashFallbackMessage =
            "WebContent crashed repeatedly for this payload. Switch tabs or refresh to retry."

        var parent: LensWebView
        weak var hostView: LensWebHostView?
        private var currentSlot: LensWebSlot?
        private var crashGuard = LensCrashGuard()

        init(parent: LensWebView) {
            self.parent = parent
        }

        func attachActiveSlot() {
            let revision = parent.store.webRenderRevision
            let blockId = parent.block?.blockId
            crashGuard.resetIfPayloadChanged(revision: revision, blockId: blockId)
            guard !crashGuard.isFallbackActive else {
                return
            }

            let slot = LensWebViewPool.shared.acquireActive(
                mediaCache: parent.store.mediaCache,
                theme: parent.theme
            )
            bind(slot)
            hostView?.mount(slot.webView)
        }

        /// Releases the pooled slot's delegates only if they still point at this coordinator.
        func detachIfOwner() {
            guard let slot = currentSlot else {
                return
            }
            if slot.messageProxy.target === self {
                slot.messageProxy.target = nil
            }
            if slot.webView.navigationDelegate === self {
                slot.webView.navigationDelegate = nil
            }
            if slot.webView.uiDelegate === self {
                slot.webView.uiDelegate = nil
            }
            currentSlot = nil
        }

        private func bind(_ slot: LensWebSlot) {
            currentSlot = slot
            if slot.renderedBlockId != parent.block?.blockId {
                // Invalidate prior render nonce until the new block's payload is pushed.
                slot.renderNonce = nil
            }
            slot.schemeHandler.updateMediaCache(parent.store.mediaCache)
            slot.messageProxy.target = self
            slot.webView.navigationDelegate = self
            slot.webView.uiDelegate = self
            slot.webView.canAcceptFocus = parent.canAcceptFocus
            slot.webView.onUserMouseDown = parent.onUserMouseDown
            slot.webView.onReturnFocusToTerminal = parent.onReturnFocusToTerminal
            if !slot.isDocumentLoaded && !slot.webView.isLoading {
                if slot.webView.url == LensSchemeHandler.indexURL {
                    slot.isDocumentLoaded = true
                } else {
                    slot.webView.load(URLRequest(url: LensSchemeHandler.indexURL))
                }
            }
        }

        func syncIfNeeded(force: Bool) {
            guard !crashGuard.isFallbackActive else {
                return
            }
            guard let slot = currentSlot, slot.isDocumentLoaded else {
                return
            }

            // Encoding the payload walks every transcript page and diff patch, so skip it unless
            // the revision, theme, or block changed (SwiftUI calls this on every layout pass).
            let revision = parent.store.webRenderRevision
            let targetBlockId = parent.block?.blockId
            if !force,
                slot.renderNonce != nil,
                slot.lastSyncedRevision == revision,
                slot.lastSyncedThemeID == parent.theme.id,
                slot.lastSyncedBlockId == .some(targetBlockId)
            {
                return
            }

            if force || slot.lastThemeID != parent.theme.id {
                slot.lastThemeID = parent.theme.id
                let validatedVars = LensWebViewPool.validatedCSSVariables(for: parent.theme)
                let scheme = parent.theme.isLight ? "light" : "dark"
                slot.webView.callAsyncJavaScript(
                    "if (typeof window.__rexLensSetTheme === 'function') { window.__rexLensSetTheme(vars, scheme); }",
                    arguments: ["vars": validatedVars, "scheme": scheme],
                    in: nil,
                    in: .page
                ) { _ in }
            }

            guard let json = parent.store.encodeWebPayloadJSON(for: parent.block) else {
                return
            }
            slot.lastSyncedRevision = revision
            slot.lastSyncedThemeID = parent.theme.id
            slot.lastSyncedBlockId = .some(targetBlockId)
            if force || slot.lastRenderedJSON != json || slot.renderedBlockId != targetBlockId
                || slot.renderNonce == nil
            {
                let nonce = UUID().uuidString
                slot.lastRenderedJSON = json
                slot.renderedBlockId = targetBlockId
                slot.renderNonce = nonce
                slot.webView.callAsyncJavaScript(
                    "window.__rexLensRenderNonce = nonce; if (typeof window.__rexLensReceiveJSON === 'function') { window.__rexLensReceiveJSON(json); }",
                    arguments: ["json": json, "nonce": nonce],
                    in: nil,
                    in: .page
                ) { _ in }
            }
        }

        /// Validates that an outbound WebView intent matches the block and render nonce currently
        /// rendered inside the active slot, preventing stale intents from mutating another block.
        static func validatedIntentBlockId(
            rawBody: Any,
            renderedBlockId: String?,
            renderNonce: String?,
            currentBlockId: String?
        ) -> String? {
            guard let currentBlockId, !currentBlockId.isEmpty,
                let renderedBlockId, renderedBlockId == currentBlockId,
                let expectedNonce = renderNonce, !expectedNonce.isEmpty,
                let dict = rawBody as? [String: Any],
                let echoedBlockId = dict["blockId"] as? String,
                echoedBlockId == renderedBlockId,
                let echoedNonce = dict["renderNonce"] as? String,
                echoedNonce == expectedNonce
            else {
                return nil
            }
            return renderedBlockId
        }

        // MARK: WKScriptMessageHandler

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard message.name == LensWebViewPool.intentHandlerName,
                let slot = currentSlot,
                message.webView === slot.webView,
                let intent = LensIntent.decode(from: message.body)
            else {
                return
            }

            if intent == .ready {
                slot.isDocumentLoaded = true
                syncIfNeeded(force: true)
                return
            }

            guard
                let blockId = Self.validatedIntentBlockId(
                    rawBody: message.body,
                    renderedBlockId: slot.renderedBlockId,
                    renderNonce: slot.renderNonce,
                    currentBlockId: parent.block?.blockId
                )
            else {
                return
            }
            parent.store.handleIntent(
                intent,
                for: blockId,
                onJumpToPTY: parent.onJumpToPTY,
                onOpenURL: parent.onOpenURL
            )
        }

        // MARK: WKNavigationDelegate (strict initial-load only — §3.4)

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url,
                navigationAction.targetFrame?.isMainFrame == true,
                url.absoluteString == LensSchemeHandler.indexURL.absoluteString
            else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard currentSlot?.webView === webView else { return }
            currentSlot?.isDocumentLoaded = true
            syncIfNeeded(force: true)
        }

        /// Auto-remounts from native `LensStore` state on WebContent process crash (§3.1),
        /// capped at 2 consecutive auto-remounts per `webRenderRevision` (Security M5).
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard currentSlot?.webView === webView else {
                return
            }
            let revision = parent.store.webRenderRevision
            let blockId = parent.block?.blockId
            guard crashGuard.recordTermination(revision: revision, blockId: blockId) else {
                LensWebViewPool.shared.discardTerminated(webView)
                currentSlot = nil
                parent.store.statusBanner = Self.crashFallbackMessage
                hostView?.showCrashFallback(
                    message: Self.crashFallbackMessage,
                    theme: parent.theme
                )
                return
            }

            let replacement = LensWebViewPool.shared.replaceTerminated(
                webView,
                mediaCache: parent.store.mediaCache,
                theme: parent.theme
            )
            replacement.lastRenderedJSON = nil
            replacement.lastThemeID = nil
            replacement.renderedBlockId = nil
            replacement.renderNonce = nil
            replacement.lastSyncedRevision = nil
            replacement.lastSyncedThemeID = nil
            replacement.lastSyncedBlockId = nil
            bind(replacement)
            hostView?.mount(replacement.webView)
            syncIfNeeded(force: true)
        }

        // MARK: WKUIDelegate (block all popups / dialogs / new windows)

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor () -> Void
        ) {
            completionHandler()
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor (Bool) -> Void
        ) {
            completionHandler(false)
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor (String?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
