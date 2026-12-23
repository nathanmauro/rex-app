import SwiftUI

struct NewWorkspaceSheet: View {
    @Environment(\.rexTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    let store: AppStore

    @State private var backend = "rex"
    @State private var label = ""
    @State private var cwd = ""
    @State private var preset: AgentKind = .claude

    private var isWindow: Bool {
        store.newWorkspaceTargetSessionID != nil
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if !isWindow && store.transportMode == .bridge && store.herdrConnected {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Backend")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.textDim)
                        Picker("Backend", selection: $backend) {
                            Text("Rex").tag("rex")
                            Text("Herdr").tag("herdr")
                        }
                        .pickerStyle(.segmented)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(isWindow ? "Window label" : "Session label")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textDim)
                    TextField(isWindow ? "e.g. Tests" : "e.g. rex-app", text: $label)
                        .font(.system(size: 16))
                        .foregroundStyle(theme.textStrong)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10).stroke(theme.border, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Working directory (optional)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textDim)
                    TextField("~/Developer/proj/...", text: $cwd)
                        .font(.system(size: 16, design: .monospaced))
                        .foregroundStyle(theme.textStrong)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(theme.bgInput, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10).stroke(theme.border, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Preset")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(theme.textDim)
                    HStack(spacing: 8) {
                        ForEach(AgentKind.allCases) { kind in
                            let selected = preset == kind
                            Button {
                                preset = kind
                            } label: {
                                VStack(spacing: 5) {
                                    AgentMark(agent: kind, size: 28)
                                    Text(kind.displayName)
                                        .font(
                                            .system(
                                                size: 11, weight: selected ? .semibold : .medium)
                                        )
                                        .foregroundStyle(
                                            selected ? theme.textStrong : theme.textDim)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(
                                    selected ? theme.accentTint : theme.bgPanel,
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(
                                            selected ? theme.accent : theme.border, lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Spacer()

                Button {
                    let lbl = label.trimmingCharacters(in: .whitespacesAndNewlines)
                    let dir = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        if let sid = store.newWorkspaceTargetSessionID {
                            await store.createWindow(
                                sessionId: sid,
                                label: lbl.isEmpty ? nil : lbl,
                                cwd: dir.isEmpty ? nil : dir,
                                preset: preset
                            )
                        } else {
                            await store.createSession(
                                label: lbl.isEmpty ? nil : lbl,
                                cwd: dir.isEmpty ? nil : dir,
                                preset: preset,
                                backend: (store.transportMode == .bridge && store.herdrConnected)
                                    ? backend : nil
                            )
                        }
                        dismiss()
                    }
                } label: {
                    Text(isWindow ? "Create Window" : "Create Session")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(theme.primary, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
            .padding(RexMetrics.space5)
            .background(theme.bg.ignoresSafeArea())
            .navigationTitle(isWindow ? "New Window" : "New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
