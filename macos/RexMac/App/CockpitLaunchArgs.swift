import CoreGraphics
import Foundation
import RexCore

/// Identifies one of the five built-in Lens Rack slots from the shell side.
/// Prefixed `Shell` to stay symbol-disjoint from `mac-lens`'s `BuiltinLensKind` until merge.
public enum ShellLensKind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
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

    public var symbolName: String {
        switch self {
        case .changes: "doc.text.magnifyingglass"
        case .lineage: "point.3.connected.trianglepath.dotted"
        case .transcript: "text.bubble"
        case .commands: "terminal"
        case .bosun: "waveform"
        }
    }

    public var shortDescription: String {
        switch self {
        case .changes: "Branch and working-tree accordion diffs"
        case .lineage: "Workflow phases, verdicts, and previous epochs"
        case .transcript: "Windowed markdown transcript and inline screenshots"
        case .commands: "Executed shell commands, exit codes, and output"
        case .bosun: "LiveKit voice captions, mode, and guarded controls"
        }
    }

    public init?(flexible raw: String) {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "changes", "diff", "git":
            self = .changes
        case "lineage", "agents", "workflow":
            self = .lineage
        case "transcript", "stream", "chat":
            self = .transcript
        case "commands", "cmd", "inspect":
            self = .commands
        case "bosun", "voice":
            self = .bosun
        default:
            return nil
        }
    }
}

/// Shell-side tab descriptor for the Lens Rack seam.
public enum ShellLensTab: Hashable, Identifiable, Codable, Sendable {
    case builtin(ShellLensKind)
    case epoch(epochId: String, title: String, source: String)

    public var id: String {
        switch self {
        case .builtin(let kind):
            return "builtin:\(kind.rawValue)"
        case .epoch(let epochId, _, _):
            return "epoch:\(epochId)"
        }
    }

    public var title: String {
        switch self {
        case .builtin(let kind):
            return kind.title
        case .epoch(_, let title, _):
            return title
        }
    }

    public var symbolName: String {
        switch self {
        case .builtin(let kind):
            return kind.symbolName
        case .epoch:
            return "cpu"
        }
    }

    public var builtinKind: ShellLensKind? {
        if case .builtin(let kind) = self {
            return kind
        }
        return nil
    }
}

/// Combines shared `LaunchConfig` parsing with macOS cockpit-specific launch flags.
public struct CockpitLaunchArgs: Equatable, Sendable {
    public var base: LaunchConfig
    public var lens: ShellLensKind?
    public var expandLens: Bool?
    public var sidebarCollapsed: Bool?
    public var sidecarMode: Bool?
    public var windowSize: CGSize?

    public init(
        base: LaunchConfig = LaunchConfig(),
        lens: ShellLensKind? = nil,
        expandLens: Bool? = nil,
        sidebarCollapsed: Bool? = nil,
        sidecarMode: Bool? = nil,
        windowSize: CGSize? = nil
    ) {
        self.base = base
        self.lens = lens
        self.expandLens = expandLens
        self.sidebarCollapsed = sidebarCollapsed
        self.sidecarMode = sidecarMode
        self.windowSize = windowSize
    }

    public var isDemo: Bool {
        base.demoFlag
    }

    public var bridgeURL: String? {
        base.bridgeURL
    }

    public var theme: RexThemeID? {
        base.theme
    }

    public var blockId: String? {
        base.blockId
    }

    public var voiceSheetOpen: Bool? {
        base.voiceSheetOpen
    }

    public static func parse(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> CockpitLaunchArgs {
        var result = CockpitLaunchArgs(base: LaunchConfig.parse(arguments: arguments))

        var i = 1
        func nextValue() -> String? {
            guard i + 1 < arguments.count else {
                return nil
            }
            let candidate = arguments[i + 1]
            if candidate.hasPrefix("-rex-") || candidate.hasPrefix("--") {
                return nil
            }
            i += 1
            return candidate
        }

        func parseBool(_ raw: String?) -> Bool {
            guard let normalized = raw?.lowercased() else {
                return true
            }
            return normalized == "yes" || normalized == "1" || normalized == "true"
        }

        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--demo":
                result.base.demoFlag = true
            case "-rex-lens":
                if let raw = nextValue() {
                    result.lens = ShellLensKind(flexible: raw)
                }
            case "-rex-expand":
                result.expandLens = parseBool(nextValue())
            case "-rex-sidecar":
                result.sidecarMode = parseBool(nextValue())
            case "-rex-sidebar":
                if let raw = nextValue()?.lowercased() {
                    if raw == "closed" || raw == "hidden" || raw == "collapsed" {
                        result.sidebarCollapsed = true
                    } else if raw == "open" || raw == "visible" {
                        result.sidebarCollapsed = false
                    }
                }
            case "-rex-window-size":
                if let raw = nextValue() {
                    let parts = raw.lowercased().split(separator: "x")
                    if parts.count == 2,
                        let w = Double(parts[0]),
                        let h = Double(parts[1]),
                        w.isFinite, h.isFinite, w > 0, h > 0
                    {
                        result.windowSize = CGSize(width: w, height: h)
                    }
                }
            default:
                break
            }
            i += 1
        }

        return result
    }
}
