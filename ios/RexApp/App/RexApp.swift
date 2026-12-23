import SwiftUI

@main
struct RexApp: App {
    @State private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        SwiftUI.WindowGroup {
            RootView(store: store)
                .environment(\.rexTheme, store.theme)
                .preferredColorScheme(store.theme.isLight ? .light : .dark)
                .tint(store.theme.accent)
                .onAppear {
                    store.startIfNeeded()
                }
                .onOpenURL { url in
                    store.handleDeepLink(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    store.handleScenePhase(newPhase)
                }
        }
        .commands {
            CommandMenu("Rex") {
                Button("Search Sessions & Transcripts") {
                    store.showSearchSheet = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Next Attention Pane") {
                    store.jumpToNextAttention()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Divider()

                Button("Stream Tab") {
                    store.selectTab(.stream)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("Terminal Tab") {
                    store.selectTab(.terminal)
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("Inspect Tab") {
                    store.selectTab(.inspect)
                }
                .keyboardShortcut("3", modifiers: .command)

                Divider()

                Button("Interrupt Active Pane (^C)") {
                    if let bid = store.currentDisplayBlock?.blockId {
                        Task { await store.sendNamedKey(blockId: bid, key: .ctrlC) }
                    }
                }
                .keyboardShortcut(".", modifiers: .command)
            }

            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    store.showSettingsSheet = true
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
