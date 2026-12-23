import AppKit
import RexCore
import SwiftUI

@MainActor
final class RexMacAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenURLs: (([URL]) -> Void)?
    /// Captured from the scene once it appears; reopens the cockpit after its window closed.
    var openCockpitWindow: (() -> Void)?

    func application(_ application: NSApplication, open urls: [URL]) {
        onOpenURLs?(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock click with no visible window: bring the cockpit back instead of idling windowless.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else {
            return true
        }
        if let window = sender.windows.first(where: Self.isCockpitWindow) {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            openCockpitWindow?()
        }
        return false
    }

    private static func isCockpitWindow(_ window: NSWindow) -> Bool {
        let identifier = window.identifier?.rawValue ?? ""
        return identifier.hasPrefix(CockpitWindowID.live) && window.canBecomeMain
    }
}

/// Scene ids. Demo launches use their own id so their frame autosave (`NSWindow Frame <id>`)
/// never overwrites the live window's frame.
enum CockpitWindowID {
    static let live = "cockpit"
    static let demo = "cockpit-demo"
}

@main
struct RexMacApp: App {
    static let windowTitle = "Rex Cockpit"
    static let settingsSize = CGSize(width: 560, height: 620)

    @NSApplicationDelegateAdaptor(RexMacAppDelegate.self) private var appDelegate
    @State private var store: CockpitStore
    private let windowID: String
    private let initialWindowSize: CGSize?

    init() {
        // Prevent AppKit persistent-state recovery from reopening this single-window app with zero
        // windows after a SIGTERM or closed-window exit (live bounds persist via frame autosave).
        UserDefaults.standard.register(defaults: [
            "ApplePersistenceIgnoreState": true,
            "NSQuitAlwaysKeepsWindows": false,
        ])
        var args = CockpitLaunchArgs.parse()
        // Never allow the XCTest host process to touch live `server.sock` or `:7460`.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            args.base.demoFlag = true
        }
        windowID = args.isDemo ? CockpitWindowID.demo : CockpitWindowID.live
        initialWindowSize = args.windowSize
        _store = State(initialValue: CockpitStore(launchArgs: args))
    }

    var body: some Scene {
        Window(Self.windowTitle, id: windowID) {
            CockpitWindowView(store: store, initialWindowSize: initialWindowSize)
                .frame(
                    minWidth: store.windowMinWidth,
                    minHeight: CockpitLayout.windowMinHeight
                )
                .background(
                    OpenWindowCapture(windowID: windowID) { open in
                        appDelegate.openCockpitWindow = open
                    }
                )
                .onAppear {
                    appDelegate.onOpenURLs = { urls in
                        for url in urls {
                            store.handleDeepLink(url)
                        }
                    }
                }
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(
            width: max(
                store.windowMinWidth,
                initialWindowSize?.width ?? CockpitLayout.defaultWindowWidth
            ),
            height: max(
                CockpitLayout.windowMinHeight,
                initialWindowSize?.height ?? CockpitLayout.defaultWindowHeight
            )
        )
        // A single-window app must never come back windowless because restoration remembered
        // the window as closed.
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commands {
            CockpitCommands(store: store)
        }

        Settings {
            SettingsView(store: store, showCloseButton: false)
                .frame(width: Self.settingsSize.width, height: Self.settingsSize.height)
                .preferredColorScheme(store.theme.isLight ? .light : .dark)
        }
    }
}

/// Hands the scene's `openWindow` action to the app delegate for Dock reopen.
private struct OpenWindowCapture: View {
    let windowID: String
    let onCapture: (@escaping () -> Void) -> Void

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                let action = openWindow
                let id = windowID
                onCapture {
                    action(id: id)
                }
            }
    }
}
