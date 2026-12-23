import AppKit
import RexCore
import RexCoreUI
import SwiftUI

/// Native modal sheet creating a new Rex session (`Cmd+N`).
struct NewSessionSheet: View {
    @Bindable var store: CockpitStore

    private enum SessionBackendChoice: String, CaseIterable, Identifiable {
        case rex
        case herdr

        var id: String { rawValue }
        var label: String { self == .rex ? "Rex" : "Herdr" }
    }

    @State private var backend: SessionBackendChoice = .rex
    @State private var machine = ""
    @State private var label = ""
    @State private var cwd = ""
    @State private var preset: AgentKind = .claude
    @State private var isCreating = false
    @State private var errorMessage: String?
    @FocusState private var labelFocused: Bool

    var body: some View {
        let theme = store.theme

        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(verbatim: "New Session")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textStrong)
                Spacer()
                Text(verbatim: "⌘N")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textDim)
            }

            if store.herdrConnected && !store.isDemoMode {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "Backend")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(theme.textDim)

                    Picker("Backend", selection: $backend) {
                        ForEach(SessionBackendChoice.allCases) { choice in
                            Text(verbatim: choice.label).tag(choice)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                if backend == .herdr {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "Machine")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(theme.textDim)

                        TextField("local (\(store.hostName))", text: $machine)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Preset")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.textDim)

                Picker("Preset", selection: $preset) {
                    ForEach(AgentKind.allCases) { kind in
                        Text(verbatim: kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Session Label")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.textDim)

                TextField("Optional (e.g. rex-app)", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .focused($labelFocused)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Working Directory")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(theme.textDim)

                HStack(spacing: 8) {
                    TextField("/Users/dev/Developer/proj/...", text: $cwd)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))

                    Button("Choose…") {
                        pickDirectory()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.statusError)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.statusErrorTint)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            HStack {
                Spacer()

                Button("Cancel") {
                    store.dismissNewSessionSheet()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    submit()
                } label: {
                    if isCreating {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(verbatim: "Create \(preset.displayName)")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isCreating)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 440)
        .background(theme.bgPanel)
        .onAppear {
            cwd = store.selectedBlock?.cwd ?? NSHomeDirectory()
            labelFocused = true
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Select Directory"
        if !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            panel.directoryURL = URL(fileURLWithPath: expanded)
        }
        if panel.runModal() == .OK, let url = panel.url {
            cwd = url.path
            if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                label = url.lastPathComponent
            }
        }
    }

    private func submit() {
        isCreating = true
        errorMessage = nil
        let expandedCwd =
            cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : (cwd as NSString).expandingTildeInPath

        Task { @MainActor in
            defer { isCreating = false }
            do {
                let selectedBackend: String? =
                    (store.herdrConnected && !store.isDemoMode) ? backend.rawValue : nil
                let selectedMachine: String? =
                    (selectedBackend == "herdr") ? machine : nil
                try await store.createSession(
                    label: label,
                    cwd: expandedCwd,
                    preset: preset,
                    backend: selectedBackend,
                    machine: selectedMachine
                )
                store.dismissNewSessionSheet()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
