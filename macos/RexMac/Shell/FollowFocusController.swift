import AppKit
import Foundation
import RexCore

/// Follows external Rex.app or Herdr/Sheprd pane focus without polling when inactive and without
/// ever issuing focus RPCs or mutating PTY ownership intent (Mythos §4).
@MainActor
public final class FollowFocusController {
    public enum FrontmostApp: Equatable, Sendable {
        case rex
        case herdr
        case cockpit
        case other

        public var backendName: String? {
            switch self {
            case .rex: "rex"
            case .herdr: "herdr"
            case .cockpit, .other: nil
            }
        }
    }

    public static let defaultDebounce: Duration = .milliseconds(120)

    public private(set) var isEnabled: Bool = false
    public private(set) var isWindowVisible: Bool = true
    public private(set) var frontmostApp: FrontmostApp = .cockpit
    public private(set) var subscribedBackends: [String] = []
    public private(set) var lastSeq: Int = 0

    private let notificationCenter: NotificationCenter?
    private let debounce: Duration
    private let onSubscribe: @Sendable ([String]) async -> Void
    private let onUnsubscribe: @Sendable () async -> Void
    private let onSelectBlock: @MainActor (String) -> Void

    private var activationObserver: NSObjectProtocol?
    private var latestFocus: ActiveFocusState?
    private var debounceTask: Task<Void, Never>?
    private var subscriptionLane: Task<Void, Never>?

    public init(
        notificationCenter: NotificationCenter? = NSWorkspace.shared.notificationCenter,
        debounce: Duration = FollowFocusController.defaultDebounce,
        initialBundleIdentifier: String? = nil,
        onSubscribe: @escaping @Sendable ([String]) async -> Void,
        onUnsubscribe: @escaping @Sendable () async -> Void,
        onSelectBlock: @escaping @MainActor (String) -> Void
    ) {
        self.notificationCenter = notificationCenter
        self.debounce = debounce
        self.frontmostApp = Self.classify(bundleIdentifier: initialBundleIdentifier)
        self.onSubscribe = onSubscribe
        self.onUnsubscribe = onUnsubscribe
        self.onSelectBlock = onSelectBlock
    }

    public static func classify(bundleIdentifier: String?) -> FrontmostApp {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else {
            return .other
        }
        let lower = raw.lowercased()
        if lower == "com.superlogical.rex" {
            return .rex
        }
        if lower == "dev.nathan.rex.mac" || lower.hasPrefix("dev.nathan.rex.mac.") {
            return .cockpit
        }
        if lower.contains("sheprd") || lower.contains("herdr") {
            return .herdr
        }
        return .other
    }

    public func start(currentBundleIdentifier: String? = nil) {
        guard activationObserver == nil else {
            return
        }
        let resolvedBundleId =
            currentBundleIdentifier ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        frontmostApp = Self.classify(bundleIdentifier: resolvedBundleId)

        if let notificationCenter {
            activationObserver = notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app =
                    note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let bundleId = app?.bundleIdentifier
                MainActor.assumeIsolated {
                    self?.handleActivatedBundleIdentifier(bundleId)
                }
            }
        }
        reconcileSubscription()
    }

    public func stop() {
        if let token = activationObserver {
            notificationCenter?.removeObserver(token)
            activationObserver = nil
        }
        debounceTask?.cancel()
        debounceTask = nil
        if !subscribedBackends.isEmpty {
            subscribedBackends = []
            enqueueSubscription { [onUnsubscribe] in
                await onUnsubscribe()
            }
        }
    }

    public func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else {
            return
        }
        isEnabled = enabled
        if !enabled {
            debounceTask?.cancel()
            debounceTask = nil
        }
        reconcileSubscription()
        if enabled {
            evaluateCachedFocus()
        }
    }

    public func setWindowVisible(_ visible: Bool) {
        guard isWindowVisible != visible else {
            return
        }
        isWindowVisible = visible
        if !visible {
            debounceTask?.cancel()
            debounceTask = nil
        }
        reconcileSubscription()
        if visible {
            evaluateCachedFocus()
        }
    }

    public func handleActivatedBundleIdentifier(_ bundleIdentifier: String?) {
        let next = Self.classify(bundleIdentifier: bundleIdentifier)
        guard frontmostApp != next else {
            return
        }
        frontmostApp = next
        debounceTask?.cancel()
        debounceTask = nil
        reconcileSubscription()
        evaluateCachedFocus()
    }

    /// Resets sequence deduplication after a bridge restart or transport swap.
    public func resetSequence() {
        lastSeq = 0
        latestFocus = nil
        debounceTask?.cancel()
        debounceTask = nil
    }

    public func handleFocusChanged(_ focus: ActiveFocusState) {
        guard focus.seq > lastSeq else {
            return
        }
        lastSeq = focus.seq
        latestFocus = focus

        guard isEnabled,
            isWindowVisible,
            let activeBackend = frontmostApp.backendName
        else {
            return
        }
        if let reportedBackend = focus.backend, reportedBackend != activeBackend {
            return
        }
        guard let targetBlockId = focus.byBackend[activeBackend], !targetBlockId.isEmpty else {
            return
        }
        scheduleSelection(blockId: targetBlockId, activeBackend: activeBackend)
    }

    private func evaluateCachedFocus() {
        guard isEnabled,
            isWindowVisible,
            let activeBackend = frontmostApp.backendName,
            let targetBlockId = latestFocus?.byBackend[activeBackend],
            !targetBlockId.isEmpty
        else {
            return
        }
        scheduleSelection(blockId: targetBlockId, activeBackend: activeBackend)
    }

    private func scheduleSelection(blockId targetBlockId: String, activeBackend: String) {
        debounceTask?.cancel()
        let delay = debounce
        debounceTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard let self,
                !Task.isCancelled,
                self.isEnabled,
                self.isWindowVisible,
                self.frontmostApp.backendName == activeBackend
            else {
                return
            }
            self.onSelectBlock(targetBlockId)
        }
    }

    /// Re-issues the current focus subscription (e.g. after switching transports).
    public func resendSubscriptionIfNeeded() {
        let current = subscribedBackends
        guard !current.isEmpty else {
            return
        }
        enqueueSubscription { [onSubscribe] in
            await onSubscribe(current)
        }
    }

    func drainPendingSubscriptions() async {
        while let lane = subscriptionLane {
            await lane.value
            if subscriptionLane == lane {
                return
            }
        }
    }

    private func reconcileSubscription() {
        let desired: [String]
        if isEnabled, isWindowVisible, let backend = frontmostApp.backendName {
            desired = [backend]
        } else {
            desired = []
        }
        guard desired != subscribedBackends else {
            return
        }
        subscribedBackends = desired
        if desired.isEmpty {
            enqueueSubscription { [onUnsubscribe] in
                await onUnsubscribe()
            }
        } else {
            enqueueSubscription { [onSubscribe] in
                await onSubscribe(desired)
            }
        }
    }

    private func enqueueSubscription(_ work: @escaping @Sendable () async -> Void) {
        let previous = subscriptionLane
        subscriptionLane = Task { @MainActor in
            await previous?.value
            await work()
        }
    }
}
