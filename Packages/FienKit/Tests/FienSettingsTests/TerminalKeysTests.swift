import Testing
@testable import FienSettings

@Suite struct TerminalKeysTests {
    private func s(_ k: String) -> KeyStroke { KeyStroke.parse(k)! }
    private func b(_ keys: String, _ command: String, when: String? = nil) -> Keybinding {
        Keybinding(keys: keys, command: command, when: when)
    }

    @Test func commandKeysReachFien() {
        #expect(TerminalKeys.fienHandles(first: s("cmd+w"), binding: b("cmd+w", "close_tab")))
        #expect(TerminalKeys.fienHandles(first: s("cmd+k"), binding: b("cmd+k cmd+b", "toggle_side_bar")))
        #expect(TerminalKeys.mayStartChord(s("cmd+k")))
    }

    @Test func controlAndOptionKeysStayWithTheShell() {
        #expect(!TerminalKeys.fienHandles(first: s("ctrl+g"), binding: b("ctrl+g", "goto_line")))
        #expect(!TerminalKeys.fienHandles(first: s("alt+b"), binding: b("alt+b", "word_left")))
        #expect(!TerminalKeys.mayStartChord(s("ctrl+k")))
    }

    @Test func leavingATerminalStillWorks() {
        #expect(TerminalKeys.fienHandles(first: s("ctrl+tab"), binding: b("ctrl+tab", "next_tab_mru")))
        #expect(TerminalKeys.fienHandles(first: s("ctrl+`"), binding: b("ctrl+`", "toggle_terminal")))
    }

    @Test func aWhenNamingTheTerminalClaimsTheKey() {
        #expect(TerminalKeys.fienHandles(first: s("ctrl+g"), binding: b("ctrl+g", "goto_line", when: "terminalFocus")))
        #expect(TerminalKeys.fienHandles(first: s("alt+x"), binding: b("alt+x", "x", when: "terminalFocus && panelVisible")))
        #expect(!TerminalKeys.fienHandles(first: s("ctrl+g"), binding: b("ctrl+g", "goto_line", when: "editorFocus")))
        #expect(!TerminalKeys.fienHandles(first: s("ctrl+g"), binding: b("ctrl+g", "goto_line", when: "terminalFocusX")))
    }

    @Test func resolverMatchesTerminalBindingsOnlyInTheTerminal() {
        let r = KeymapResolver(defaults: [b("ctrl+e", "end", when: "editorFocus")],
                               user: [b("ctrl+e", "clear_terminal", when: "terminalFocus")])
        #expect(r.resolve([s("ctrl+e")], context: [TerminalKeys.context]) == .command(b("ctrl+e", "clear_terminal", when: "terminalFocus")))
        #expect(r.resolve([s("ctrl+e")], context: ["editorFocus"]) == .command(b("ctrl+e", "end", when: "editorFocus")))
    }
}
