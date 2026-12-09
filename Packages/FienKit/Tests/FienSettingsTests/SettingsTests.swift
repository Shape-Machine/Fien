import Foundation
import Testing
@testable import FienSettings

@Suite struct JSONCTests {
    @Test func stripsCommentsAndTrailingCommas() throws {
        let text = """
        {
          // line comment with "quotes" and a , comma
          "a": "http://not-a-comment", /* block
          comment */ "b": [1, 2, 3,],
          "c": "string with // and /* inside",
          "d": { "e": true, },
        }
        """
        let obj = try JSONC.parse(Data(text.utf8)) as? [String: Any]
        #expect(obj?["a"] as? String == "http://not-a-comment")
        #expect((obj?["b"] as? [Int]) == [1, 2, 3])
        #expect(obj?["c"] as? String == "string with // and /* inside")
        #expect((obj?["d"] as? [String: Bool]) == ["e": true])
        // Positions are preserved (same line count).
        let stripped = JSONC.stripCommentsAndTrailingCommas(text)
        #expect(stripped.split(separator: "\n", omittingEmptySubsequences: false).count
                == text.split(separator: "\n", omittingEmptySubsequences: false).count)
        #expect(!stripped.contains("line comment") && !stripped.contains("block"))
    }

    @Test func escapedQuotesInStrings() throws {
        let v = try JSONC.parseValue(#"{ "a": "say \"hi\" // not comment", }"#)
        #expect(v == .object(["a": .string(#"say "hi" // not comment"#)]))
    }

    @Test func reportsErrors() {
        #expect(throws: JSONCError.self) { try JSONC.parse(Data("{ \"a\": }".utf8)) }
        #expect(throws: JSONCError.self) { try JSONC.parse(Data("// only a comment".utf8)) }
    }

    @Test func jsonValueBoolVsNumber() throws {
        let v = try JSONC.parseValue(#"{"t": true, "n": 1, "f": 1.5, "s": "x", "z": null}"#)
        #expect(v.objectValue?["t"] == .bool(true))
        #expect(v.objectValue?["n"] == .number(1))
        #expect(v.objectValue?["n"]?.intValue == 1)
        #expect(v.objectValue?["f"]?.intValue == nil)
        #expect(v.objectValue?["z"] == .null)
        #expect(JSONValue.array([.string("a\"b"), .number(2), .bool(false)]).jsonText == #"["a\"b", 2, false]"#)
    }
}

@Suite struct SettingsDecodingTests {
    @Test func defaults() {
        let s = Settings()
        #expect(s.fontSize == 13 && s.lineHeight == 1.45 && s.tabSize == 4)
        #expect(s.wordWrap == .off && s.renderWhitespace == .selection)
        #expect(s.themeDark == "GitHub Dark Default" && s.themeLight == "GitHub Light Default")
        #expect(s.tabPlacement == .top)
        #expect(s.searchExcludePatterns.contains("node_modules"))
    }

    @Test func decodesSnakeCaseMissingAndUnknown() throws {
        let text = """
        {
          "font_size": 15,
          "word_wrap": "on",
          "rulers": [80, 120],
          "tab_size": "eight",          // wrong type → ignored
          "render_whitespace": "all",
          "lsp": { "gopls": { "path": "/usr/local/bin/gopls", "args": ["-v"] }, "pyright": { "enabled": false } },
          "future_option": { "x": 1 },
          "[markdown]": { "font_size": 16 },
        }
        """
        let s = try Settings.parse(Data(text.utf8))
        #expect(s.fontSize == 15)
        #expect(s.wordWrap == .on)
        #expect(s.rulers == [80, 120])
        #expect(s.tabSize == 4)
        #expect(s.renderWhitespace == .all)
        #expect(s.insertSpaces == true) // missing → default
        #expect(s.lsp["gopls"] == LSPServerOverride(path: "/usr/local/bin/gopls", args: ["-v"], enabled: nil))
        #expect(s.lsp["pyright"]?.enabled == false)
        #expect(s.unknownKeys["future_option"] == .object(["x": .number(1)]))
        #expect(s.languageOverrides["markdown"] == ["font_size": .number(16)])
    }

    @Test func codableRoundTripKeepsUnknownKeys() throws {
        var s = Settings()
        s.fontFamily = "JetBrains Mono"
        s.unknownKeys["mystery"] = .string("keep me")
        s.languageOverrides["go"] = ["tab_size": .number(8)]
        let data = try JSONEncoder().encode(s)
        let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(dict?["font_family"] as? String == "JetBrains Mono")
        #expect(dict?["mystery"] as? String == "keep me")
        #expect(dict?["[go]"] != nil)
        let back = try JSONDecoder().decode(Settings.self, from: data)
        #expect(back == s)
    }

    @Test func defaultFileMatchesDefaults() throws {
        let s = try Settings.parse(Data(Settings.defaultFileContents.utf8))
        #expect(s == Settings())
        // Every key is documented.
        for key in Settings.knownKeys {
            #expect(Settings.defaultFileContents.contains("\"\(key)\":"), "missing \(key)")
        }
        let t = try Settings.parse(Data(Settings.userFileTemplate.utf8))
        #expect(t == Settings())
    }

    @Test func terminalFontFollowsTheEditorUnlessSet() throws {
        let follows = try Settings.parse(Data(#"{ "font_family": "Menlo-Regular" }"#.utf8))
        #expect(follows.terminalFontFamily == "")
        #expect(follows.effectiveTerminalFontFamily == "Menlo-Regular")
        let own = try Settings.parse(Data(#"{ "font_family": "Menlo-Regular", "terminal_font_family": "Monaco" }"#.utf8))
        #expect(own.effectiveTerminalFontFamily == "Monaco")
        #expect(Settings().effectiveTerminalFontFamily == "")
    }

    @Test func terminalFontSizeFollowsTheEditorUnlessSet() throws {
        let follows = try Settings.parse(Data(#"{ "font_size": 15.5 }"#.utf8))
        #expect(follows.terminalFontSize == 0)
        #expect(follows.effectiveTerminalFontSize == 15.5)
        let own = try Settings.parse(Data(#"{ "font_size": 15.5, "terminal_font_size": 11 }"#.utf8))
        #expect(own.effectiveTerminalFontSize == 11)
        #expect(Settings().effectiveTerminalFontSize == Settings().fontSize)
    }

    @Test func jsonKeyForKeyPath() {
        #expect(Settings.jsonKey(for: \Settings.fontSize) == "font_size")
        #expect(Settings.jsonKey(for: \Settings.ensureNewlineAtEOF) == "ensure_newline_at_eof")
        #expect(Settings.jsonKey(for: \Settings.unknownKeys) == nil)
    }
}

@Suite struct LanguageOverrideTests {
    @Test func builtInLanguageDefaults() {
        let s = Settings()
        #expect(s.resolved(forLanguage: "markdown").wordWrap == .off)   // Markdown follows the global default
        #expect(s.resolved(forLanguage: "plaintext").wordWrap == .on)
        #expect(s.resolved(forLanguage: "go").insertSpaces == false)
        #expect(s.resolved(forLanguage: "makefile").insertSpaces == false)
        for lang in ["yaml", "json", "javascript", "typescript", "ruby", "html", "css"] {
            #expect(s.resolved(forLanguage: lang).tabSize == 2, "\(lang)")
        }
        #expect(s.resolved(forLanguage: "swift") == s)
    }

    @Test func userOverridesBeatBuiltIns() throws {
        let text = """
        { "tab_size": 8, "font_size": 12,
          "[markdown]": { "word_wrap": "off", "font_size": 16 },
          "[yaml, toml]": { "tab_size": 4 } }
        """
        let s = try Settings.parse(Data(text.utf8))
        let md = s.resolved(forLanguage: "Markdown")
        #expect(md.wordWrap == .off && md.fontSize == 16)
        #expect(s.resolved(forLanguage: "yaml").tabSize == 4)
        #expect(s.resolved(forLanguage: "toml").tabSize == 4)
        #expect(s.resolved(forLanguage: "swift").tabSize == 8)
        #expect(s.resolved(forLanguage: "swift").fontSize == 12)
        // Built-in language default beats a global user value (VS Code precedence).
        #expect(s.resolved(forLanguage: "javascript").tabSize == 2)
    }
}

@Suite struct JSONCEditorTests {
    @Test func replacesValuePreservingComments() throws {
        let text = """
        {
          // Bigger text
          "font_size": 13, // trailing note
          /* theme */
          "theme_dark": "Fien Dark",
          "rulers": [
            80,
          ],
        }
        """
        let a = try JSONCEditor.setTopLevelValue(.number(16), forKey: "font_size", in: text)
        #expect(a == text.replacingOccurrences(of: "\"font_size\": 13,", with: "\"font_size\": 16,"))
        let b = try JSONCEditor.setTopLevelValue(.array([.number(100)]), forKey: "rulers", in: a)
        #expect(b.contains("\"rulers\": [100],"))
        #expect(b.contains("// trailing note") && b.contains("/* theme */"))
        _ = try JSONC.parse(Data(b.utf8))
    }

    @Test func insertsAfterLastMemberWithoutTrailingComma() throws {
        let text = "{\n    \"font_size\": 13 // c\n}\n"
        let out = try JSONCEditor.setTopLevelValue(.bool(false), forKey: "cursor_blink", in: text)
        #expect(out == "{\n    \"font_size\": 13, // c\n    \"cursor_blink\": false\n}\n")
        _ = try JSONC.parse(Data(out.utf8))
    }

    @Test func insertsAfterLastMemberWithTrailingComma() throws {
        let text = "{\n  \"a\": 1,\n  \"b\": { \"x\": [1, 2] },\n}\n"
        let out = try JSONCEditor.setTopLevelValue(.string("on"), forKey: "word_wrap", in: text)
        #expect(out == "{\n  \"a\": 1,\n  \"b\": { \"x\": [1, 2] },\n  \"word_wrap\": \"on\",\n}\n")
    }

    @Test func insertsIntoEmptyCommentedObject() throws {
        let out = try JSONCEditor.setTopLevelValue(.number(14), forKey: "font_size", in: Settings.userFileTemplate)
        #expect(out.contains("  \"font_size\": 14\n}"))
        #expect(out.contains("// \"theme_dark\""))
        let s = try Settings.parse(Data(out.utf8))
        #expect(s.fontSize == 14)
        #expect(try JSONCEditor.setTopLevelValue(.number(1), forKey: "a", in: "{}") == "{\n  \"a\": 1\n}")
    }

    @Test func emptyAndInvalidFiles() throws {
        #expect(try JSONCEditor.setTopLevelValue(.number(1), forKey: "a", in: "") == "{\n  \"a\": 1\n}\n")
        #expect(throws: JSONCError.self) { try JSONCEditor.setTopLevelValue(.number(1), forKey: "a", in: "[1, 2]") }
        #expect(throws: JSONCError.self) { try JSONCEditor.setTopLevelValue(.number(1), forKey: "a", in: "{ \"a\": ") }
    }

    @Test func ignoresNestedKeysOfSameName() throws {
        let text = #"{ "lsp": { "font_size": 1 }, "font_size": 2 }"#
        let out = try JSONCEditor.setTopLevelValue(.number(3), forKey: "font_size", in: text)
        #expect(out == #"{ "lsp": { "font_size": 1 }, "font_size": 3 }"#)
    }
}

@Suite struct KeyStrokeTests {
    @Test func parsing() {
        let k = KeyStroke.parse("cmd+shift+p")
        #expect(k == KeyStroke(key: "p", command: true, shift: true))
        #expect(KeyStroke.parse("super+K") == KeyStroke(key: "k", command: true))
        #expect(KeyStroke.parse("ctrl+`") == KeyStroke(key: "`", control: true))
        #expect(KeyStroke.parse("alt+left") == KeyStroke(key: "left", option: true))
        #expect(KeyStroke.parse("opt+return") == KeyStroke(key: "enter", option: true))
        #expect(KeyStroke.parse("option+esc")?.key == "escape")
        #expect(KeyStroke.parse("f12")?.key == "f12")
        #expect(KeyStroke.parse("cmd+\\")?.key == "\\")
        #expect(KeyStroke.parse("cmd+=")?.key == "=")
        #expect(KeyStroke.parse("cmd++")?.key == "=")
        #expect(KeyStroke.parse("fn+delete") == KeyStroke(key: "delete", function: true))
        #expect(KeyStroke.parse("hyper+k") == nil)
        #expect(KeyStroke.parse("cmd+banana") == nil)
        #expect(KeyStroke.parse("f21") == nil)
        #expect(KeyStroke.parse("") == nil)
    }

    @Test func display() {
        #expect(KeyStroke.parse("cmd+shift+p")?.displayString == "⇧⌘P")
        #expect(KeyStroke.parse("shift+cmd+ctrl+alt+a")?.displayString == "⌃⌥⇧⌘A")
        #expect(KeyStroke.parse("ctrl+`")?.displayString == "⌃`")
        #expect(KeyStroke.parse("cmd+enter")?.displayString == "⌘↩")
        #expect(KeyStroke.parse("f5")?.displayString == "F5")
        #expect(KeyStroke.parse("cmd+shift+p")?.description == "shift+cmd+p")
    }

    @Test func chords() {
        let seq = KeySequence.parse("cmd+k  cmd+u")
        #expect(seq?.strokes.count == 2)
        #expect(seq?.displayString == "⌘K ⌘U")
        #expect(KeySequence.parse("cmd+k bogus+u") == nil)
        #expect(KeySequence.parse("   ") == nil)
    }
}

@Suite struct WhenExpressionTests {
    @Test func evaluation() {
        let ctx: Set<String> = ["editorFocus", "hasSelection", "lang.markdown"]
        #expect(WhenExpression.evaluate("editorFocus", context: ctx))
        #expect(!WhenExpression.evaluate("panelFocus", context: ctx))
        #expect(WhenExpression.evaluate("!panelFocus", context: ctx))
        #expect(WhenExpression.evaluate("editorFocus && hasSelection", context: ctx))
        #expect(!WhenExpression.evaluate("editorFocus && !hasSelection", context: ctx))
        #expect(WhenExpression.evaluate("panelFocus || lang.markdown", context: ctx))
        #expect(WhenExpression.evaluate("!(panelFocus || terminalFocus) && editorFocus", context: ctx))
        #expect(!WhenExpression.evaluate("panelFocus || terminalFocus && editorFocus", context: ctx))
        #expect(WhenExpression.evaluate("a || b && c", context: ["a"])) // && binds tighter
        #expect(WhenExpression.evaluate("", context: []))
        #expect(WhenExpression.evaluate("true", context: []))
        #expect(!WhenExpression.evaluate("editorFocus &&", context: ctx))
        #expect(!WhenExpression.evaluate("(editorFocus", context: ctx))
        #expect(!WhenExpression.evaluate("editorFocus & hasSelection", context: ctx))
        #expect(WhenExpression.isValid("!a && (b || c)"))
        #expect(!WhenExpression.isValid("a b"))
    }
}

@Suite struct KeymapResolverTests {
    static let defaults = [
        Keybinding(keys: "cmd+d", command: "find_under_expand"),
        Keybinding(keys: "cmd+shift+p", command: "show_command_palette"),
        Keybinding(keys: "cmd+k cmd+u", command: "upper_case"),
        Keybinding(keys: "cmd+k cmd+l", command: "lower_case"),
        Keybinding(keys: "escape", command: "clear_selection", when: "editorFocus"),
        Keybinding(keys: "escape", command: "hide_panel", when: "panelVisible"),
        Keybinding(keys: "cmd+/", command: "toggle_comment", args: ["block": "false"]),
    ]

    func stroke(_ s: String) -> KeyStroke { KeyStroke.parse(s)! }

    @Test func basicResolutionAndChords() {
        let r = KeymapResolver(defaults: Self.defaults, user: [])
        #expect(r.resolve([stroke("cmd+d")], context: []) == .command(Self.defaults[0]))
        #expect(r.resolve([stroke("cmd+k")], context: []) == .prefix)
        if case .command(let b) = r.resolve([stroke("cmd+k"), stroke("cmd+u")], context: []) {
            #expect(b.command == "upper_case")
        } else { Issue.record("expected command") }
        #expect(r.resolve([stroke("cmd+k"), stroke("cmd+x")], context: []) == .none)
        #expect(r.resolve([stroke("cmd+j")], context: []) == .none)
        #expect(r.resolve([], context: []) == .none)
    }

    @Test func whenClausesAndLastDefinedWins() {
        let r = KeymapResolver(defaults: Self.defaults, user: [])
        #expect(r.resolve([stroke("escape")], context: []) == .none)
        if case .command(let b) = r.resolve([stroke("escape")], context: ["editorFocus"]) { #expect(b.command == "clear_selection") }
        else { Issue.record("expected command") }
        if case .command(let b) = r.resolve([stroke("escape")], context: ["editorFocus", "panelVisible"]) { #expect(b.command == "hide_panel") }
        else { Issue.record("expected command") }
    }

    @Test func userOverridesAndRemovals() {
        let user = [
            Keybinding(keys: "cmd+d", command: "duplicate_line"),                 // replaces default
            Keybinding(keys: "cmd+k cmd+u", command: "-upper_case"),              // removes default
            Keybinding(keys: "escape", command: "", when: "panelVisible"),        // removes only that `when`
            Keybinding(keys: "cmd+shift+d", command: "duplicate_line"),
            Keybinding(keys: "not+a+key", command: "nothing"),
        ]
        let r = KeymapResolver(defaults: Self.defaults, user: user)
        if case .command(let b) = r.resolve([stroke("cmd+d")], context: []) { #expect(b.command == "duplicate_line") }
        else { Issue.record("expected command") }
        #expect(r.resolve([stroke("cmd+k"), stroke("cmd+u")], context: []) == .none)
        #expect(r.resolve([stroke("cmd+k")], context: []) == .prefix) // cmd+k cmd+l still there
        if case .command(let b) = r.resolve([stroke("escape")], context: ["editorFocus", "panelVisible"]) { #expect(b.command == "clear_selection") }
        else { Issue.record("expected command") }
        #expect(r.bindings(forCommand: "duplicate_line").map(\.description) == ["shift+cmd+d", "cmd+d"])
        #expect(r.bindings(forCommand: "find_under_expand").isEmpty)
        #expect(r.bindings(forCommand: "toggle_comment").first?.displayString == "⌘/")
        #expect(r.invalidBindings.map(\.keys) == ["not+a+key"])
    }

    /// Rebinding a command replaces its default shortcuts instead of adding one more.
    @Test func userBindingReplacesTheCommandsDefaults() {
        let defaults = Self.defaults + [
            Keybinding(keys: "f12", command: "goto_definition", when: "editorFocus"),
            Keybinding(keys: "cmd+alt+down", command: "goto_definition", when: "editorFocus"),
        ]
        let user = [
            Keybinding(keys: "cmd+shift+o", command: "show_command_palette"),
            Keybinding(keys: "cmd+b", command: "goto_definition"),
        ]
        let r = KeymapResolver(defaults: defaults, user: user)
        #expect(r.resolve([stroke("cmd+shift+p")], context: []) == .none)
        if case .command(let b) = r.resolve([stroke("cmd+shift+o")], context: []) { #expect(b.command == "show_command_palette") }
        else { Issue.record("expected command") }
        #expect(r.bindings(forCommand: "show_command_palette").map(\.description) == ["shift+cmd+o"])
        // Every default of the command goes, whatever its `when`.
        #expect(r.resolve([stroke("f12")], context: ["editorFocus"]) == .none)
        #expect(r.resolve([stroke("cmd+alt+down")], context: ["editorFocus"]) == .none)
        #expect(r.bindings(forCommand: "goto_definition").map(\.description) == ["cmd+b"])
        // Other commands keep their defaults.
        #expect(r.bindings(forCommand: "find_under_expand").count == 1)
    }

    @Test func keepingADefaultMeansListingItAgain() {
        let user = [
            Keybinding(keys: "cmd+shift+p", command: "show_command_palette"),
            Keybinding(keys: "cmd+shift+o", command: "show_command_palette"),
        ]
        let r = KeymapResolver(defaults: Self.defaults, user: user)
        #expect(r.bindings(forCommand: "show_command_palette").map(\.description) == ["shift+cmd+o", "shift+cmd+p"])
    }

    /// A user binding whose keys don't parse doesn't take the command's default away.
    @Test func invalidUserBindingKeepsTheDefault() {
        let r = KeymapResolver(defaults: Self.defaults, user: [Keybinding(keys: "not+a+key", command: "show_command_palette")])
        #expect(r.bindings(forCommand: "show_command_palette").count == 1)
        #expect(r.invalidBindings.map(\.keys) == ["not+a+key"])
    }

    @Test func keybindingJSONArgsCoerced() throws {
        let text = """
        [
          // comment
          { "keys": "cmd+1", "command": "focus_group", "args": { "group": 1, "split": true, "name": "x" } },
          { "keys": "cmd+2", "command": "noop", "when": "editorFocus", },
        ]
        """
        let list = try Keybinding.parseList(Data(text.utf8))
        #expect(list.count == 2)
        #expect(list[0].args == ["group": "1", "split": "true", "name": "x"])
        #expect(list[1].when == "editorFocus")
        #expect(throws: JSONCError.self) { try Keybinding.parseList(Data(#"[{ "command": "x" }]"#.utf8)) }
        #expect(throws: JSONCError.self) { try Keybinding.parseList(Data(#"{}"#.utf8)) }
    }
}

@MainActor @Suite struct StoreTests {
    func tempFile(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    func waitUntil(_ timeout: Double = 15, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    @Test func createsTemplateAndUpdatesMinimally() async throws {
        let url = try tempFile("settings.json")
        let store = SettingsStore(fileURL: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(store.settings == Settings())
        #expect(store.loadError == nil)

        store.update(\.fontSize, 17)
        #expect(store.settings.fontSize == 17)
        store.update(\.wordWrap, .on)
        store.update(\.fontSize, 18)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("// \"theme_dark\": \"GitHub Dark Default\","))  // template comments preserved
        #expect(text.contains("\"font_size\": 18"))
        #expect(text.contains("\"word_wrap\": \"on\""))
        #expect(text.components(separatedBy: "\"font_size\"").count == 3) // commented + real
        #expect(try Settings.parse(Data(text.utf8)).fontSize == 18)
        #expect(store.settings(forLanguage: "markdown").wordWrap == .on)
    }

    @Test func neverOverwritesASettingsFileThatIsntUTF8() async throws {
        let url = try tempFile("settings.json")
        // UTF-16 with comments, as another editor might save it.
        let original = "// mine\n{ \"font_size\": 20 }\n".data(using: .utf16)!
        try original.write(to: url)
        let store = SettingsStore(fileURL: url)
        store.update(\.tabSize, 2)
        #expect(try Data(contentsOf: url) == original)
        #expect(store.loadError?.contains("UTF-8") == true)
    }

    @Test func reloadsOnExternalAtomicWriteAndKeepsLastGood() async throws {
        let url = try tempFile("settings.json")
        try Data(#"{ "font_size": 20 }"#.utf8).write(to: url)
        let store = SettingsStore(fileURL: url)
        #expect(store.settings.fontSize == 20)

        try Data(#"{ "font_size": 21, "tab_size": 2 }"#.utf8).write(to: url, options: .atomic)
        #expect(await waitUntil { store.settings.fontSize == 21 })
        #expect(store.settings.tabSize == 2)

        try Data(#"{ "font_size": 22, "#.utf8).write(to: url, options: .atomic)
        #expect(await waitUntil { store.loadError != nil })
        #expect(store.settings.fontSize == 21)

        // In-place (non-atomic) write.
        try Data(#"{ "font_size": 23 }"#.utf8).write(to: url)
        #expect(await waitUntil { store.settings.fontSize == 23 })
        #expect(store.loadError == nil)
    }

    @Test func keymapStoreLoadsAndReloads() async throws {
        let url = try tempFile("keymap.json")
        let store = KeymapStore(fileURL: url, defaults: KeymapResolverTests.defaults)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(store.loadError == nil)
        #expect(store.resolver.bindings(forCommand: "find_under_expand").count == 1)

        try Data(#"[ { "keys": "cmd+d", "command": "-find_under_expand" } ]"#.utf8).write(to: url, options: .atomic)
        #expect(await waitUntil { store.resolver.bindings(forCommand: "find_under_expand").isEmpty })

        try Data("[ { ".utf8).write(to: url, options: .atomic)
        #expect(await waitUntil { store.loadError != nil })
        #expect(store.resolver.bindings(forCommand: "find_under_expand").isEmpty)
    }

    @Test func shortcutLabelsFollowTheUserKeymap() async throws {
        let url = try tempFile("keymap.json")
        let store = KeymapStore(fileURL: url, defaults: KeymapResolverTests.defaults + [Keybinding(keys: "cmd+o", command: "open")])
        #expect(store.shortcut(for: "show_command_palette") == "⇧⌘P")
        #expect(store.help("Command palette", "show_command_palette") == "Command palette (⇧⌘P)")
        #expect(store.noFolderMessage == "No folder open. Open one (⌘O)")

        try Data(#"[ { "keys": "cmd+shift+o", "command": "show_command_palette" }, { "keys": "cmd+o", "command": "-open" } ]"#.utf8)
            .write(to: url, options: .atomic)
        #expect(await waitUntil { store.shortcut(for: "show_command_palette") == "⇧⌘O" })
        #expect(store.shortcut(for: "open") == nil)
        #expect(store.help("Open", "open") == "Open")
        #expect(store.noFolderMessage == "No folder open")
    }
}
