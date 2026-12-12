import Foundation

/// Built-in inspector lenses hosted by `LensRackView`.
public enum BuiltinLensKind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case changes
    case lineage
    case transcript
    case commands
    case bosun

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .changes: "Changes"
        case .lineage: "Lineage"
        case .transcript: "Transcript"
        case .commands: "Commands"
        case .bosun: "Bosun"
        }
    }

    public var systemImage: String {
        switch self {
        case .changes: "doc.badge.plus"
        case .lineage: "point.3.connected.trianglepath.dotted"
        case .transcript: "text.bubble"
        case .commands: "terminal"
        case .bosun: "waveform"
        }
    }

    public var shortDescription: String {
        switch self {
        case .changes: "Branch & working git diff with syntax highlight and viewed checkmarks."
        case .lineage: "Workflow phases, verdicts, subagents, and prior session epochs."
        case .transcript: "Virtualised conversation history with tool output and inline images."
        case .commands: "Filterable shell command log with exit codes and PTY jump."
        case .bosun: "Voice room status, explicit connect, mode attach, and live captions."
        }
    }

    /// True when rendered inside the sandboxed `WKWebView` engine (§3.1).
    public var usesWebView: Bool {
        switch self {
        case .changes, .transcript: true
        case .lineage, .commands, .bosun: false
        }
    }
}

/// A tab inside a block's lens rack: either one of the 5 built-ins or a pinned workflow/subagent
/// stage transcript (`[verify:plays ×]`).
public enum LensTab: Identifiable, Hashable, Codable, Sendable {
    case builtin(BuiltinLensKind)
    case stage(agentId: String, label: String, verdict: String?, phaseTitle: String?)

    public var id: String {
        switch self {
        case .builtin(let kind):
            return "builtin:\(kind.rawValue)"
        case .stage(let agentId, _, _, _):
            return "stage:\(agentId)"
        }
    }

    public var title: String {
        switch self {
        case .builtin(let kind):
            return kind.title
        case .stage(_, let label, _, _):
            return label
        }
    }

    public var systemImage: String {
        switch self {
        case .builtin(let kind):
            return kind.systemImage
        case .stage:
            return "sparkles.rectangle.stack"
        }
    }

    public var usesWebView: Bool {
        switch self {
        case .builtin(let kind):
            return kind.usesWebView
        case .stage:
            return true
        }
    }

    public var isStage: Bool {
        if case .stage = self { return true }
        return false
    }

    public var stageVerdict: String? {
        if case .stage(_, _, let verdict, _) = self { return verdict }
        return nil
    }

    public var stageAgentId: String? {
        if case .stage(let agentId, _, _, _) = self { return agentId }
        return nil
    }

    public static let defaultTabs: [LensTab] = [
        .builtin(.lineage),
        .builtin(.changes),
        .builtin(.transcript),
    ]
}

// MARK: - Diff State

public enum LensDiffMode: String, CaseIterable, Codable, Hashable, Sendable {
    case working
    case branch

    public var label: String {
        switch self {
        case .working: "Working"
        case .branch: "Branch"
        }
    }
}

public struct LensDiffState: Equatable, Codable, Sendable {
    public var mode: LensDiffMode
    public var selectedBase: String
    public var splitView: Bool
    public var filterQuery: String
    public var expandAll: Bool

    public init(
        mode: LensDiffMode = .branch,
        selectedBase: String = "origin/main",
        splitView: Bool = false,
        filterQuery: String = "",
        expandAll: Bool = true
    ) {
        self.mode = mode
        self.selectedBase = selectedBase
        self.splitView = splitView
        self.filterQuery = filterQuery
        self.expandAll = expandAll
    }
}

// MARK: - Strict Outbound WebView Intents (§3.4)

/// Every message emitted by `macos/RexMac/Lens/web/lens.js` via `window.webkit.messageHandlers.lensIntent`
/// is decoded strictly into one of these cases; anything unknown or malformed is dropped silently.
public enum LensIntent: Equatable, Sendable {
    case ready
    case openMedia(mediaId: String, label: String?)
    case copyText(text: String)
    case jumpPty(turnId: String)
    case openStage(agentId: String, label: String?)
    case loadOlder(before: String?)
    case loadNewer
    case loadOverflowText(mediaId: String, targetId: String)
    case toggleViewed(fileId: String, patchHash: String, viewed: Bool)
    case setDiffMode(LensDiffMode)
    case setDiffBase(String)
    case refreshDiff
    case setDiffSplit(Bool)
    case setExpandAll(Bool)
    case setDiffFilter(String)
    case openLink(URL)

    private static let maxCopyBytes = 512 * 1024
    private static let maxIDLength = 256
    private static let maxFilterLength = 256

    public static func decode(from rawBody: Any) -> LensIntent? {
        guard let dict = rawBody as? [String: Any],
            let kind = dict["type"] as? String
        else {
            return nil
        }

        switch kind {
        case "ready":
            return .ready

        case "openMedia":
            guard let mediaId = boundedString(dict["mediaId"], max: maxIDLength),
                isSafeOpaqueID(mediaId)
            else {
                return nil
            }
            let label = optionalBoundedString(dict["label"], max: 256)
            return .openMedia(mediaId: mediaId, label: label)

        case "copyText":
            guard let text = dict["text"] as? String,
                text.utf8.count <= maxCopyBytes
            else {
                return nil
            }
            return .copyText(text: text)

        case "jumpPty":
            guard let turnId = boundedString(dict["turnId"], max: maxIDLength) else {
                return nil
            }
            return .jumpPty(turnId: turnId)

        case "openStage":
            guard let agentId = boundedString(dict["agentId"], max: maxIDLength),
                isSafeOpaqueID(agentId)
            else {
                return nil
            }
            let label = optionalBoundedString(dict["label"], max: 128)
            return .openStage(agentId: agentId, label: label)

        case "loadOlder":
            let before = optionalBoundedString(dict["before"], max: maxIDLength)
            return .loadOlder(before: before)

        case "loadNewer":
            return .loadNewer

        case "loadOverflowText":
            guard let mediaId = boundedString(dict["mediaId"], max: maxIDLength),
                isSafeOpaqueID(mediaId),
                let targetId = boundedString(dict["targetId"], max: maxIDLength)
            else {
                return nil
            }
            return .loadOverflowText(mediaId: mediaId, targetId: targetId)

        case "toggleViewed":
            guard let fileId = boundedString(dict["fileId"], max: 512),
                let patchHash = boundedString(dict["patchHash"], max: 128),
                let viewed = strictBool(dict["viewed"])
            else {
                return nil
            }
            return .toggleViewed(fileId: fileId, patchHash: patchHash, viewed: viewed)

        case "setDiffMode":
            guard let raw = dict["mode"] as? String,
                let mode = LensDiffMode(rawValue: raw)
            else {
                return nil
            }
            return .setDiffMode(mode)

        case "setDiffBase":
            guard let base = boundedString(dict["base"], max: 128),
                !base.hasPrefix("-"),
                !base.contains("\0")
            else {
                return nil
            }
            return .setDiffBase(base)

        case "refreshDiff":
            return .refreshDiff

        case "setDiffSplit":
            guard let split = strictBool(dict["split"]) else {
                return nil
            }
            return .setDiffSplit(split)

        case "setExpandAll":
            guard let expand = strictBool(dict["expand"]) else {
                return nil
            }
            return .setExpandAll(expand)

        case "setDiffFilter":
            guard let query = dict["query"] as? String,
                query.count <= maxFilterLength
            else {
                return nil
            }
            return .setDiffFilter(query)

        case "openLink":
            guard let rawURL = boundedString(dict["url"], max: 4096),
                let url = URL(string: rawURL),
                let scheme = url.scheme?.lowercased(),
                scheme == "http" || scheme == "https",
                url.host != nil
            else {
                return nil
            }
            return .openLink(url)

        default:
            return nil
        }
    }

    private static func boundedString(_ value: Any?, max: Int) -> String? {
        guard let str = value as? String, !str.isEmpty, str.count <= max else {
            return nil
        }
        return str
    }

    private static func optionalBoundedString(_ value: Any?, max: Int) -> String? {
        guard let str = value as? String, !str.isEmpty else {
            return nil
        }
        return str.count <= max ? str : String(str.prefix(max))
    }

    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) == CFBooleanGetTypeID()
        else {
            return nil
        }
        return number.boolValue
    }

    private static func isSafeOpaqueID(_ value: String) -> Bool {
        !value.contains("/") && !value.contains("\\") && !value.contains("..")
            && !value.contains("\0")
    }
}

// MARK: - Formatting Helpers

public enum LensFormatting {
    public static func duration(_ ms: Int?) -> String? {
        guard let ms, ms >= 0 else {
            return nil
        }
        if ms < 1000 {
            return "\(ms)ms"
        }
        let totalSeconds = ms / 1000
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes < 60 {
            return seconds == 0 ? "\(minutes)m" : "\(minutes)m \(seconds)s"
        }
        let hours = Double(totalSeconds) / 3600.0
        return String(format: "%.1fh", hours)
    }

    public static func tokenCount(_ count: Int?) -> String? {
        guard let count, count >= 0 else {
            return nil
        }
        if count < 1_000 {
            return "\(count) tok"
        }
        if count < 1_000_000 {
            let k = Double(count) / 1_000.0
            return k >= 100 ? "\(Int(k.rounded()))k tok" : String(format: "%.1fk tok", k)
        }
        return String(format: "%.2fM tok", Double(count) / 1_000_000.0)
    }

    public static func providerMonogram(for sourceOrAgentId: String) -> String {
        let lower = sourceOrAgentId.lowercased()
        if lower.hasPrefix("x.") || lower.contains("codex") || lower.contains("gpt") {
            return "X"
        }
        if lower.hasPrefix("g.") || lower.contains("agy") || lower.contains("gemini") {
            return "A"
        }
        if lower.contains("shell") {
            return ">_"
        }
        return "C"
    }

    /// Classifies open-string workflow status/verdict into a visual severity bucket.
    public enum VerdictTone: Equatable, Sendable {
        case pass
        case warning
        case running
        case failure
        case neutral
    }

    public static func verdictTone(status: String, verdict: String?) -> VerdictTone {
        let v = (verdict ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let s = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if s == "running" || s == "in_progress" || v == "running" {
            return .running
        }
        if v.contains("fail") || v.contains("reject") || v.contains("error") || v == "blocked"
            || s == "failed" || s == "killed" || s == "error"
        {
            return .failure
        }
        if v.contains("defect") || v.contains("warn") || v.contains("partial") || s == "stale" {
            return .warning
        }
        if v == "pass" || v == "done" || v == "ok" || v == "true" || v == "mergeable"
            || s == "done" || s == "completed" || s == "cached"
        {
            return .pass
        }
        return .neutral
    }

    /// Stable non-cryptographic 64-bit FNV-1a fallback hash used ONLY when the bridge omits
    /// `DiffFile.patchHash` (e.g. legacy unextended diff payloads).
    public static func stableFallbackPatchHash(_ patch: String) -> String {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in patch.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return String(format: "fnv64:%016llx", hash)
    }
}
