import AppKit
import SwiftUI
import FienSettings
import FienTheme

struct EditorPane: View {
    let model: PreferencesModel

    @State private var fonts: [FontLists.FontChoice] = FontLists.ready?.fixedPitch ?? []

    var body: some View {
        let store = model.settings
        let s = store.settings
        VStack(spacing: 0) {
            PaneHeader(title: "Editor", subtitle: "Defaults for all files. Per-language overrides live in settings.json.")
            Form {
                Section("Font") {
                    Picker("Font", selection: fontSelection) {
                        Text("System (SF Mono)").tag("")
                        if !s.fontFamily.isEmpty, !fonts.contains(where: { $0.postScriptName == s.fontFamily }) {
                            Text(s.fontFamily).tag(s.fontFamily)
                        }
                        Divider()
                        ForEach(fonts, id: \.postScriptName) { f in
                            Text(f.displayName).tag(f.postScriptName)
                        }
                    }
                    NumberRow(title: "Font size", value: store.binding(\.fontSize), range: 6...72, step: 0.5, fractionDigits: 1)
                    NumberRow(title: "Line height", value: store.binding(\.lineHeight), range: 1...3, step: 0.05, fractionDigits: 2)
                    Toggle("Font ligatures", isOn: store.binding(\.fontLigatures))
                }
                Section("Terminal font") {
                    Picker("Font", selection: store.binding(\.terminalFontFamily)) {
                        Text("Same as editor").tag("")
                        if !s.terminalFontFamily.isEmpty, !fonts.contains(where: { $0.postScriptName == s.terminalFontFamily }) {
                            Text(s.terminalFontFamily).tag(s.terminalFontFamily)
                        }
                        Divider()
                        ForEach(fonts, id: \.postScriptName) { f in
                            Text(f.displayName).tag(f.postScriptName)
                        }
                    }
                    Toggle("Same font size as editor", isOn: Binding(
                        get: { s.terminalFontSize == 0 },
                        set: { store.update(\.terminalFontSize, $0 ? 0 : s.fontSize) }))
                    if s.terminalFontSize > 0 {
                        NumberRow(title: "Font size", value: store.binding(\.terminalFontSize), range: 6...48, step: 0.5, fractionDigits: 1)
                    }
                }
                Section("Indentation & wrapping") {
                    IntRow(title: "Tab size", value: store.binding(\.tabSize), range: 1...16)
                    Toggle("Insert spaces", isOn: store.binding(\.insertSpaces))
                    Toggle("Detect indentation from file contents", isOn: store.binding(\.detectIndentation))
                    Picker("Word wrap", selection: store.binding(\.wordWrap)) {
                        Text("Off").tag(WordWrap.off)
                        Text("On").tag(WordWrap.on)
                    }
                    CommitTextField(title: "Rulers", value: s.rulers.map(String.init).joined(separator: ", "),
                                    prompt: "e.g. 80, 120") { store.update(\.rulers, ListText.ints($0)) }
                }
                Section("Display") {
                    Picker("Render whitespace", selection: store.binding(\.renderWhitespace)) {
                        Text("None").tag(RenderWhitespace.none)
                        Text("In selection").tag(RenderWhitespace.selection)
                        Text("All").tag(RenderWhitespace.all)
                    }
                    Toggle("Show indent guides", isOn: store.binding(\.showIndentGuides))
                    Toggle("Show line numbers", isOn: store.binding(\.showLineNumbers))
                    Toggle("Highlight current line", isOn: store.binding(\.highlightCurrentLine))
                    Toggle("Blinking cursor", isOn: store.binding(\.cursorBlink))
                    Toggle("Scroll past end of file", isOn: store.binding(\.scrollPastEnd))
                }
                Section {
                    Toggle("Fold imports", isOn: foldMode("imports"))
                    Toggle("Fold header and long comments", isOn: foldMode("comments"))
                    Picker("Fold to depth", selection: foldLevel) {
                        Text("Off").tag("")
                        Text("Level 1").tag("level_1")
                        Text("Level 2").tag("level_2")
                        Text("Level 3").tag("level_3")
                        Text("Everything").tag("all")
                    }
                } header: {
                    Text("Folding when a file opens")
                } footer: {
                    Text("Folds you make are remembered per file and win over these.")
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Section("Editing") {
                    Toggle("Auto-close brackets and quotes", isOn: store.binding(\.autoCloseBrackets))
                    Toggle("Auto-indent new lines", isOn: store.binding(\.autoIndent))
                    Toggle("Trim trailing whitespace on save", isOn: store.binding(\.trimTrailingWhitespaceOnSave))
                    Toggle("Ensure newline at end of file on save", isOn: store.binding(\.ensureNewlineAtEOF))
                }
                Section("Assistance") {
                    Toggle("Show completions while typing", isOn: store.binding(\.completionAutoTrigger))
                    Toggle("Suggest words from open documents", isOn: store.binding(\.wordCompletion))
                    Toggle("Spell check prose and comments", isOn: store.binding(\.spellCheck))
                    Toggle("Show Git changes in gutter", isOn: store.binding(\.gitGutter))
                }
            }
            .formStyle(.grouped)
        }
        .task { if fonts.isEmpty { fonts = await FontLists.load().fixedPitch } }
    }

    /// Turns one `fold_on_open` mode on or off, keeping the others.
    private func foldMode(_ mode: String) -> Binding<Bool> {
        let store = model.settings
        return Binding(
            get: { store.settings.foldOnOpen.modes.contains(mode) },
            set: { on in
                var modes = store.settings.foldOnOpen.modes.filter { $0 != mode }
                if on { modes.insert(mode, at: 0) }
                store.update(\.foldOnOpen, FoldOnOpen(modes))
            })
    }

    /// The depth part of `fold_on_open` ("" for none).
    private var foldLevel: Binding<String> {
        let store = model.settings
        let isDepth: (String) -> Bool = { $0 == "all" || $0.hasPrefix("level_") }
        return Binding(
            get: { store.settings.foldOnOpen.modes.first(where: isDepth) ?? "" },
            set: { value in
                var modes = store.settings.foldOnOpen.modes.filter { !isDepth($0) }
                if !value.isEmpty { modes.append(value) }
                store.update(\.foldOnOpen, FoldOnOpen(modes))
            })
    }

    private var fontSelection: Binding<String> {
        let store = model.settings
        return Binding(get: { store.settings.fontFamily }, set: { store.update(\.fontFamily, $0) })
    }
}
