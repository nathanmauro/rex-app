import AppKit
import RexCore
import SwiftUI

/// Global keyboard shortcuts and native macOS menu bar commands for `RexMac`.
struct CockpitCommands: Commands {
    @Bindable var store: CockpitStore

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session…") {
                store.presentNewSessionSheet()
            }
            .keyboardShortcut("n", modifiers: .command)

            Divider()

            Button("Split Right") {
                if let id = store.selectedBlockId {
                    store.splitBlock(id, direction: "right")
                }
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(store.selectedBlockId == nil || store.selectedBlock?.isHerdr == true)

            Button("Split Down") {
                if let id = store.selectedBlockId {
                    store.splitBlock(id, direction: "down")
                }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(store.selectedBlockId == nil || store.selectedBlock?.isHerdr == true)

            Divider()

            // Never disabled: a disabled item lets ⌘W fall through to the system Close, which closed
            // the only cockpit window and got it restored as closed on next launch (P0-3).
            Button("Close Active Lens Tab") {
                handleCloseShortcut()
            }
            .keyboardShortcut("w", modifiers: .command)

            // ⌘⇧Z is Redo in every text field; ⌘⇧T is the conventional "reopen closed".
            Button("Undo Close") {
                store.undoClose()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                store.presentSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu("Navigate") {
            Button("Quick Jump…") {
                store.presentQuickJump()
            }
            .keyboardShortcut("j", modifiers: .command)

            Button("Cross-Session Search…") {
                store.presentSearch()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])

            Button("Next Pane Needing Attention") {
                store.cycleAttentionPane()
            }
            .keyboardShortcut("l", modifiers: [.command, .option])

            Divider()

            ForEach(1...9, id: \.self) { index in
                Button("Lens Tab \(index)") {
                    store.selectLensTab(oneBasedIndex: index)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            }
        }

        CommandGroup(after: .sidebar) {
            Button(store.isSidecarMode ? "Exit Sidecar Mode" : "Sidecar Mode") {
                store.toggleSidecarMode()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])

            Toggle(isOn: $store.isFollowFocusEnabled) {
                Text(verbatim: "Follow Active Focus")
            }

            Divider()

            Button(store.isLensExpanded ? "Restore Split Lens" : "Expand Lens Overlay") {
                store.toggleLensExpanded()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(store.isSidecarMode)

            Button(store.isLensShown ? "Hide Lens Rack" : "Show Lens Rack") {
                store.toggleLensCollapsed()
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(store.isSidecarMode)

            Button(store.sidebarCollapsed ? "Show Sidebar" : "Hide Sidebar") {
                store.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Divider()

            Button("Zoom In Terminal") {
                store.zoomInTerminal()
            }
            .keyboardShortcut("=", modifiers: .command)

            Button("Zoom Out Terminal") {
                store.zoomOutTerminal()
            }
            .keyboardShortcut("-", modifiers: .command)

            Button("Reset Terminal Zoom") {
                store.resetTerminalZoom()
            }
            .keyboardShortcut("0", modifiers: .command)

            Divider()

            Button("Resync Active Terminal") {
                store.resyncActiveTerminal()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store.activeTerminalController == nil)

            Menu("Theme") {
                ForEach(RexThemeID.allCases) { id in
                    Button {
                        store.themeID = id
                    } label: {
                        if store.themeID == id {
                            Label(id.displayName, systemImage: "checkmark")
                        } else {
                            Text(verbatim: id.displayName)
                        }
                    }
                }
            }
        }
    }

    /// ⌘W closes the active lens tab when one is closable and is otherwise swallowed, so it can
    /// never close the cockpit window. Auxiliary windows (Settings) still close normally.
    private func handleCloseShortcut() {
        if let keyWindow = NSApp.keyWindow, Self.isAuxiliaryWindow(keyWindow) {
            keyWindow.performClose(nil)
            return
        }
        store.closeActiveLensTab()
    }

    @MainActor
    static func isAuxiliaryWindow(_ window: NSWindow) -> Bool {
        let identifier = window.identifier?.rawValue ?? ""
        return identifier.localizedCaseInsensitiveContains("settings")
    }
}
