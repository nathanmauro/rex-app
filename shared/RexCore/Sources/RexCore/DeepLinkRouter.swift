import Foundation

public enum SettingsSection: String, CaseIterable, Hashable, Sendable {
    case hosts
    case theme
    case voice
}

public enum DeepLinkAction: Equatable, Sendable {
    case pulse(filter: PulseStateFilter?, agents: Set<AgentKind>, sessionId: String?)
    case spaces(sessionId: String?)
    case session(blockId: String, tab: DetailTab?)
    case search(query: String, scope: SearchScope)
    /// Opens the Voice Sheet UI ONLY — MUST never auto-start LiveKit or claim `bosun.active`.
    case voice(mode: VoiceMode?, blockId: String?)
    case settings(section: SettingsSection?)
    case theme(id: RexThemeID, next: String?)
    case demo(bridgeURL: String?)
}

public enum DeepLinkRouter {
    public static func parse(_ url: URL) -> DeepLinkAction? {
        guard url.scheme?.lowercased() == "rexapp" else {
            return nil
        }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let host = (comps?.host ?? url.host ?? "").lowercased()
        let rawPath = comps?.percentEncodedPath ?? url.path
        let trimmedPath = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
        let decodedPath = trimmedPath.removingPercentEncoding ?? trimmedPath

        var queryMap: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            if let value = item.value {
                queryMap[item.name.lowercased()] = value
            }
        }

        switch host {
        case "pulse", "":
            let filter = queryMap["filter"].flatMap { PulseStateFilter(rawValue: $0.lowercased()) }
            var agents: Set<AgentKind> = []
            if let rawAgent = queryMap["agent"] {
                for part in rawAgent.lowercased().split(separator: ",") {
                    if let kind = AgentKind(
                        rawValue: String(part).trimmingCharacters(in: .whitespaces))
                    {
                        agents.insert(kind)
                    }
                }
            }
            let sessionId = queryMap["session"]?.removingPercentEncoding
            return .pulse(filter: filter, agents: agents, sessionId: sessionId)

        case "spaces":
            let sessionId = queryMap["session"]?.removingPercentEncoding
            return .spaces(sessionId: sessionId)

        case "session":
            guard !decodedPath.isEmpty else {
                return nil
            }
            let tab = queryMap["tab"].flatMap { DetailTab(rawValue: $0.lowercased()) }
            return .session(blockId: decodedPath, tab: tab)

        case "search":
            let q = queryMap["q"] ?? ""
            let scope = queryMap["scope"].flatMap { SearchScope(rawValue: $0.lowercased()) } ?? .all
            return .search(query: q, scope: scope)

        case "voice":
            let mode = queryMap["mode"].flatMap { VoiceMode(rawValue: $0.lowercased()) }
            let blockId = queryMap["block"]?.removingPercentEncoding
            return .voice(mode: mode, blockId: blockId)

        case "settings":
            let section = queryMap["section"].flatMap { SettingsSection(rawValue: $0.lowercased()) }
            return .settings(section: section)

        case "theme":
            // Handle `rexapp://theme/oled?next=pulse` or `rexapp://theme/oled&next=pulse`.
            let parts = decodedPath.split(separator: "&", maxSplits: 1)
            let themeToken = String(parts.first ?? "")
            var nextRoute = queryMap["next"]
            if nextRoute == nil, parts.count == 2, parts[1].hasPrefix("next=") {
                nextRoute = String(parts[1].dropFirst(5))
            }
            guard let id = RexThemeID(flexible: themeToken) else {
                return nil
            }
            return .theme(id: id, next: nextRoute)

        case "demo":
            return .demo(bridgeURL: queryMap["bridge"])

        default:
            return nil
        }
    }
}
