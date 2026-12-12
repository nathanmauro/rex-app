import AppKit
import Foundation

/// Approved non-home focus destinations per Mythos §3.3 (invariants F1–F4).
public enum FocusTarget: String, Equatable, Hashable, Sendable {
    case webView
    case quickJump
    case search
    case sheet
    case popover
    case composer
}

/// Minimal descriptor extracted from an `NSEvent` so `FocusCoordinator` can verify real user input
/// without requiring live AppKit window events inside unit tests.
public struct FocusEventSnapshot: Equatable, Sendable {
    public let isUserGesture: Bool
    public let isMouseDown: Bool
    public let ageSeconds: TimeInterval
    public let eventNumber: Int?

    public init(
        isUserGesture: Bool,
        isMouseDown: Bool = false,
        ageSeconds: TimeInterval,
        eventNumber: Int? = nil
    ) {
        self.isUserGesture = isUserGesture
        self.isMouseDown = isMouseDown
        self.ageSeconds = ageSeconds
        self.eventNumber = eventNumber
    }

    @MainActor
    public static func fromCurrentAppEvent(
        systemUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FocusEventSnapshot? {
        guard let event = NSApp?.currentEvent else {
            return nil
        }
        let isMouseDown: Bool
        let gesture: Bool
        let eventNumber: Int?
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            isMouseDown = true
            gesture = true
            eventNumber = event.eventNumber
        case .keyDown:
            isMouseDown = false
            gesture = true
            eventNumber = nil
        default:
            isMouseDown = false
            gesture = false
            eventNumber = nil
        }
        let age = max(0, systemUptime - event.timestamp)
        return FocusEventSnapshot(
            isUserGesture: gesture,
            isMouseDown: isMouseDown,
            ageSeconds: age,
            eventNumber: eventNumber
        )
    }
}

/// Single-use, short-lived authorization minted exclusively from a real mouseDown / keyDown event.
public struct FocusToken: Equatable, Hashable, Sendable {
    public let id: UUID
    public let target: FocusTarget
    public let issuedAt: Date
    public let expiresAt: Date

    public init(id: UUID = UUID(), target: FocusTarget, issuedAt: Date, ttl: TimeInterval) {
        self.id = id
        self.target = target
        self.issuedAt = issuedAt
        self.expiresAt = issuedAt.addingTimeInterval(ttl)
    }

    public func isValid(at now: Date) -> Bool {
        now >= issuedAt && now <= expiresAt
    }
}

/// Enforces Mythos §3.3 focus invariants across the macOS cockpit window:
/// - F1: Active terminal `NSView` is the window's home responder.
/// - F2: Focus leaves home only via a real user mouseDown/keyDown event.
/// - F3: Buttons, tabs, checkboxes, and sidebar rows refuse first responder. `Esc` returns home.
/// - F4: No async code path may steal first responder; every non-home transfer requires a token.
@MainActor
public final class FocusCoordinator {
    public static let defaultTTL: TimeInterval = 0.250
    private static let maxConsumedEventNumbers = 32

    public let ttl: TimeInterval
    private let clock: @MainActor () -> Date
    private let currentEventProvider: @MainActor () -> FocusEventSnapshot?

    public private(set) weak var homeResponder: NSView?
    private var pendingTokens: [FocusTarget: FocusToken] = [:]
    private var consumedEventNumbers: Set<Int> = []
    private var consumedEventOrder: [Int] = []
    public private(set) var lastHomeReturnReason: String?

    public init(
        ttl: TimeInterval = FocusCoordinator.defaultTTL,
        clock: @escaping @MainActor () -> Date = { Date() },
        currentEventProvider: @escaping @MainActor () -> FocusEventSnapshot? = {
            FocusEventSnapshot.fromCurrentAppEvent()
        }
    ) {
        self.ttl = ttl
        self.clock = clock
        self.currentEventProvider = currentEventProvider
    }

    /// Registers the currently visible terminal `NSView` as the window's home responder (F1).
    public func registerHomeResponder(_ view: NSView?) {
        homeResponder = view
    }

    /// Mints a single-use token only when the active AppKit event is a recent user gesture
    /// (`mouseDown` or `keyDown`, age <= `ttl`). For `.webView`, accepts ONLY `mouseDown` events
    /// and rejects any `eventNumber` that has already been consumed.
    @discardableResult
    public func mintTokenFromCurrentEvent(target: FocusTarget) -> FocusToken? {
        pruneExpiredTokens()

        guard let snapshot = currentEventProvider() else {
            return nil
        }
        guard snapshot.isUserGesture else {
            return nil
        }
        if target == .webView, !snapshot.isMouseDown {
            return nil
        }
        guard snapshot.ageSeconds >= 0 && snapshot.ageSeconds <= ttl else {
            return nil
        }
        if let eventNumber = snapshot.eventNumber,
            consumedEventNumbers.contains(eventNumber)
        {
            return nil
        }

        let now = clock()
        let token = FocusToken(target: target, issuedAt: now, ttl: ttl)
        if let eventNumber = snapshot.eventNumber {
            recordConsumedEventNumber(eventNumber)
        }
        pendingTokens[target] = token
        return token
    }

    /// Validates and consumes a pending token for `target` exactly once.
    public func consumeToken(target: FocusTarget) -> Bool {
        let now = clock()
        guard let token = pendingTokens.removeValue(forKey: target) else {
            return false
        }
        return token.isValid(at: now)
    }

    /// Validates and consumes a specific token before transferring first responder to `view` (F4).
    @discardableResult
    public func request(_ view: NSView, target: FocusTarget, token: FocusToken) -> Bool {
        let now = clock()
        guard let stored = pendingTokens[target], stored.id == token.id else {
            return false
        }
        pendingTokens.removeValue(forKey: target)

        guard stored.isValid(at: now) else {
            return false
        }
        guard let window = view.window else {
            return false
        }
        return window.makeFirstResponder(view)
    }

    /// Returns `true` when `LensWebView.becomeFirstResponder()` is allowed to take focus.
    /// Consumes a previously minted single-use `.webView` token; never falls back to `keyDown`
    /// or unverified clicks outside the web view.
    public func canAcceptWebViewFocus() -> Bool {
        consumeToken(target: .webView)
    }

    /// Returns keyboard focus to the registered terminal home responder immediately (F1 / F3).
    @discardableResult
    public func returnFocusHome(reason: String = "unspecified") -> Bool {
        pendingTokens.removeAll()
        lastHomeReturnReason = reason

        guard let home = homeResponder, let window = home.window else {
            return false
        }
        if window.firstResponder === home {
            return true
        }
        return window.makeFirstResponder(home)
    }

    /// Drops any unconsumed tokens (for example on modal dismissal).
    public func clearPendingTokens() {
        pendingTokens.removeAll()
    }

    public func hasValidPendingToken(for target: FocusTarget) -> Bool {
        let now = clock()
        guard let token = pendingTokens[target] else {
            return false
        }
        return token.isValid(at: now)
    }

    private func pruneExpiredTokens() {
        let now = clock()
        pendingTokens = pendingTokens.filter { $0.value.isValid(at: now) }
    }

    private func recordConsumedEventNumber(_ eventNumber: Int) {
        guard consumedEventNumbers.insert(eventNumber).inserted else {
            return
        }
        consumedEventOrder.append(eventNumber)
        while consumedEventOrder.count > Self.maxConsumedEventNumbers {
            let evicted = consumedEventOrder.removeFirst()
            consumedEventNumbers.remove(evicted)
        }
    }
}
