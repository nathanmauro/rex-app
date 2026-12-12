import Foundation

public struct LaunchConfig: Equatable, Sendable {
    public var route: String?
    public var blockId: String?
    public var tab: DetailTab?
    public var filter: PulseStateFilter?
    public var agents: Set<AgentKind>
    public var sessionId: String?
    public var query: String?
    public var theme: RexThemeID?
    public var bridgeURL: String?
    public var demoFlag: Bool
    public var voiceSheetOpen: Bool?

    public init(
        route: String? = nil,
        blockId: String? = nil,
        tab: DetailTab? = nil,
        filter: PulseStateFilter? = nil,
        agents: Set<AgentKind> = [],
        sessionId: String? = nil,
        query: String? = nil,
        theme: RexThemeID? = nil,
        bridgeURL: String? = nil,
        demoFlag: Bool = false,
        voiceSheetOpen: Bool? = nil
    ) {
        self.route = route
        self.blockId = blockId
        self.tab = tab
        self.filter = filter
        self.agents = agents
        self.sessionId = sessionId
        self.query = query
        self.theme = theme
        self.bridgeURL = bridgeURL
        self.demoFlag = demoFlag
        self.voiceSheetOpen = voiceSheetOpen
    }

    public static func parse(arguments: [String] = ProcessInfo.processInfo.arguments)
        -> LaunchConfig
    {
        var config = LaunchConfig()
        var i = 1

        func nextValue() -> String? {
            guard i + 1 < arguments.count else { return nil }
            let candidate = arguments[i + 1]
            if candidate.hasPrefix("-rex-") {
                return nil
            }
            i += 1
            return candidate
        }

        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "-rex-route":
                config.route = nextValue()?.lowercased()
            case "-rex-block-id":
                config.blockId = nextValue()?.removingPercentEncoding
            case "-rex-tab":
                if let val = nextValue()?.lowercased() {
                    config.tab = DetailTab(rawValue: val)
                }
            case "-rex-filter":
                if let val = nextValue()?.lowercased() {
                    config.filter = PulseStateFilter(rawValue: val)
                }
            case "-rex-agent":
                if let val = nextValue()?.lowercased() {
                    for part in val.split(separator: ",") {
                        if let agent = AgentKind(
                            rawValue: String(part).trimmingCharacters(in: .whitespaces))
                        {
                            config.agents.insert(agent)
                        }
                    }
                }
            case "-rex-session-id":
                config.sessionId = nextValue()?.removingPercentEncoding
            case "-rex-query":
                config.query = nextValue()
            case "-rex-theme":
                if let val = nextValue() {
                    config.theme = RexThemeID(flexible: val)
                }
            case "-rex-bridge-url":
                config.bridgeURL = nextValue()
            case "-rex-demo":
                if let val = nextValue()?.lowercased() {
                    config.demoFlag = val == "yes" || val == "1" || val == "true"
                } else {
                    config.demoFlag = true
                }
            case "-rex-voice-sheet":
                if let val = nextValue()?.lowercased() {
                    if val == "open" || val == "yes" || val == "1" || val == "true" {
                        config.voiceSheetOpen = true
                    } else if val == "closed" || val == "no" || val == "0" || val == "false" {
                        config.voiceSheetOpen = false
                    }
                }
            default:
                break
            }
            i += 1
        }
        return config
    }
}
