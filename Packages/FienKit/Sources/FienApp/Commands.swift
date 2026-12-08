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
        r.add("new_file", "New file", "File") { ctx in
            if let w = ctx.window { _ = w.workspace.newUntitled(); w.focusEditor() } else { app.newWindow(root: nil) }
        }
        r.add("new_window", "New window", "File") { _ in app.newWindow(root: nil) }
        r.add("open", "Open…", "File") { ctx in
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = true
            p.allowsMultipleSelection = true
            if p.runModal() == .OK { app.open(urls: p.urls, newWindow: false) }
        }
        r.add("open_folder", "Open folder…", "File") { _ in
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            if p.runModal() == .OK, let u = p.url { app.open(urls: [u], newWindow: false) }
        }
        r.add("add_folder", "Add folder to project…", "File") { ctx in ctx.window?.chooseFoldersToAdd() }
        r.add("save", "Save", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.save(ctx.document) }
        r.add("save_as", "Save as…", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.saveAs(ctx.document) }
        r.add("save_all", "Save all", "File") { ctx in ctx.window?.saveAll() }
        r.add("close_tab", "Close tab", "File") { ctx in
            // ⌘W in any other window (About, panels…) closes that window, never a tab behind it.
            if let key = NSApp.keyWindow, !(key.windowController is WorkspaceWindowController) {
                key.performClose(nil); return
            }
            guard let w = ctx.window else { NSApp.keyWindow?.performClose(nil); return }
            if let d = w.workspace.activeDocument { w.closeTab(d, in: w.workspace.activeGroup) } else { w.window?.performClose(nil) }
        }
        r.add("close_other_tabs", "Close other tabs", "File") { ctx in
            guard let w = ctx.window, let cur = w.workspace.activeDocument else { return }
            let g = w.workspace.activeGroup
            for d in g.tabs where d.id != cur.id && !g.isPinned(d) { guard w.closeTab(d, in: g) else { break } }  // stop on Cancel
        }
        r.add("close_all_tabs", "Close all tabs", "File") { ctx in
            guard let w = ctx.window else { return }
            outer: for g in w.workspace.groups { for d in g.tabs where !g.isPinned(d) { guard w.closeTab(d, in: g) else { break outer } } }  // stop on Cancel
        }
        r.add("toggle_pin_tab", "Pin or unpin tab", "File", enabled: { $0.window?.workspace.activeDocument != nil }) { ctx in
            guard let w = ctx.window, let d = w.workspace.activeDocument else { return }
            w.togglePin(d, in: w.workspace.activeGroup)
        }
        r.add("close_window", "Close window", "File") { _ in NSApp.keyWindow?.performClose(nil) }
        r.add("reopen_closed_tab", "Reopen closed tab", "File") { ctx in
            guard let u = app.closedTabs.popLast() else { return }
            ctx.window?.openFile(u)
        }
        r.add("revert_file", "Revert file", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let d = ctx.document, let w = ctx.window else { return }
            do {
                try d.reloadFromDisk(settings: w.workspace.settings)
                w.showStatus("Reverted \(d.displayName)")
            } catch {
                app.alert("Can’t revert \(d.displayName)", WorkspaceWindowController.reason(error))
            }
        }
        r.add("reveal_in_finder", "Reveal in Finder", "File", enabled: { $0.document?.url != nil }) { ctx in
            if let u = ctx.document?.url { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        }
        r.add("reveal_in_side_bar", "Reveal in sidebar", "File", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.revealActiveInSidebar() }
        r.add("copy_path", "Copy file path", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let p = ctx.document?.url?.path else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(p, forType: .string)
            ctx.window?.showStatus("Path copied")
        }
        r.add("copy_relative_path", "Copy relative path", "File", enabled: { $0.document?.url != nil }) { ctx in
            guard let u = ctx.document?.url else { return }
            // Relative to the file's own project folder (no folder-name prefix).
            let p = u.path
            let root = ctx.window?.workspace.folder(containing: u)?.url.path
            let rel = root.map { p.hasPrefix($0 + "/") ? String(p.dropFirst($0.count + 1)) : p } ?? p
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(rel, forType: .string)
            ctx.window?.showStatus("Path copied")
        }
        // No category: the palette shows it as plain "Settings…", so typing "settings" finds it first.
        r.add("show_preferences", "Settings…", "") { _ in app.showPreferences() }
        r.add("open_settings_file", "Settings: Open settings.json", "Settings") { _ in app.open(urls: [app.settings.fileURL], newWindow: false) }
        r.add("open_keymap_file", "Settings: Open keymap.json", "Settings") { _ in app.open(urls: [app.keymap.fileURL], newWindow: false) }
        r.add("show_keybindings", "Settings: Key bindings", "Settings") { _ in app.showPreferences(tab: .keybindings) }
        r.add("show_language_servers", "Language servers: Manage", "Settings") { _ in app.showPreferences(tab: .languageServers) }
        r.add("open_themes_folder", "Settings: Open themes folder", "Settings") { _ in
            try? FileManager.default.createDirectory(at: app.themes.userThemesDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(app.themes.userThemesDirectory)
        }
        r.add("select_theme", "Theme: Select or browse themes…", "Theme") { ctx in ctx.window?.showPalette(.themes) }
        r.add("browse_themes", "Theme: Open theme gallery", "Theme") { _ in app.showPreferences(tab: .themes) }
        r.add("install_cli", "Install fien command-line tool", "Settings") { _ in app.installCommandLineTool() }

        // MARK: Navigation / palette
        r.add("show_command_palette", "Command palette", "Go") { ctx in ctx.window?.showPalette(.commands) }
        r.add("goto_anything", "Go to file…", "Go") { ctx in ctx.window?.showPalette(.files) }
        r.add("goto_symbol", "Go to symbol in file…", "Go") { ctx in ctx.window?.showPalette(.symbols) }
        r.add("goto_workspace_symbol", "Go to symbol in project…", "Go") { ctx in ctx.window?.showPalette(.workspaceSymbols) }
        r.add("goto_line", "Go to line…", "Go") { ctx in ctx.window?.showPalette(.line) }
        r.add("jump_back", "Jump back", "Go") { ctx in ctx.window?.jump(back: true) }
        r.add("jump_forward", "Jump forward", "Go") { ctx in ctx.window?.jump(back: false) }
        r.add("goto_definition", "Go to definition", "Go", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDefinition() }
        r.add("find_references", "Find references", "Go", enabled: { $0.editor != nil }) { ctx in ctx.window?.findReferences() }
        r.add("select_tab", "Select tab", "View", hidden: true) { ctx in
            guard let w = ctx.window, let i = Int(ctx.args["index"] ?? "") else { return }
            let g = w.workspace.activeGroup
            guard !g.tabs.isEmpty else { return }
            // User key bindings may pass any index ("0", "-3", "42"): bounds-check, never trap.
            let idx = i == 9 ? g.tabs.count - 1 : i - 1
            if g.tabs.indices.contains(idx) { w.workspace.select(g.tabs[idx], in: g); w.focusEditor() }
        }
        r.add("next_tab", "Next tab", "View") { ctx in ctx.window?.workspace.nextTab(1); ctx.window?.focusEditor() }
        r.add("prev_tab", "Previous tab", "View") { ctx in ctx.window?.workspace.nextTab(-1); ctx.window?.focusEditor() }
        r.add("next_tab_mru", "Next tab (recent)", "View", hidden: true) { ctx in ctx.window?.workspace.nextTab(1); ctx.window?.focusEditor() }
        r.add("prev_tab_mru", "Previous tab (recent)", "View", hidden: true) { ctx in ctx.window?.workspace.nextTab(-1); ctx.window?.focusEditor() }

        // MARK: Selection
        r.editor("find_under_expand", "Quick add next", "Selection") { e, _ in e.addNextOccurrence() }
        r.editor("find_under_expand_skip", "Quick skip next", "Selection") { e, _ in e.addNextOccurrence(skipCurrent: true) }
        r.editor("find_all_under", "Quick find all", "Selection") { e, _ in e.selectAllOccurrences() }
        r.editor("select_all", "Select all", "Selection") { e, _ in e.selectAll() }
        r.editor("expand_selection_to_line", "Expand selection to line", "Selection") { e, _ in e.expandToLine() }
        r.editor("split_selection_into_lines", "Split selection into lines", "Selection") { e, _ in e.splitIntoLines() }
        r.editor("add_cursor_above", "Add cursor above", "Selection") { e, _ in e.addCursor(below: false) }
        r.editor("add_cursor_below", "Add cursor below", "Selection") { e, _ in e.addCursor(below: true) }
        r.editor("single_selection", "Single selection", "Selection") { e, _ in e.singleSelection() }
        r.editor("expand_selection_to_brackets", "Expand selection to brackets", "Selection") { e, _ in e.expandToBrackets() }
        r.editor("move_to_bracket", "Jump to matching bracket", "Go") { e, _ in e.jumpToMatchingBracket() }
        r.editor("expand_selection_to_scope", "Expand selection to scope", "Selection") { e, ctx in
            guard let h = ctx.document?.highlighter else { e.expandToBrackets(); return }
            let s = e.selections.map { sel in
                guard let r = h.expandSelection(sel.range) else { return sel }
                return Selection(anchor: r.lowerBound, head: r.upperBound)
            }
            e.setSelections(s)
        }
        r.editor("expand_selection_to_indentation", "Expand selection to indentation", "Selection") { e, _ in
            let line = e.buffer.line(at: e.selections.primary.head)
            if let f = e.foldRange(at: max(0, line - 1)) ?? e.enclosingFold(of: line) {
                e.setSelection(Selection(anchor: e.buffer.lineStart(f.header + 1), head: e.buffer.lineEnd(f.end)))
            }
        }

        // MARK: Editing
        r.editor("undo", "Undo") { e, _ in e.undo() }
        r.editor("redo", "Redo") { e, _ in e.redo() }
        r.editor("duplicate_line", "Duplicate line") { e, _ in e.duplicate() }
        r.editor("delete_line", "Delete line") { e, _ in e.deleteLines() }
        r.editor("swap_line_up", "Swap line up") { e, _ in e.moveLines(up: true) }
        r.editor("swap_line_down", "Swap line down") { e, _ in e.moveLines(up: false) }
        r.editor("insert_line_after", "Insert line after") { e, _ in e.insertLine(above: false) }
        r.editor("insert_line_before", "Insert line before") { e, _ in e.insertLine(above: true) }
        r.editor("join_lines", "Join lines") { e, _ in e.joinLines() }
        r.editor("toggle_comment", "Toggle comment") { e, _ in e.toggleLineComment() }
        r.editor("toggle_block_comment", "Toggle block comment") { e, _ in e.toggleBlockComment() }
        r.editor("indent", "Indent") { e, _ in e.indentLines() }
        r.editor("unindent", "Unindent") { e, _ in e.outdentLines() }
        r.editor("upper_case", "Convert case: Uppercase") { e, _ in e.transformCase(.upper) }
        r.editor("lower_case", "Convert case: Lowercase") { e, _ in e.transformCase(.lower) }
        r.editor("title_case", "Convert case: Title case") { e, _ in e.transformCase(.title) }
        r.editor("swap_case", "Convert case: Swap case") { e, _ in e.transformCase(.swap) }
        r.editor("transpose", "Transpose") { e, _ in e.transpose() }
        r.editor("sort_lines", "Sort lines") { e, _ in e.sortLines() }
        r.editor("sort_lines_case_sensitive", "Sort lines (case sensitive)") { e, _ in e.sortLines(caseSensitive: true) }
        r.editor("reverse_lines", "Reverse lines") { e, _ in e.sortLines(reverse: true) }
        r.editor("unique_lines", "Sort lines, remove duplicates") { e, _ in e.sortLines(unique: true) }
        r.editor("delete_to_line_start", "Delete to line start") { e, _ in e.deleteToLineStart() }
        r.editor("delete_to_line_end", "Delete to line end") { e, _ in e.deleteToLineEnd() }
        r.editor("trim_trailing_whitespace", "Trim trailing whitespace") { e, _ in e.transact(e.trimTrailingWhitespaceEdits()) }
        r.editor("paste_and_indent", "Paste and indent") { e, ctx in ctx.window?.pasteAndIndent() }
        r.add("auto_complete", "Trigger completion", "Edit", enabled: { $0.editor != nil }) { ctx in ctx.window?.triggerCompletion(character: nil) }

        // MARK: Folding
        r.editor("fold", "Fold", "Code folding") { e, _ in e.foldAtCarets() }
        r.editor("unfold", "Unfold", "Code folding") { e, _ in e.unfoldAtCarets() }
        r.editor("unfold_all", "Unfold all", "Code folding") { e, _ in e.unfoldAll() }
        r.editor("fold_all", "Fold all", "Code folding") { e, _ in e.foldAll() }
        r.editor("fold_by_level", "Fold by level", "Code folding", hidden: true) { e, ctx in e.foldAll(level: Int(ctx.args["level"] ?? "1") ?? 1) }

        // MARK: Find
        r.add("show_find", "Find…", "Find") { ctx in ctx.window?.showFind(replace: false) }
        r.add("show_replace", "Replace…", "Find") { ctx in ctx.window?.showFind(replace: true) }
        r.add("find_next", "Find next", "Find") { ctx in ctx.window?.findNext(previous: false) }
        r.add("find_prev", "Find previous", "Find") { ctx in ctx.window?.findNext(previous: true) }
        r.add("use_selection_for_find", "Use selection for find", "Find") { ctx in ctx.window?.findBar.useSelectionForFind() }
        r.add("hide_find", "Hide find bar", "Find", hidden: true) { ctx in ctx.window?.hideFind() }
        r.add("find_in_files", "Find in files…", "Find") { ctx in ctx.window?.showProjectSearch() }

        // MARK: Code intelligence
        r.add("rename_symbol", "Rename symbol…", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.renameSymbol() }
        r.add("code_actions", "Code actions…", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.showCodeActions() }
        r.add("format_document", "Format document", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.formatDocument() }
        r.add("show_hover", "Show hover info", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.showHoverAtCaret() }
        r.add("signature_help", "Show signature help", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.requestSignatureHelp(trigger: nil) }
        r.add("next_diagnostic", "Next problem", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDiagnostic(forward: true) }
        r.add("prev_diagnostic", "Previous problem", "Code", enabled: { $0.editor != nil }) { ctx in ctx.window?.gotoDiagnostic(forward: false) }
        r.add("restart_language_servers", "Language servers: Restart", "Code") { ctx in
            guard let w = ctx.window else { return }
            Task { await w.workspace.lsp.restartAll() }
        }
        r.add("show_lsp_log", "Language servers: Show log", "Code") { ctx in ctx.window?.togglePanel(.output, show: true) }

        // MARK: Source Control
        let hasRepo: @MainActor (CommandContext) -> Bool = { $0.window?.activeGit != nil }
        r.add("show_changes", "Show changes", "Git") { ctx in
            guard let w = ctx.window else { return }
            if w.ui.sidebarVisible && w.ui.sidebarMode == .changes { w.ui.sidebarMode = .files } else { w.showChanges() }
        }
        r.add("show_files", "Show files", "Git") { ctx in ctx.window?.ui.sidebarVisible = true; ctx.window?.ui.sidebarMode = .files }
        r.add("git_switch_branch", "Switch branch…", "Git", enabled: hasRepo) { ctx in ctx.window?.showBranchPicker() }
        r.add("git_create_branch", "Create branch…", "Git", enabled: hasRepo) { ctx in ctx.window?.promptCreateBranch() }
        r.add("git_fetch", "Fetch", "Git", enabled: hasRepo) { ctx in ctx.window?.sync(.fetch) }
        r.add("git_pull", "Pull", "Git", enabled: hasRepo) { ctx in ctx.window?.sync(.pull) }
        r.add("git_push", "Push", "Git", enabled: hasRepo) { ctx in ctx.window?.sync(.push) }
        r.add("git_open_changes", "Open changes", "Git", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.openChangesForActiveFile() }
        r.add("git_file_history", "File history…", "Git",
              enabled: { $0.window?.workspace.activeDocument?.url != nil || $0.window?.workspace.activeDocument?.diff != nil }) { ctx in
            ctx.window?.showFileHistory()
        }
        r.add("diff_toggle_layout", "Diff: Toggle unified or side-by-side layout", "Git") { _ in
            app.settings.update(\.diffLayout, app.settings.settings.diffLayout == .unified ? .sideBySide : .unified)
        }
        r.add("git_stage_file", "Stage file", "Git", enabled: { $0.document?.url != nil }) { ctx in
            guard let w = ctx.window, let u = ctx.document?.url, let f = w.workspace.folder(containing: u),
                  let rel = f.git.repository?.relativePath(for: u) else { return }
            w.stage([GitChange(path: rel, area: .unstaged, code: "M")], in: f.git)
        }
        r.add("git_unstage_file", "Unstage file", "Git", enabled: { $0.document?.url != nil }) { ctx in
            guard let w = ctx.window, let u = ctx.document?.url, let f = w.workspace.folder(containing: u),
                  let rel = f.git.repository?.relativePath(for: u) else { return }
            w.unstage([GitChange(path: rel, area: .staged, code: "M")], in: f.git)
        }

        // MARK: View
        r.add("toggle_side_bar", "Toggle sidebar", "View") { ctx in ctx.window?.ui.sidebarVisible.toggle() }
        r.add("focus_side_bar", "Focus sidebar", "View") { ctx in ctx.window?.ui.sidebarVisible = true; ctx.window?.ui.focusSidebarRequest += 1 }
        r.add("toggle_terminal", "Open terminal", "Terminal") { ctx in ctx.window?.openTerminal() }
        r.add("new_terminal", "New terminal", "Terminal") { ctx in ctx.window?.newTerminal() }
        r.add("rename_terminal", "Rename terminal…", "Terminal",
              enabled: { $0.window?.workspace.activeDocument?.kind == .terminal }) { ctx in
            guard let w = ctx.window, let d = w.workspace.activeDocument, d.kind == .terminal else { return }
            w.ui.renamingTab = d.id
        }
        r.add("toggle_problems", "Toggle problems", "View") { ctx in ctx.window?.togglePanel(.problems) }
        r.add("toggle_search_panel", "Toggle find in files panel", "View") { ctx in ctx.window?.togglePanel(.search) }
        r.add("hide_panel", "Hide panel", "View") { ctx in ctx.window?.ui.panel = nil; ctx.window?.focusEditor() }
        r.add("set_layout", "Layout", "View", hidden: true) { ctx in ctx.window?.workspace.setLayout(columns: Int(ctx.args["columns"] ?? "1") ?? 1) }
        r.add("layout_single", "Layout: Single", "View") { ctx in ctx.window?.workspace.setLayout(columns: 1) }
        r.add("layout_two_columns", "Layout: Two columns", "View") { ctx in ctx.window?.workspace.setLayout(columns: 2, axis: .horizontal) }
        r.add("layout_three_columns", "Layout: Three columns", "View") { ctx in ctx.window?.workspace.setLayout(columns: 3, axis: .horizontal) }
        r.add("layout_two_rows", "Layout: Two rows", "View") { ctx in ctx.window?.workspace.setLayout(columns: 2, axis: .vertical) }
        r.add("split_right", "Split editor right", "View") { ctx in ctx.window?.workspace.splitActive(axis: .horizontal); ctx.window?.focusEditor() }
        r.add("split_down", "Split editor down", "View") { ctx in ctx.window?.workspace.splitActive(axis: .vertical); ctx.window?.focusEditor() }
        r.add("focus_group", "Focus group", "View", hidden: true) { ctx in
            ctx.window?.workspace.focusGroup((Int(ctx.args["group"] ?? "1") ?? 1) - 1); ctx.window?.focusEditor()
        }
        r.add("move_to_group", "Move tab to group", "View", hidden: true) { ctx in
            // Bounds-check user-supplied group numbers ("0" would index -1; huge ones would create
            // that many groups).
            guard let g = Int(ctx.args["group"] ?? "1"), (1...9).contains(g) else { NSSound.beep(); return }
            ctx.window?.workspace.moveActiveTab(toGroup: g - 1); ctx.window?.focusEditor()
        }
        r.add("increase_font_size", "Font: Increase size", "View") { _ in app.settings.update(\.fontSize, min(72, app.settings.settings.fontSize + 1)) }
        r.add("decrease_font_size", "Font: Decrease size", "View") { _ in app.settings.update(\.fontSize, max(6, app.settings.settings.fontSize - 1)) }
        r.add("reset_font_size", "Font: Reset size", "View") { _ in app.settings.update(\.fontSize, 13) }
        r.add("toggle_word_wrap", "Toggle word wrap", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.toggleWordWrap() }
        r.add("toggle_full_screen", "Toggle full screen", "View") { ctx in ctx.window?.window?.toggleFullScreen(nil) }
        r.add("set_syntax", "Set syntax…", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.languages) }
        r.add("reopen_with_encoding", "Reopen with encoding…", "File", enabled: { $0.document?.url != nil }) { ctx in ctx.window?.showPalette(.encodings) }
        r.add("set_line_endings", "Set line endings…", "File", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.lineEndings) }
        r.add("set_indentation", "Indentation…", "View", enabled: { $0.document != nil }) { ctx in ctx.window?.showPalette(.indentation) }
        r.add("convert_indentation_to_spaces", "Indentation: Convert to spaces", "View", enabled: { $0.editor != nil }) { ctx in ctx.window?.convertIndentation(toSpaces: true) }
        r.add("convert_indentation_to_tabs", "Indentation: Convert to tabs", "View", enabled: { $0.editor != nil }) { ctx in ctx.window?.convertIndentation(toSpaces: false) }
    }
}
