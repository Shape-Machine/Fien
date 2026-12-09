import SwiftUI
import FienSettings
import FienTheme

struct GeneralPane: View {
    let model: PreferencesModel

    var body: some View {
        let store = model.settings
        let s = store.settings
        VStack(spacing: 0) {
            PaneHeader(title: "General", subtitle: "Changes save to settings.json as you make them.")
            Form {
                if let error = store.loadError {
                    Section { ErrorText(message: error) }
                }
                Section("Session") {
                    Toggle("Hot exit (keep unsaved changes across restarts)", isOn: store.binding(\.hotExit))
                    Toggle("Restore previous session on launch", isOn: store.binding(\.restoreSession))
                }
                Section {
                    CommitTextField(title: "Exclude from file tree", value: ListText.join(s.fileExcludePatterns),
                                    prompt: ".git, .DS_Store") { store.update(\.fileExcludePatterns, ListText.split($0)) }
                    CommitTextField(title: "Exclude from search", value: ListText.join(s.searchExcludePatterns),
                                    prompt: "node_modules, dist") { store.update(\.searchExcludePatterns, ListText.split($0)) }
                    Toggle("Respect .gitignore", isOn: store.binding(\.respectGitignore))
                } header: {
                    Text("Files & search")
                } footer: {
                    Text("Comma-separated glob patterns, applied when you press Return.")
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Section {
                    CommitTextField(title: "Shell", value: s.terminalShell, prompt: "Default ($SHELL)") {
                        store.update(\.terminalShell, $0.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                } header: {
                    Text("Terminal")
                } footer: {
                    Text("The terminal font is in Editor.")
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Section {
                    NumberRow(title: "Large file threshold (MB)", value: store.binding(\.largeFileThresholdMB),
                              range: 1...4096)
                } header: {
                    Text("Large files")
                } footer: {
                    Text("Files above this size open without syntax highlighting or soft wrap.")
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
    }
}
