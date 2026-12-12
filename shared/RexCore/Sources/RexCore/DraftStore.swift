import Foundation

/// Persists unsent composer drafts keyed by FULL `block:<uuidv7>` IDs.
/// Invariant #1: never truncate UUIDv7 prefixes.
/// Invariant #3: unsent drafts stay local and are NEVER auto-sent on reconnect.
public final class DraftStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let queue = DispatchQueue(label: "dev.nathan.rex.draftstore")

    /// Tracks whether any automatic send is permitted on reconnect (always `false` by invariant).
    public let autoSendOnReconnect = false

    public init(
        defaults: UserDefaults = .standard,
        storageKey: String = "dev.nathan.rex.composerDrafts.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    public func draft(for blockId: String) -> String {
        queue.sync {
            let map = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
            return map[blockId] ?? ""
        }
    }

    public func setDraft(_ text: String, for blockId: String) {
        queue.sync {
            var map = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
            if text.isEmpty {
                map.removeValue(forKey: blockId)
            } else {
                map[blockId] = text
            }
            defaults.set(map, forKey: storageKey)
        }
    }

    public func clearDraft(for blockId: String) {
        setDraft("", for: blockId)
    }

    public func allDrafts() -> [String: String] {
        queue.sync {
            defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
        }
    }

    public func clearAll() {
        queue.sync {
            defaults.removeObject(forKey: storageKey)
        }
    }
}
