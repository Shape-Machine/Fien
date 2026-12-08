import SwiftUI
import FienSettings
import FienTheme

struct KeybindingsPane: View {
    let model: PreferencesModel

    @State private var query = ""

    struct Row: Identifiable, Hashable {
        let id: Int
        let command: String
        let keys: String
        let when: String
    }

    var body: some View {
        let keymap = model.keymap
        let resolver = keymap.resolver
        let rows = filteredRows(resolver.allBindings)
        VStack(alignment: .leading, spacing: 8) {
            PaneHeader(title: "Key bindings", subtitle: "\(resolver.allBindings.count) effective bindings") {
                Button("Open keymap.json") { model.onOpenFile(keymap.fileURL) }
                    .buttonStyle(.glass)
            }
            VStack(alignment: .leading, spacing: 8) {
                if let error = keymap.loadError {
                    ErrorText(message: error)
                }
                let invalid = resolver.invalidBindings
                if !invalid.isEmpty, keymap.loadError == nil {
                    ErrorText(message: "Invalid key sequences: " + invalid.map { "\"\($0.keys)\" → \($0.command)" }.joined(separator: ", "))
                }
                TextField("Search commands or keys", text: $query)
                    .textFieldStyle(.roundedBorder)
                Table(rows) {
                    TableColumn("Command", value: \.command)
                    TableColumn("Keys", value: \.keys).width(min: 80, ideal: 120, max: 200)
                    TableColumn("When", value: \.when)
                }
                .overlay {
                    if rows.isEmpty, !query.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
                caption
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("To change a binding, add an entry to keymap.json. It replaces the command’s default shortcuts. Prefix a command with “-” to remove a default binding. In a terminal, only ⌘ shortcuts reach Fien; a binding whose when is terminalFocus claims another key.")
                .font(.ui(.caption))
                .foregroundStyle(.secondary)
            Text(#"{ "keys": "cmd+shift+d", "command": "duplicate_line", "when": "editorFocus" }"#)
                .font(.uiMonospaced(10))
                .textSelection(.enabled)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func filteredRows(_ bindings: [Keybinding]) -> [Row] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var out: [Row] = []
        for (i, b) in bindings.enumerated() {
            let display = KeySequence.parse(b.keys)?.displayString ?? b.keys
            if !q.isEmpty {
                let haystack = [b.command, b.keys, display, b.when ?? ""].joined(separator: " ").lowercased()
                guard haystack.contains(q) else { continue }
            }
            out.append(Row(id: i, command: b.command, keys: display, when: b.when ?? ""))
        }
        return out
    }
}
