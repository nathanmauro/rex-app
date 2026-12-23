import AppKit
import Foundation

/// External editor / viewer destinations launched from the `Lineage ▾` popover and context menus.
public enum PreferredEditor: String, CaseIterable, Codable, Identifiable, Sendable {
    case zed
    case zedPreview = "zed-preview"
    case vscode
    case cursor
    case finder
    case terminal

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zed: "Zed"
        case .zedPreview: "Zed Preview"
        case .vscode: "VS Code"
        case .cursor: "Cursor"
        case .finder: "Finder"
        case .terminal: "Terminal"
        }
    }

    public var symbolName: String {
        switch self {
        case .zed, .zedPreview: "chevron.left.forwardslash.chevron.right"
        case .vscode: "curlybraces"
        case .cursor: "cursorarrow.rays"
        case .finder: "folder"
        case .terminal: "apple.terminal"
        }
    }

    public var bundleIdentifiers: [String] {
        switch self {
        case .zed:
            ["dev.zed.Zed"]
        case .zedPreview:
            ["dev.zed.Zed-Preview"]
        case .vscode:
            ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]
        case .cursor:
            ["com.todesktop.230313mzl4w4u92"]
        case .finder:
            ["com.apple.finder"]
        case .terminal:
            ["com.apple.Terminal"]
        }
    }

    @MainActor
    public var applicationURL: URL? {
        for bundleId in bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                return url
            }
        }
        return nil
    }

    @MainActor
    @discardableResult
    public func openDirectory(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        let targetURL = URL(fileURLWithPath: expanded)

        if self == .finder {
            return Self.revealDirectory(expanded)
        }

        guard let appURL = applicationURL else {
            return NSWorkspace.shared.open(targetURL)
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([targetURL], withApplicationAt: appURL, configuration: config)
        return true
    }

    @MainActor
    @discardableResult
    public static func revealDirectory(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
    }

    @MainActor
    public static func copyToPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}
