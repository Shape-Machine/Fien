import AppKit
import FienSettings

/// Routes menu items to registered commands.
@MainActor
final class MenuDispatcher: NSObject, NSMenuItemValidation {
    static let shared = MenuDispatcher()

    @objc func runCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let args = (sender.toolTip?.isEmpty == false) ? parseArgs(sender.toolTip!) : [:]
        AppController.shared.commands.run(id, args: args)
    }

    @objc func openRecent(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        AppController.shared.open(urls: [URL(fileURLWithPath: p)], newWindow: false)
    }

    private func parseArgs(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in s.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(runCommand(_:)), let id = item.representedObject as? String else { return true }
        let app = AppController.shared
        let w = app.activeWindow
        if id == "toggle_side_bar" { item.state = (w?.ui.sidebarVisible ?? false) ? .on : .off }
        if id == "toggle_word_wrap" { item.state = (w?.activeEditorView?.style.wordWrap ?? false) ? .on : .off }
        return app.commands.isEnabled(id, window: w)
    }
}

@MainActor
enum MainMenu {
    static func build(commands: CommandRegistry, keymap: KeymapStore) -> NSMenu {
        let main = NSMenu()
        func cmd(_ id: String, _ title: String? = nil, args: [String: String]? = nil) -> NSMenuItem {
            let t = title ?? commands.byID[id]?.title ?? id
            let item = NSMenuItem(title: t, action: #selector(MenuDispatcher.runCommand(_:)), keyEquivalent: "")
            item.target = MenuDispatcher.shared
            item.representedObject = id
            if let args { item.toolTip = args.map { "\($0.key)=\($0.value)" }.joined(separator: ";") }
            applyShortcut(item, command: id, args: args, keymap: keymap)
            return item
        }
        func std(_ title: String, _ action: Selector, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let m = NSMenu(title: title)
            for i in items { m.addItem(i) }
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.submenu = m
            return it
        }
        let sep = { NSMenuItem.separator() }

        // App
        let appName = "Fien"
        main.addItem(submenu(appName, [
            std("About \(appName)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            sep(),
            cmd("show_preferences", "Settings…"),
            cmd("show_keybindings", "Key bindings"),
            cmd("show_language_servers", "Language servers"),
            cmd("install_cli", "Install fien command"),
            sep(),
            {
                let s = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
                s.submenu = NSMenu(title: "Services")
                NSApp.servicesMenu = s.submenu
                return s
            }(),
            sep(),
            std("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"),
            std("Hide others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            std("Show all", #selector(NSApplication.unhideAllApplications(_:))),
            sep(),
            std("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"),
        ]))

        // File
        let recent = NSMenu(title: "Open recent")
        for p in AppController.shared.recentFolders.prefix(15) {
            let i = NSMenuItem(title: (p as NSString).abbreviatingWithTildeInPath, action: #selector(MenuDispatcher.openRecent(_:)), keyEquivalent: "")
            i.target = MenuDispatcher.shared
            i.representedObject = p
            recent.addItem(i)
        }
        let recentItem = NSMenuItem(title: "Open recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        main.addItem(submenu("File", [
            cmd("new_file"), cmd("new_window"), sep(),
            cmd("open"), cmd("open_folder"), cmd("add_folder"), recentItem, cmd("reopen_closed_tab"), sep(),
            cmd("save"), cmd("save_as"), cmd("save_all"), cmd("revert_file"), sep(),
            cmd("reopen_with_encoding"), cmd("set_line_endings"), sep(),
            cmd("reveal_in_finder"), cmd("reveal_in_side_bar"), cmd("copy_path"), cmd("copy_relative_path"), sep(),
            cmd("close_tab"), cmd("close_other_tabs"), cmd("close_all_tabs"), cmd("toggle_pin_tab"), cmd("close_window"),
        ]))

        // Edit
        main.addItem(submenu("Edit", [
            std("Undo", Selector(("undo:")), "z"),
            std("Redo", Selector(("redo:")), "z", [.command, .shift]),
            sep(),
            std("Cut", #selector(NSText.cut(_:)), "x"),
            std("Copy", #selector(NSText.copy(_:)), "c"),
            std("Paste", #selector(NSText.paste(_:)), "v"),
            cmd("paste_and_indent"),
            std("Select all", #selector(NSText.selectAll(_:)), "a"),
            sep(),
            submenu("Line", [cmd("indent"), cmd("unindent"), cmd("duplicate_line"), cmd("delete_line"), cmd("swap_line_up"),
                             cmd("swap_line_down"), cmd("join_lines"), cmd("insert_line_after"), cmd("insert_line_before")]),
            submenu("Comment", [cmd("toggle_comment"), cmd("toggle_block_comment")]),
            submenu("Text", [cmd("delete_to_line_start"), cmd("delete_to_line_end"), cmd("transpose"), cmd("trim_trailing_whitespace")]),
            submenu("Convert case", [cmd("upper_case", "Uppercase"), cmd("lower_case", "Lowercase"), cmd("title_case", "Title case"), cmd("swap_case", "Swap case")]),
            submenu("Sort", [cmd("sort_lines"), cmd("sort_lines_case_sensitive"), cmd("reverse_lines"), cmd("unique_lines")]),
            submenu("Code folding", [cmd("fold"), cmd("unfold"), cmd("fold_all"), cmd("unfold_all")]),
            sep(),
            cmd("auto_complete"),
            {
                let i = NSMenuItem(title: "Emoji & symbols", action: #selector(NSApplication.orderFrontCharacterPalette(_:)), keyEquivalent: " ")
                i.keyEquivalentModifierMask = [.control, .command]
                return i
            }(),
        ]))

        // Selection
        main.addItem(submenu("Selection", [
            cmd("split_selection_into_lines"), cmd("add_cursor_above"), cmd("add_cursor_below"), cmd("single_selection"), sep(),
            cmd("expand_selection_to_line"), cmd("expand_selection_to_scope"), cmd("expand_selection_to_brackets"),
            cmd("expand_selection_to_indentation"), sep(),
            cmd("find_under_expand"), cmd("find_under_expand_skip"), cmd("find_all_under"),
        ]))

        // Find
        main.addItem(submenu("Find", [
            cmd("show_find"), cmd("show_replace"), cmd("find_next"), cmd("find_prev"), cmd("use_selection_for_find"), sep(),
            cmd("find_in_files"),
        ]))

        // View
        main.addItem(submenu("View", [
            cmd("show_command_palette"), sep(),
            cmd("toggle_side_bar"), cmd("toggle_terminal"), cmd("new_terminal"), cmd("rename_terminal"), cmd("toggle_problems"), cmd("toggle_search_panel"), sep(),
            submenu("Layout", [cmd("layout_single", "Single"), cmd("layout_two_columns", "Two columns"), cmd("layout_three_columns", "Three columns"), cmd("layout_two_rows", "Two rows"),
                               sep(), cmd("split_right"), cmd("split_down")]),
            cmd("set_syntax"), cmd("set_indentation"), cmd("toggle_word_wrap"), sep(),
            cmd("increase_font_size", "Increase font size"), cmd("decrease_font_size", "Decrease font size"), cmd("reset_font_size", "Reset font size"), sep(),
            cmd("select_theme", "Select theme…"),
            cmd("toggle_full_screen"),
        ]))

        // Go
        main.addItem(submenu("Go", [
            cmd("goto_anything"), cmd("goto_symbol"), cmd("goto_workspace_symbol"), cmd("goto_line"), sep(),
            cmd("goto_definition"), cmd("find_references"), cmd("move_to_bracket"), sep(),
            cmd("jump_back"), cmd("jump_forward"), sep(),
            cmd("next_tab"), cmd("prev_tab"), cmd("next_diagnostic"), cmd("prev_diagnostic"),
        ]))

        // Code
        main.addItem(submenu("Code", [
            cmd("rename_symbol"), cmd("code_actions"), cmd("format_document"), cmd("show_hover"), cmd("signature_help"), sep(),
            cmd("restart_language_servers", "Restart language servers"), cmd("show_lsp_log", "Show language server log"),
            cmd("show_language_servers", "Language servers"),
        ]))

        // Git
        main.addItem(submenu("Git", [
            cmd("show_changes"), sep(),
            cmd("git_open_changes"), cmd("git_stage_file"), cmd("git_unstage_file"), cmd("git_file_history"), sep(),
            cmd("git_switch_branch"), cmd("git_create_branch"), sep(),
            cmd("git_fetch"), cmd("git_pull"), cmd("git_push"),
        ]))

        // Window
        let windowMenu = submenu("Window", [
            std("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            std("Zoom", #selector(NSWindow.performZoom(_:))),
            sep(),
            std("Bring all to front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = windowMenu.submenu
        main.addItem(windowMenu)
        let help = submenu("Help", [])
        NSApp.helpMenu = help.submenu
        main.addItem(help)
        return main
    }

    /// Shows the first single-stroke binding as the item's key equivalent.
    static func applyShortcut(_ item: NSMenuItem, command: String, args: [String: String]?, keymap: KeymapStore) {
        let matches = keymap.resolver.allBindings.filter { $0.command == command && ($0.args ?? [:]) == (args ?? [:]) }
        for b in matches {
            guard let seq = KeySequence.parse(b.keys), seq.strokes.count == 1, let s = seq.strokes.first else { continue }
            guard let (key, mods) = keyEquivalent(for: s) else { continue }
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = mods
            return
        }
    }

    static func keyEquivalent(for s: KeyStroke) -> (String, NSEvent.ModifierFlags)? {
        var mods: NSEvent.ModifierFlags = []
        if s.command { mods.insert(.command) }
        if s.control { mods.insert(.control) }
        if s.option { mods.insert(.option) }
        if s.shift { mods.insert(.shift) }
        let key: String
        switch s.key {
        case "enter": key = "\r"
        case "tab": key = "\t"
        case "escape": key = "\u{1b}"
        case "space": key = " "
        case "backspace": key = "\u{8}"
        case "delete": key = "\u{7f}"
        case "up": key = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
        case "down": key = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))
        case "left": key = String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))
        case "right": key = String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))
        default:
            if s.key.hasPrefix("f"), let n = Int(s.key.dropFirst()), (1...20).contains(n) {
                key = String(Character(UnicodeScalar(NSF1FunctionKey + n - 1)!))
            } else if s.key.count == 1 {
                key = s.key
            } else { return nil }
        }
        // Menus can't show modifier-less letter shortcuts sensibly.
        if mods.isEmpty && key.count == 1 && key.first!.isLetter { return nil }
        return (key, mods)
    }
}
