import FienSettings

/// Sublime Text–style default key bindings (macOS). Users override them in keymap.json.
enum DefaultKeymap {
    static let bindings: [Keybinding] = {
        var b: [Keybinding] = []
        func k(_ keys: String, _ command: String, _ args: [String: String]? = nil, when: String? = nil) {
            b.append(Keybinding(keys: keys, command: command, args: args, when: when))
        }
        // Files & windows
        k("cmd+n", "new_file")
        k("cmd+shift+n", "new_window")
        k("cmd+o", "open")
        k("cmd+s", "save")
        k("cmd+shift+s", "save_as")
        k("cmd+alt+s", "save_all")
        k("cmd+w", "close_tab")
        k("cmd+k shift+enter", "toggle_pin_tab")
        k("cmd+shift+w", "close_window")
        k("cmd+shift+t", "reopen_closed_tab")
        k("cmd+,", "show_preferences")

        // Navigation
        k("cmd+shift+p", "show_command_palette")
        k("cmd+p", "goto_anything")
        k("cmd+r", "goto_symbol")
        k("cmd+shift+r", "goto_workspace_symbol")
        k("ctrl+g", "goto_line")
        k("ctrl+-", "jump_back")
        k("ctrl+shift+-", "jump_forward")
        k("f12", "goto_definition", when: "editorFocus")
        k("cmd+alt+down", "goto_definition", when: "editorFocus")
        k("shift+f12", "find_references", when: "editorFocus")
        k("ctrl+m", "move_to_bracket", when: "editorFocus")
        for i in 1...9 { k("cmd+\(i)", "select_tab", ["index": "\(i)"]) }
        k("cmd+alt+right", "next_tab")
        k("cmd+alt+left", "prev_tab")
        k("cmd+shift+]", "next_tab")
        k("cmd+shift+[", "prev_tab")
        k("ctrl+tab", "next_tab_mru")
        k("ctrl+shift+tab", "prev_tab_mru")

        // Selection
        k("cmd+d", "find_under_expand", when: "editorFocus")
        k("cmd+k cmd+d", "find_under_expand_skip", when: "editorFocus")
        k("ctrl+cmd+g", "find_all_under", when: "editorFocus")
        k("cmd+l", "expand_selection_to_line", when: "editorFocus")
        k("cmd+shift+l", "split_selection_into_lines", when: "editorFocus")
        k("ctrl+shift+up", "add_cursor_above", when: "editorFocus")
        k("ctrl+shift+down", "add_cursor_below", when: "editorFocus")
        k("cmd+shift+space", "expand_selection_to_scope", when: "editorFocus")
        k("ctrl+shift+m", "expand_selection_to_brackets", when: "editorFocus")
        k("cmd+shift+j", "expand_selection_to_indentation", when: "editorFocus")
        k("escape", "single_selection", when: "editorFocus && multipleSelections")

        // Editing
        k("cmd+shift+d", "duplicate_line", when: "editorFocus")
        k("ctrl+shift+k", "delete_line", when: "editorFocus")
        k("ctrl+cmd+up", "swap_line_up", when: "editorFocus")
        k("ctrl+cmd+down", "swap_line_down", when: "editorFocus")
        k("cmd+enter", "insert_line_after", when: "editorFocus")
        k("cmd+shift+enter", "insert_line_before", when: "editorFocus")
        k("cmd+j", "join_lines", when: "editorFocus")
        k("cmd+/", "toggle_comment", when: "editorFocus")
        k("cmd+alt+/", "toggle_block_comment", when: "editorFocus")
        k("cmd+]", "indent", when: "editorFocus")
        k("cmd+[", "unindent", when: "editorFocus")
        k("cmd+k cmd+u", "upper_case", when: "editorFocus")
        k("cmd+k cmd+l", "lower_case", when: "editorFocus")
        k("ctrl+t", "transpose", when: "editorFocus")
        k("f5", "sort_lines", when: "editorFocus")
        k("ctrl+f5", "sort_lines_case_sensitive", when: "editorFocus")
        k("cmd+k cmd+backspace", "delete_to_line_start", when: "editorFocus")
        k("ctrl+k", "delete_to_line_end", when: "editorFocus")
        k("ctrl+space", "auto_complete", when: "editorFocus")
        k("cmd+shift+v", "paste_and_indent", when: "editorFocus")

        // Folding
        k("cmd+alt+[", "fold", when: "editorFocus")
        k("cmd+alt+]", "unfold", when: "editorFocus")
        k("cmd+k cmd+0", "unfold_all", when: "editorFocus")
        k("cmd+k cmd+j", "unfold_all", when: "editorFocus")
        for i in 1...9 { k("cmd+k cmd+\(i)", "fold_by_level", ["level": "\(i)"], when: "editorFocus") }

        // Find
        k("cmd+f", "show_find")
        k("cmd+alt+f", "show_replace")
        k("cmd+g", "find_next")
        k("cmd+shift+g", "find_prev")
        k("cmd+e", "use_selection_for_find")
        k("cmd+shift+f", "find_in_files")
        k("escape", "hide_find", when: "findVisible && !multipleSelections")

        // Code intelligence
        k("f2", "rename_symbol", when: "editorFocus")
        k("cmd+.", "code_actions", when: "editorFocus")
        k("cmd+k cmd+f", "format_document", when: "editorFocus")
        k("cmd+k cmd+i", "show_hover", when: "editorFocus")
        k("ctrl+shift+space", "signature_help", when: "editorFocus")
        k("f8", "next_diagnostic", when: "editorFocus")
        k("shift+f8", "prev_diagnostic", when: "editorFocus")

        // View & layout
        k("cmd+k cmd+b", "toggle_side_bar")
        k("cmd+0", "focus_side_bar")
        k("ctrl+shift+g", "show_changes")
        k("ctrl+`", "toggle_terminal")
        k("cmd+k cmd+m", "toggle_problems")
        k("cmd+alt+1", "set_layout", ["columns": "1"])
        k("cmd+alt+2", "set_layout", ["columns": "2"])
        k("cmd+alt+3", "set_layout", ["columns": "3"])
        k("cmd+alt+4", "set_layout", ["columns": "4"])
        for i in 1...4 {
            k("ctrl+\(i)", "focus_group", ["group": "\(i)"])
            k("ctrl+shift+\(i)", "move_to_group", ["group": "\(i)"])
        }
        k("cmd+=", "increase_font_size")
        k("cmd+-", "decrease_font_size")
        k("cmd+k cmd+w", "toggle_word_wrap")
        k("ctrl+cmd+f", "toggle_full_screen")
        return b
    }()
}
