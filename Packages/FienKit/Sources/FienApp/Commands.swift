import AppKit
import FienEditor
import FienEditorView
import FienGit
import FienSettings
import FienWorkspace

/// A named, bindable action.
@MainActor
public struct Command {
    public let id: String
    public let title: String
    public let category: String
    /// Hidden from the palette (parameterized helpers like select_tab).
    public let hidden: Bool
    let run: @MainActor (CommandContext) -> Void
    let isEnabled: (@MainActor (CommandContext) -> Bool)?
}

@MainActor
public struct CommandContext {
    public let window: WorkspaceWindowController?
    public let args: [String: String]
    var editorView: EditorView? { window?.activeEditorView }
    var editor: Editor? { window?.activeEditorView?.editor }
    /// The active text document (nil when a non-text tab such as Settings is active).
    var document: Document? { window?.workspace.activeDocument.flatMap { $0.kind == .text ? $0 : nil } }
}

@MainActor
public final class CommandRegistry {
    private(set) var byID: [String: Command] = [:]
    private(set) var ordered: [Command] = []

    func add(_ id: String, _ title: String, _ category: String, hidden: Bool = false,
             enabled: (@MainActor (CommandContext) -> Bool)? = nil, _ run: @escaping @MainActor (CommandContext) -> Void) {
        let c = Command(id: id, title: title, category: category, hidden: hidden, run: run, isEnabled: enabled)
        if byID[id] == nil { ordered.append(c) } else if let i = ordered.firstIndex(where: { $0.id == id }) { ordered[i] = c }
        byID[id] = c
    }

    /// Editor command helper: runs only with an active editor and records a jump point when asked.
    func editor(_ id: String, _ title: String, _ category: String = "Edit", hidden: Bool = false, _ run: @escaping @MainActor (Editor, CommandContext) -> Void) {
        add(id, title, category, hidden: hidden, enabled: { $0.editor != nil }) { ctx in
            guard let e = ctx.editor else { return }
            run(e, ctx)
            ctx.editorView?.scrollToCaret()
        }
    }

    @discardableResult
    public func run(_ id: String, args: [String: String] = [:], window: WorkspaceWindowController? = nil) -> Bool {
        guard let c = byID[id] else { NSSound.beep(); return false }
        let ctx = CommandContext(window: window ?? AppController.shared.activeWindow, args: args)
        if let en = c.isEnabled, !en(ctx) { return false }
        c.run(ctx)
        return true
    }

    func isEnabled(_ id: String, window: WorkspaceWindowController?) -> Bool {
        guard let c = byID[id] else { return false }
        return c.isEnabled?(CommandContext(window: window, args: [:])) ?? true
    }

    var paletteCommands: [Command] { ordered.filter { !$0.hidden } }
}

/// Registers every built-in command.
@MainActor
enum Commands {
    static func registerAll(in r: CommandRegistry) {
        let app = AppController.shared

        // MARK: File
        r.add("new_file", "New File", "File") { ctx in
            if let w = ctx.window { _ = w.workspace.newUntitled(); w.focusEditor() } else { app.newWindow(root: nil) }
        }
        r.add("new_window", "New Window", "File") { _ in app.newWindow(root: nil) }
        r.add("open", "Open…", "File") { ctx in
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = true
            p.allowsMultipleSelection = true
            if p.runModal() == .OK { app.open(urls: p.urls, newWindow: false) }
        }
        r.add("open_folder", "Open Folder…", "File") { _ in
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            if p.runModal() == .OK, let u = p.url { app.open(urls: [u], newWindow: false) }
        }
        r.add("add_folder", "Add Folder to Project…", "File") { ctx in ctx.window?.chooseFoldersToAdd() }
        r.add("save", "Save", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.save(ctx.document) }
        r.add("save_as", "Save As…", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.saveAs(ctx.document) }
        r.add("save_all", "Save All", "File") { ctx in ctx.window?.saveAll() }
        r.add("close_tab", "Close Tab", "File") { ctx in
            // ⌘W in any other window (About, panels…) closes that window, never a tab behind it.
            if let key = NSApp.keyWindow, !(key.windowController is WorkspaceWindowController) {
                key.performClose(nil); return
            }
            guard let w = ctx.window else { NSApp.keyWindow?.performClose(nil); return }
            if let d = w.workspace.activeDocument { w.closeTab(d, in: w.workspace.activeGroup) } else { w.window?.performClose(nil) }
        }
        r.add("close_other_tabs", "Close Other Tabs", "File") { ctx in
            guard let w = ctx.window, let cur = w.workspace.activeDocument else { return }
            let g = w.workspace.activeGroup
            for d in g.tabs where d.id != cur.id { guard w.closeTab(d, in: g) else { break } }  // stop on Cancel
        }
        r.add("close_all_tabs", "Close All Tabs", "File") { ctx in
            guard let w = ctx.window else { return }
            outer: for g in w.workspace.groups { for d in g.tabs { guard w.closeTab(d, in: g) else { break outer } } }  // stop on Cancel
        }
        r.add("close_window", "Close Window", "File") { _ in NSApp.keyWindow?.performClose(nil) }
        r.add("reopen_closed_tab", "Reopen Closed Tab", "File") { ctx in
            guard let u = app.closedTabs.popLast() else { return }
            ctx.window?.openFile(u)
        }
        r.add("revert_file", "Revert File", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let d = ctx.document, let w = ctx.window else { return }
            try? d.reloadFromDisk(settings: w.workspace.settings)
        }
        r.add("reveal_in_finder", "Reveal in Finder", "File", enabled: { $0.document?.url != nil }) { ctx in
            if let u = ctx.document?.url { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        }
        r.add("reveal_in_side_bar", "Reveal in Side Bar", "File", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.revealActiveInSidebar() }
        r.add("copy_path", "Copy File Path", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let p = ctx.document?.url?.path else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(p, forType: .string)
        }
        r.add("copy_relative_path", "Copy Relative Path", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let u = ctx.document?.url else { return }
            // Relative to the file's own project folder (no folder-name prefix).
            let p = u.path
            let root = ctx.window?.workspace.folder(containing: u)?.url.path
            let rel = root.map { p.hasPrefix($0 + "/") ? String(p.dropFirst($0.count + 1)) : p } ?? p
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rel, forType: .string)
        }
        r.add("show_preferences", "Preferences: Settings", "Preferences") { _ in app.showPreferences() }
        r.add("open_settings_file", "Preferences: Open settings.json", "Preferences") { _ in app.open(urls: [app.settings.fileURL], newWindow: false) }
        r.add("open_keymap_file", "Preferences: Open keymap.json", "Preferences") { _ in app.open(urls: [app.keymap.fileURL], newWindow: false) }
        r.add("show_keybindings", "Preferences: Key Bindings", "Preferences") { _ in app.showPreferences(tab: .keybindings) }
        r.add("show_language_servers", "Language Servers: Manage…", "Preferences") { _ in app.showPreferences(tab: .languageServers) }
        r.add("open_themes_folder", "Preferences: Open Themes Folder", "Preferences") { _ in
            try? FileManager.default.createDirectory(at: app.themes.userThemesDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(app.themes.userThemesDirectory)
        }
        r.add("select_theme", "Theme: Select or Browse Themes…", "Theme") { ctx in ctx.window?.showPalette(.themes) }
        r.add("browse_themes", "Theme: Open Theme Gallery", "Theme") { _ in app.showPreferences(tab: .themes) }
        r.add("install_cli", "Install ‘fien’ Command Line Tool", "Preferences") { _ in app.installCommandLineTool() }

        // MARK: Navigation / palette
        r.add("show_command_palette", "Command Palette", "Go") { ctx in ctx.window?.showPalette(.commands) }
        r.add("goto_anything", "Goto Anything", "Go") { ctx in ctx.window?.showPalette(.files) }
        r.add("goto_symbol", "Goto Symbol in File", "Go") { ctx in ctx.window?.showPalette(.symbols) }
        r.add("goto_workspace_symbol", "Goto Symbol in Project", "Go") { ctx in ctx.window?.showPalette(.workspaceSymbols) }
        r.add("goto_line", "Goto Line", "Go") { ctx in ctx.window?.showPalette(.line) }
        r.add("jump_back", "Jump Back", "Go") { ctx in ctx.window?.jump(back: true) }
        r.add("jump_forward", "Jump Forward", "Go") { ctx in ctx.window?.jump(back: false) }
        r.add("goto_definition", "Goto Definition", "Go", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDefinition() }
        r.add("find_references", "Find References", "Go", enabled: { $0.editor != nil }) { ctx in ctx.window?.findReferences() }
        r.add("select_tab", "Select Tab", "View", hidden: true) { ctx in
            guard let w = ctx.window, let i = Int(ctx.args["index"] ?? "") else { return }
            let g = w.workspace.activeGroup
            guard !g.tabs.isEmpty else { return }
            // User key bindings may pass any index ("0", "-3", "42"): bounds-check, never trap.
            let idx = i == 9 ? g.tabs.count - 1 : i - 1
            if g.tabs.indices.contains(idx) { w.workspace.select(g.tabs[idx], in: g); w.focusEditor() }
        }
        r.add("next_tab", "Next Tab", "View") { ctx in ctx.window?.workspace.nextTab(1); ctx.window?.focusEditor() }
        r.add("prev_tab", "Previous Tab", "View") { ctx in ctx.window?.workspace.nextTab(-1); ctx.window?.focusEditor() }
        r.add("next_tab_mru", "Next Tab (Recent)", "View", hidden: true) { ctx in ctx.window?.workspace.nextTab(1); ctx.window?.focusEditor() }
        r.add("prev_tab_mru", "Previous Tab (Recent)", "View", hidden: true) { ctx in ctx.window?.workspace.nextTab(-1); ctx.window?.focusEditor() }

        // MARK: Selection
        r.editor("find_under_expand", "Quick Add Next", "Selection") { e, _ in e.addNextOccurrence() }
        r.editor("find_under_expand_skip", "Quick Skip Next", "Selection") { e, _ in e.addNextOccurrence(skipCurrent: true) }
        r.editor("find_all_under", "Quick Find All", "Selection") { e, _ in e.selectAllOccurrences() }
        r.editor("select_all", "Select All", "Selection") { e, _ in e.selectAll() }
        r.editor("expand_selection_to_line", "Expand Selection to Line", "Selection") { e, _ in e.expandToLine() }
        r.editor("split_selection_into_lines", "Split Selection into Lines", "Selection") { e, _ in e.splitIntoLines() }
        r.editor("add_cursor_above", "Add Cursor Above", "Selection") { e, _ in e.addCursor(below: false) }
        r.editor("add_cursor_below", "Add Cursor Below", "Selection") { e, _ in e.addCursor(below: true) }
        r.editor("single_selection", "Single Selection", "Selection") { e, _ in e.singleSelection() }
        r.editor("expand_selection_to_brackets", "Expand Selection to Brackets", "Selection") { e, _ in e.expandToBrackets() }
        r.editor("move_to_bracket", "Jump to Matching Bracket", "Go") { e, _ in e.jumpToMatchingBracket() }
        r.editor("expand_selection_to_scope", "Expand Selection to Scope", "Selection") { e, ctx in
            guard let h = ctx.document?.highlighter else { e.expandToBrackets(); return }
            let s = e.selections.map { sel in
                guard let r = h.expandSelection(sel.range) else { return sel }
                return Selection(anchor: r.lowerBound, head: r.upperBound)
            }
            e.setSelections(s)
        }
        r.editor("expand_selection_to_indentation", "Expand Selection to Indentation", "Selection") { e, _ in
            let line = e.buffer.line(at: e.selections.primary.head)
            if let f = e.foldRange(at: max(0, line - 1)) ?? e.enclosingFold(of: line) {
                e.setSelection(Selection(anchor: e.buffer.lineStart(f.header + 1), head: e.buffer.lineEnd(f.end)))
            }
        }

        // MARK: Editing
        r.editor("undo", "Undo") { e, _ in e.undo() }
        r.editor("redo", "Redo") { e, _ in e.redo() }
        r.editor("duplicate_line", "Duplicate Line") { e, _ in e.duplicate() }
        r.editor("delete_line", "Delete Line") { e, _ in e.deleteLines() }
        r.editor("swap_line_up", "Swap Line Up") { e, _ in e.moveLines(up: true) }
        r.editor("swap_line_down", "Swap Line Down") { e, _ in e.moveLines(up: false) }
        r.editor("insert_line_after", "Insert Line After") { e, _ in e.insertLine(above: false) }
        r.editor("insert_line_before", "Insert Line Before") { e, _ in e.insertLine(above: true) }
        r.editor("join_lines", "Join Lines") { e, _ in e.joinLines() }
        r.editor("toggle_comment", "Toggle Comment") { e, _ in e.toggleLineComment() }
        r.editor("toggle_block_comment", "Toggle Block Comment") { e, _ in e.toggleBlockComment() }
        r.editor("indent", "Indent") { e, _ in e.indentLines() }
        r.editor("unindent", "Unindent") { e, _ in e.outdentLines() }
        r.editor("upper_case", "Convert Case: Upper Case") { e, _ in e.transformCase(.upper) }
        r.editor("lower_case", "Convert Case: Lower Case") { e, _ in e.transformCase(.lower) }
        r.editor("title_case", "Convert Case: Title Case") { e, _ in e.transformCase(.title) }
        r.editor("swap_case", "Convert Case: Swap Case") { e, _ in e.transformCase(.swap) }
        r.editor("transpose", "Transpose") { e, _ in e.transpose() }
        r.editor("sort_lines", "Sort Lines") { e, _ in e.sortLines() }
        r.editor("sort_lines_case_sensitive", "Sort Lines (Case Sensitive)") { e, _ in e.sortLines(caseSensitive: true) }
        r.editor("reverse_lines", "Reverse Lines") { e, _ in e.sortLines(reverse: true) }
        r.editor("unique_lines", "Sort Lines, Remove Duplicates") { e, _ in e.sortLines(unique: true) }
        r.editor("delete_to_line_start", "Delete to Line Start") { e, _ in e.deleteToLineStart() }
        r.editor("delete_to_line_end", "Delete to Line End") { e, _ in e.deleteToLineEnd() }
        r.editor("trim_trailing_whitespace", "Trim Trailing Whitespace") { e, _ in e.transact(e.trimTrailingWhitespaceEdits()) }
        r.editor("paste_and_indent", "Paste and Indent") { e, ctx in ctx.window?.pasteAndIndent() }
        r.add("auto_complete", "Trigger Completion", "Edit", enabled: { $0.editor != nil }) { ctx in ctx.window?.triggerCompletion(character: nil) }

        // MARK: Folding
        r.editor("fold", "Fold", "Code Folding") { e, _ in e.foldAtCarets() }
        r.editor("unfold", "Unfold", "Code Folding") { e, _ in e.unfoldAtCarets() }
        r.editor("unfold_all", "Unfold All", "Code Folding") { e, _ in e.unfoldAll() }
        r.editor("fold_all", "Fold All", "Code Folding") { e, _ in e.foldAll() }
        r.editor("fold_by_level", "Fold by Level", "Code Folding", hidden: true) { e, ctx in e.foldAll(level: Int(ctx.args["level"] ?? "1") ?? 1) }

        // MARK: Find
        r.add("show_find", "Find…", "Find") { ctx in ctx.window?.showFind(replace: false) }
        r.add("show_replace", "Replace…", "Find") { ctx in ctx.window?.showFind(replace: true) }
        r.add("find_next", "Find Next", "Find") { ctx in ctx.window?.findNext(previous: false) }
        r.add("find_prev", "Find Previous", "Find") { ctx in ctx.window?.findNext(previous: true) }
        r.add("use_selection_for_find", "Use Selection for Find", "Find") { ctx in ctx.window?.findBar.useSelectionForFind() }
        r.add("hide_find", "Hide Find Bar", "Find", hidden: true) { ctx in ctx.window?.hideFind() }
        r.add("find_in_files", "Find in Files…", "Find") { ctx in ctx.window?.showProjectSearch() }

        // MARK: Code intelligence
        r.add("rename_symbol", "Rename Symbol…", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.renameSymbol() }
        r.add("code_actions", "Code Actions…", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.showCodeActions() }
        r.add("format_document", "Format Document", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.formatDocument() }
        r.add("show_hover", "Show Hover Info", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.showHoverAtCaret() }
        r.add("signature_help", "Show Signature Help", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.requestSignatureHelp(trigger: nil) }
        r.add("next_diagnostic", "Next Problem", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDiagnostic(forward: true) }
        r.add("prev_diagnostic", "Previous Problem", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDiagnostic(forward: false) }
        r.add("restart_language_servers", "Language Servers: Restart", "Code") { ctx in
            guard let w = ctx.window else { return }
            Task { await w.workspace.lsp.restartAll() }
        }
        r.add("show_lsp_log", "Language Servers: Show Log", "Code") { ctx in ctx.window?.togglePanel(.output, show: true) }

        // MARK: Source Control
        let hasRepo: @MainActor (CommandContext) -> Bool = { $0.window?.activeGit != nil }
        r.add("show_changes", "Show Changes", "Source Control") { ctx in
            guard let w = ctx.window else { return }
            if w.ui.sidebarVisible && w.ui.sidebarMode == .changes { w.ui.sidebarMode = .files } else { w.showChanges() }
        }
        r.add("show_files", "Show Files", "Source Control") { ctx in ctx.window?.ui.sidebarVisible = true; ctx.window?.ui.sidebarMode = .files }
        r.add("git_switch_branch", "Switch Branch…", "Source Control", enabled: hasRepo) { ctx in ctx.window?.showBranchPicker() }
        r.add("git_create_branch", "Create Branch…", "Source Control", enabled: hasRepo) { ctx in ctx.window?.promptCreateBranch() }
        r.add("git_fetch", "Fetch", "Source Control", enabled: hasRepo) { ctx in ctx.window?.sync(.fetch) }
        r.add("git_pull", "Pull", "Source Control", enabled: hasRepo) { ctx in ctx.window?.sync(.pull) }
        r.add("git_push", "Push", "Source Control", enabled: hasRepo) { ctx in ctx.window?.sync(.push) }
        r.add("git_open_changes", "Open Changes", "Source Control", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.openChangesForActiveFile() }
        r.add("git_file_history", "File History…", "Source Control",
              enabled: { $0.window?.workspace.activeDocument?.url != nil || $0.window?.workspace.activeDocument?.diff != nil }) { ctx in
            ctx.window?.showFileHistory()
        }
        r.add("diff_toggle_layout", "Diff: Toggle Unified/Side by Side", "Source Control") { _ in
            app.settings.update(\.diffLayout, app.settings.settings.diffLayout == .unified ? .sideBySide : .unified)
        }
        r.add("git_stage_file", "Stage File", "Source Control", enabled: { $0.document?.url != nil }) { ctx in
            guard let w = ctx.window, let u = ctx.document?.url, let f = w.workspace.folder(containing: u),
                  let rel = f.git.repository?.relativePath(for: u) else { return }
            w.stage([GitChange(path: rel, area: .unstaged, code: "M")], in: f.git)
        }
        r.add("git_unstage_file", "Unstage File", "Source Control", enabled: { $0.document?.url != nil }) { ctx in
            guard let w = ctx.window, let u = ctx.document?.url, let f = w.workspace.folder(containing: u),
                  let rel = f.git.repository?.relativePath(for: u) else { return }
            w.unstage([GitChange(path: rel, area: .staged, code: "M")], in: f.git)
        }

        // MARK: View
        r.add("toggle_side_bar", "Toggle Side Bar", "View") { ctx in ctx.window?.ui.sidebarVisible.toggle() }
        r.add("focus_side_bar", "Focus Side Bar", "View") { ctx in ctx.window?.ui.sidebarVisible = true; ctx.window?.ui.focusSidebarRequest += 1 }
        r.add("toggle_terminal", "Open Terminal", "Terminal") { ctx in ctx.window?.openTerminal() }
        r.add("new_terminal", "New Terminal", "Terminal") { ctx in ctx.window?.newTerminal() }
        r.add("toggle_problems", "Toggle Problems", "View") { ctx in ctx.window?.togglePanel(.problems) }
        r.add("toggle_search_panel", "Toggle Find in Files Panel", "View") { ctx in ctx.window?.togglePanel(.search) }
        r.add("hide_panel", "Hide Panel", "View") { ctx in ctx.window?.ui.panel = nil; ctx.window?.focusEditor() }
        r.add("set_layout", "Layout", "View", hidden: true) { ctx in ctx.window?.workspace.setLayout(columns: Int(ctx.args["columns"] ?? "1") ?? 1) }
        r.add("layout_single", "Layout: Single", "View") { ctx in ctx.window?.workspace.setLayout(columns: 1) }
        r.add("layout_two_columns", "Layout: Two Columns", "View") { ctx in ctx.window?.workspace.setLayout(columns: 2, axis: .horizontal) }
        r.add("layout_three_columns", "Layout: Three Columns", "View") { ctx in ctx.window?.workspace.setLayout(columns: 3, axis: .horizontal) }
        r.add("layout_two_rows", "Layout: Two Rows", "View") { ctx in ctx.window?.workspace.setLayout(columns: 2, axis: .vertical) }
        r.add("split_right", "Split Editor Right", "View") { ctx in ctx.window?.workspace.splitActive(axis: .horizontal); ctx.window?.focusEditor() }
        r.add("split_down", "Split Editor Down", "View") { ctx in ctx.window?.workspace.splitActive(axis: .vertical); ctx.window?.focusEditor() }
        r.add("focus_group", "Focus Group", "View", hidden: true) { ctx in
            ctx.window?.workspace.focusGroup((Int(ctx.args["group"] ?? "1") ?? 1) - 1); ctx.window?.focusEditor()
        }
        r.add("move_to_group", "Move Tab to Group", "View", hidden: true) { ctx in
            // Bounds-check user-supplied group numbers ("0" would index -1; huge ones would create
            // that many groups).
            guard let g = Int(ctx.args["group"] ?? "1"), (1...9).contains(g) else { NSSound.beep(); return }
            ctx.window?.workspace.moveActiveTab(toGroup: g - 1); ctx.window?.focusEditor()
        }
        r.add("increase_font_size", "Font: Increase Size", "View") { _ in app.settings.update(\.fontSize, min(72, app.settings.settings.fontSize + 1)) }
        r.add("decrease_font_size", "Font: Decrease Size", "View") { _ in app.settings.update(\.fontSize, max(6, app.settings.settings.fontSize - 1)) }
        r.add("reset_font_size", "Font: Reset Size", "View") { _ in app.settings.update(\.fontSize, 13) }
        r.add("toggle_word_wrap", "Toggle Word Wrap", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.toggleWordWrap() }
        r.add("toggle_full_screen", "Toggle Full Screen", "View") { ctx in ctx.window?.window?.toggleFullScreen(nil) }
        r.add("set_syntax", "Set Syntax…", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.languages) }
        r.add("reopen_with_encoding", "Reopen with Encoding…", "File", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.showPalette(.encodings) }
        r.add("set_line_endings", "Set Line Endings…", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.lineEndings) }
        r.add("set_indentation", "Indentation…", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.indentation) }
        r.add("convert_indentation_to_spaces", "Indentation: Convert to Spaces", "View", enabled: { $0.editor != nil }) { ctx in ctx.window?.convertIndentation(toSpaces: true) }
        r.add("convert_indentation_to_tabs", "Indentation: Convert to Tabs", "View", enabled: { $0.editor != nil }) { ctx in ctx.window?.convertIndentation(toSpaces: false) }
    }
}
