import AppKit
import FienBuffer
import FienEditor
import FienEditorView
import FienTerminal
import FienWorkspace

extension WorkspaceWindowController {
    // MARK: Opening

    @discardableResult
    func openFile(_ url: URL, line: Int? = nil, column: Int? = nil, createIfMissing: Bool = false,
                  recordingJump: Bool = true) -> Document? {
        if recordingJump { recordJump() }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            if let existing = workspace.document(for: url) {
                workspace.select(existing, in: workspace.activeGroup)
                return existing
            }
            guard createIfMissing else {
                app.alert("Can’t open \(url.lastPathComponent)", "The file doesn’t exist.")
                return nil
            }
            let loaded = LoadedText(buffer: TextBuffer(), encoding: .utf8, lineEnding: .lf, isMapped: false, fileSize: 0, looksBinary: false)
            let doc = Document(url: url, loaded: loaded, settings: workspace.settings)
            workspace.adopt(doc, inGroup: workspace.activeGroupIndex, select: true)
            activeEditorChanged()
            focusEditor()
            return doc
        }
        do {
            let doc = try workspace.open(url, line: line, column: column)
            if doc.looksBinary { workspace.statusMessage = "\(doc.displayName) looks like a binary file" }
            if doc.isMapped { workspace.statusMessage = "Large file mode: syntax highlighting and language features off" }
            activeEditorChanged()
            if line != nil { revealCaret(of: doc) }
            focusEditor()
            return doc
        } catch {
            app.alert("Can’t open \(url.lastPathComponent)", Self.reason(error))
            return nil
        }
    }

    /// Selects `range` in `doc` (opening it in the active group) and scrolls it into view.
    func select(_ range: Range<Int>, in target: Document) {
        // Callers often hold a Document from before an await or from a palette list. If that tab
        // was closed meanwhile, it is detached (no LSP/git/dirty observers): never put the dead
        // instance back in a group. Reopen the file as a fresh Document instead.
        guard let doc = liveDocument(for: target) else { NSSound.beep(); return }
        let len = doc.editor.buffer.length
        doc.editor.setSelection(Selection(anchor: min(range.lowerBound, len), head: min(range.upperBound, len)))
        if !workspace.activeGroup.tabs.contains(where: { $0.id == doc.id }) { workspace.activeGroup.tabs.append(doc) }
        workspace.select(doc, in: workspace.activeGroup)
        activeEditorChanged()
        revealCaret(of: doc)
        focusEditor()
    }

    /// `doc` if it is still open in this workspace; otherwise the open document for its file, or
    /// a freshly opened one (nil for a closed untitled document or an unreadable file).
    func liveDocument(for doc: Document) -> Document? {
        if workspace.allDocuments.contains(where: { $0 === doc }) { return doc }
        guard let url = doc.url else { return nil }
        if let open = workspace.document(for: url) { return open }
        return try? workspace.open(url, activate: true)
    }

    /// After a file or folder was renamed/moved on disk: points open documents at (or under)
    /// `old` to the new location, re-registers them with their language server under the new
    /// URI, and fixes remembered URLs (reopen-closed-tab, jump history).
    func documentsMoved(from old: URL, to new: URL) {
        for doc in workspace.allDocuments {
            guard let u = doc.url, let moved = Self.relocated(u, from: old, to: new) else { continue }
            doc.rename(to: moved)
            workspace.lsp.documentClosed(doc, url: u)
            workspace.lsp.documentOpened(doc)
        }
        jumpBack = jumpBack.map { ($0.0, $0.1.map { Self.relocated($0, from: old, to: new) ?? $0 }, $0.2) }
        jumpForward = jumpForward.map { ($0.0, $0.1.map { Self.relocated($0, from: old, to: new) ?? $0 }, $0.2) }
        app.closedTabs = app.closedTabs.map { Self.relocated($0, from: old, to: new) ?? $0 }
        updateTitle()
        ui.selectionRevision += 1
    }

    /// `url` rebased from `old` to `new` when it is `old` or inside it; nil otherwise.
    nonisolated static func relocated(_ url: URL, from old: URL, to new: URL) -> URL? {
        let p = url.standardizedFileURL.path, o = old.standardizedFileURL.path
        if p == o { return new }
        let prefix = o.hasSuffix("/") ? o : o + "/"
        guard p.hasPrefix(prefix) else { return nil }
        let rest = String(p.dropFirst(prefix.count))
        return new.appendingPathComponent(rest, isDirectory: url.hasDirectoryPath)
    }

    func revealCaret(of doc: Document) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let v = self.editorView(for: doc, in: self.workspace.activeGroup)
            v.editor.revealCarets()
            v.scrollToCaret(center: true)
        }
    }

    // MARK: Jump history

    func recordJump() {
        guard let d = workspace.activeDocument else { return }
        let off = d.editor.selections.primary.head
        if let last = jumpBack.last, last.0 == d.id, abs(last.2 - off) < 200 { return }
        jumpBack.append((d.id, d.url, off))
        if jumpBack.count > 100 { jumpBack.removeFirst() }
        jumpForward.removeAll()
    }

    func jump(back: Bool) {
        guard let target = back ? jumpBack.popLast() : jumpForward.popLast() else { NSSound.beep(); return }
        if let d = workspace.activeDocument {
            let cur = (d.id, d.url, d.editor.selections.primary.head)
            if back { jumpForward.append(cur) } else { jumpBack.append(cur) }
        }
        let doc = workspace.allDocuments.first { $0.id == target.0 } ?? target.1.flatMap { try? workspace.open($0) }
        guard let doc else { return }
        select(target.2..<target.2, in: doc)
    }

    // MARK: Status

    /// Shows a brief one-line status (a past-tense fragment confirming a user action). It clears
    /// itself after a few seconds unless another message has replaced it.
    func showStatus(_ message: String) {
        workspace.statusMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.workspace.statusMessage == message else { return }
            self.workspace.statusMessage = nil
        }
    }

    /// The reason part of an error alert (`Can't save x: <reason>`), as one sentence.
    nonisolated static func reason(_ error: Error) -> String {
        let s = error.localizedDescription
        guard let first = s.first else { return s }
        let capped = first.uppercased() + s.dropFirst()
        return capped.hasSuffix(".") ? capped : capped + "."
    }

    // MARK: Saving

    /// Saves `doc` (Save as for untitled ones). `announce` shows "Saved" in the status bar; callers
    /// that save several documents announce once themselves. Returns true when the file was written.
    @discardableResult
    func save(_ doc: Document?, announce: Bool = true) -> Bool {
        guard let doc else { return false }
        guard doc.url != nil else { return saveAs(doc) }
        if doc.diskChangedExternally() {
            let a = NSAlert()
            a.messageText = "Overwrite \(doc.displayName)?"
            a.informativeText = "Another app changed it on disk. Saving replaces those changes."
            a.addButton(withTitle: "Overwrite")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return false }
        }
        do {
            try workspace.save(doc)
            updateTitle()
            if findBar.isVisible { findBar.refresh() }
            if announce { showStatus("Saved") }
            return true
        } catch {
            app.alert("Can’t save \(doc.displayName)", Self.reason(error))
            return false
        }
    }

    @discardableResult
    func saveAs(_ doc: Document?) -> Bool {
        guard let doc else { return false }
        let p = NSSavePanel()
        p.nameFieldStringValue = doc.url?.lastPathComponent ?? doc.untitledName
        p.directoryURL = doc.url?.deletingLastPathComponent() ?? workspace.rootURL
        p.canCreateDirectories = true
        guard p.runModal() == .OK, let u = p.url else { return false }
        do {
            try workspace.save(doc, to: u)
            updateTitle()
            showStatus("Saved \(u.lastPathComponent)")
            return true
        } catch {
            app.alert("Can’t save \(u.lastPathComponent)", Self.reason(error))
            return false
        }
    }

    func saveAll() {
        let dirty = workspace.dirtyDocuments
        let saved = dirty.filter { save($0, announce: false) }.count
        if saved > 0 { showStatus(saved == 1 ? "Saved \(dirty.first { !$0.isDirty }?.displayName ?? "1 file")" : "Saved \(saved) files") }
    }

    // MARK: Pinning

    func togglePin(_ doc: Document, in group: EditorGroup) {
        let pin = !group.isPinned(doc)
        group.setPinned(doc, pin)
        showStatus(pin ? "Pinned \(doc.displayName)" : "Unpinned \(doc.displayName)")
        app.scheduleSessionSave()
    }

    // MARK: Closing

    /// Returns false if the user cancelled or the tab is pinned (callers closing several tabs must
    /// stop then, and skip pinned tabs themselves). `evenIfPinned` is for tabs whose content is gone,
    /// such as a terminal whose shell exited.
    @discardableResult
    func closeTab(_ doc: Document, in group: EditorGroup, evenIfPinned: Bool = false) -> Bool {
        if group.isPinned(doc) && !evenIfPinned {
            showStatus("\(doc.displayName) is pinned. Unpin it to close it.")
            return false
        }
        let elsewhere = workspace.groups.contains { $0.id != group.id && $0.tabs.contains { $0.id == doc.id } }
        if !elsewhere, let t = terminalSessions[doc.id], !Self.confirmTerminateRunningJobs([t]) { return false }
        if doc.isDirty && !elsewhere {
            let a = NSAlert()
            a.messageText = "Save changes to \(doc.displayName)?"
            a.informativeText = "Unsaved changes are lost if you don’t save."
            a.addButton(withTitle: "Save")
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Don’t save")
            switch a.runModal() {
            case .alertFirstButtonReturn:
                save(doc)
                if doc.isDirty { return false }
            case .alertSecondButtonReturn:
                return false
            default: break
            }
        }
        if doc.kind == .settings { app.preferences.cancelThemePreview() }
        if let u = doc.url, !elsewhere { app.closedTabs.append(u) }
        releaseEditorView(group: group, doc: doc)
        workspace.close(doc, in: group, force: true)
        pruneEditorViews()
        activeEditorChanged()
        checkWaiters()
        focusEditor()
        return true
    }

    /// Asks before killing terminals that are running a program (not just an idle shell).
    /// Returns false if the user cancelled.
    static func confirmTerminateRunningJobs(_ sessions: [TerminalSession]) -> Bool {
        let busy = sessions.filter(\.hasForegroundJob)
        guard !busy.isEmpty else { return true }
        let a = NSAlert()
        a.messageText = "Terminate running process?"
        a.informativeText = busy.count == 1
            ? "Closing stops the process running in \(busy[0].title)."
            : "Closing will terminate the processes running in \(busy.count) terminals."
        a.alertStyle = .warning
        a.addButton(withTitle: "Terminate")
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Asks about unsaved documents. Returns false if the user cancelled.
    func confirmCloseDirtyDocuments(_ docs: [Document]) -> Bool {
        guard !docs.isEmpty else { return true }
        if docs.count == 1 {
            let d = docs[0]
            let a = NSAlert()
            a.messageText = "Save changes to \(d.displayName)?"
            a.addButton(withTitle: "Save")
            a.addButton(withTitle: "Cancel")
            a.addButton(withTitle: "Don’t save")
            switch a.runModal() {
            case .alertFirstButtonReturn: save(d); return !d.isDirty
            case .alertSecondButtonReturn: return false
            default: return true
            }
        }
        let a = NSAlert()
        a.messageText = "Save changes to \(docs.count) documents?"
        a.informativeText = docs.map(\.displayName).prefix(8).joined(separator: ", ")
        a.addButton(withTitle: "Save all")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Discard changes")
        switch a.runModal() {
        case .alertFirstButtonReturn:
            for d in docs { save(d) }
            return docs.allSatisfy { !$0.isDirty }
        case .alertSecondButtonReturn: return false
        default: return true
        }
    }

    // MARK: Find

    func showFind(replace: Bool) {
        findBar.editor = activeEditorView?.editor
        findBar.show(replace: replace, seedFromSelection: true)
        ui.decorationRevision += 1
    }

    func hideFind() {
        findBar.hide()
        findMatchesCleared()
        focusEditor()
    }

    func findMatchesCleared() {
        if let v = activeEditorView { refreshDecorations(v) }
    }

    func findNext(previous: Bool) {
        if findBar.query.isEmpty {
            findBar.editor = activeEditorView?.editor
            findBar.useSelectionForFind()
        } else if findBar.editor !== activeEditorView?.editor {
            findBar.editor = activeEditorView?.editor
        }
        if previous { findBar.findPrevious() } else { findBar.findNext() }
        activeEditorView?.scrollToCaret(center: true)
    }

    func showProjectSearch() {
        if let e = activeEditorView?.editor {
            let sel = e.selections.primary
            if !sel.isEmpty, sel.range.count < 200 {
                let t = e.buffer.string(in: sel.range)
                if !t.contains("\n") { projectSearch.query = t }
            }
        }
        ui.panel = .search
        projectSearch.focusRequest += 1
    }

    // MARK: Panels

    func togglePanel(_ kind: PanelKind, show: Bool? = nil) {
        let visible = ui.panel == kind
        let target = show ?? !visible
        if target {
            ui.panel = kind
        } else {
            ui.panel = nil
            focusEditor()
        }
    }

    // MARK: Terminal (terminals are editor tabs)

    /// ⌃` — go to a terminal tab (creating one if there is none); from a terminal tab, go back to the last file.
    func openTerminal() {
        if let d = workspace.activeDocument, d.kind == .terminal {
            let all = workspace.groups.enumerated().flatMap { gi, g in g.tabs.map { (gi, $0) } }
            let back = all.first { $0.1.id == lastTextTab } ?? all.last { $0.0 == workspace.activeGroupIndex && $0.1.kind == .text }
                ?? all.last { $0.1.kind == .text }
            if let (gi, doc) = back {
                workspace.activeGroupIndex = gi
                workspace.groups[gi].select(doc)
                activeEditorChanged()
                focusEditor()
            }
            return
        }
        if let d = workspace.activeDocument, d.kind == .text { lastTextTab = d.id }
        let order = [workspace.activeGroup] + workspace.groups.filter { $0.id != workspace.activeGroup.id }
        for g in order {
            if let d = g.tabs.last(where: { $0.kind == .terminal && terminalSessions[$0.id] != nil }),
               let gi = workspace.groups.firstIndex(where: { $0.id == g.id }) {
                workspace.activeGroupIndex = gi
                g.select(d)
                activeEditorChanged()
                return
            }
        }
        newTerminal()
    }

    func newTerminal(in directory: URL? = nil) {
        if let d = workspace.activeDocument, d.kind == .text { lastTextTab = d.id }
        let s = workspace.settings
        let cwd = directory ?? workspace.activeDocument?.url.flatMap { workspace.folder(containing: $0)?.url } ?? workspace.rootURL
            ?? workspace.activeDocument?.url?.deletingLastPathComponent()
        let t = TerminalSession(shell: s.terminalShell, workingDirectory: cwd, fontFamily: s.effectiveTerminalFontFamily,
                                fontSize: CGFloat(s.effectiveTerminalFontSize))
        applyTerminalTheme(t)
        let doc = workspace.openTerminalTab()
        terminalSessions[doc.id] = t
        t.onTitleChange = { [weak self] _ in self?.ui.terminalRevision += 1 }
        t.onExit = { [weak self, weak t] status in
            guard let self, let g = self.workspace.groups.first(where: { $0.tabs.contains { $0.id == doc.id } }) else { return }
            // A pinned tab stays: its terminal waits for Return to start a new shell.
            if g.isPinned(doc), let t { t.holdAfterExit(status: status) } else { self.closeTab(doc, in: g, evenIfPinned: true) }
        }
        ui.terminalRevision += 1
        t.start()
        activeEditorChanged()
    }

    func applyTerminalTheme(_ t: TerminalSession) {
        let th = app.theme
        func c(_ x: FienThemeColor) -> NSColor { NSColor(cgColor: x.cgColor) ?? .textColor }
        t.applyColors(foreground: c(th.foreground), background: c(th.background), caret: c(th.caret), selection: c(th.selection))
    }

    // MARK: Sidebar

    func revealActiveInSidebar() {
        guard let u = workspace.activeDocument?.url, let folder = workspace.folder(containing: u) else { return }
        ui.sidebarVisible = true
        workspace.setFolder(folder, collapsed: false)
        folder.tree.reveal(u)
    }

    /// Adds a folder to this window's project (or makes it the project folder if none is open).
    func addFolder(_ url: URL) {
        if workspace.folders.isEmpty { workspace.setRoot(url) }
        else if !workspace.addFolder(url) { return }
        ui.sidebarVisible = true
        app.noteRecent(folder: url)
        updateTitle()
        app.scheduleSessionSave()
    }

    /// Asks for one or more folders to add to the project.
    func chooseFoldersToAdd() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Add"
        p.message = "Choose folders to add to this project"
        guard let w = window else { if p.runModal() == .OK { p.urls.forEach(addFolder) }; return }
        p.beginSheetModal(for: w) { [weak self] r in
            guard r == .OK else { return }
            MainActor.assumeIsolated { p.urls.forEach { self?.addFolder($0) } }
        }
    }

    // MARK: Editing helpers

    /// Pastes, then shifts the pasted lines after the first so their indentation matches the caret line's.
    func pasteAndIndent() {
        guard let v = activeEditorView else { return }
        let e = v.editor
        let first = e.buffer.line(at: e.selections.primary.lower)
        let target = e.lineBytes(first).prefix { $0 == 32 || $0 == 9 }
        v.paste(nil)
        let last = e.buffer.line(at: e.selections.primary.head)
        guard last > first else { return }
        let rest = (first + 1)...last
        let indents = rest.compactMap { l -> Int? in
            let b = e.lineBytes(l)
            guard b.contains(where: { $0 != 32 && $0 != 9 }) else { return nil }
            return b.prefix { $0 == 32 || $0 == 9 }.count
        }
        guard let minIndent = indents.min() else { return }
        var edits: [FienEditor.TextEdit] = []
        for l in rest {
            let b = e.lineBytes(l)
            guard b.contains(where: { $0 != 32 && $0 != 9 }) else { continue }
            let start = e.buffer.lineStart(l)
            edits.append(FienEditor.TextEdit(range: start..<(start + minIndent), text: Array(target)))
        }
        e.transact(edits)
    }

    func convertIndentation(toSpaces: Bool) {
        guard let e = activeEditorView?.editor else { return }
        let tab = e.config.tabSize
        var edits: [FienEditor.TextEdit] = []
        for l in 0..<e.buffer.lineCount {
            let bytes = e.lineBytes(l)
            let ws = bytes.prefix { $0 == 32 || $0 == 9 }
            guard !ws.isEmpty else { continue }
            var col = 0
            for b in ws { col = b == 9 ? (col / tab + 1) * tab : col + 1 }
            let replacement = toSpaces ? String(repeating: " ", count: col)
                : String(repeating: "\t", count: col / tab) + String(repeating: " ", count: col % tab)
            if Array(replacement.utf8) != Array(ws) {
                let start = e.buffer.lineStart(l)
                edits.append(FienEditor.TextEdit(range: start..<(start + ws.count), string: replacement))
            }
        }
        e.transact(edits)
        var c = e.config
        c.insertSpaces = toSpaces
        e.config = c
        ui.selectionRevision += 1
    }

    func setIndentation(spaces: Bool, size: Int?) {
        guard let e = activeEditorView?.editor else { return }
        var c = e.config
        c.insertSpaces = spaces
        if let size { c.tabSize = size }
        e.config = c
        for v in editorViews.values where v.editor === e { v.needsDisplay = true }
        ui.selectionRevision += 1
    }

    // MARK: Context menu

    func contextMenu(at offset: Int, in v: EditorView) -> NSMenu? {
        let m = NSMenu()
        func item(_ title: String, _ command: String) {
            let i = NSMenuItem(title: title, action: #selector(MenuDispatcher.runCommand(_:)), keyEquivalent: "")
            i.target = MenuDispatcher.shared
            i.representedObject = command
            MainMenu.applyShortcut(i, command: command, args: nil, keymap: app.keymap)
            m.addItem(i)
        }
        if let d = document(of: v), let err = spell.errors[d.id]?.first(where: { $0.contains(offset) || $0.upperBound == offset }) {
            let word = v.editor.buffer.string(in: err)
            let guesses = spell.guesses(for: word)
            for g in guesses.prefix(6) {
                let i = SpellMenuItem(title: g, action: #selector(SpellMenuItem.apply(_:)), keyEquivalent: "")
                i.target = i
                i.handler = { [weak v] in v?.editor.transact([FienEditor.TextEdit(range: err, string: g)]) }
                m.addItem(i)
            }
            if guesses.isEmpty { m.addItem(withTitle: "No guesses found", action: nil, keyEquivalent: "") }
            let learn = SpellMenuItem(title: "Learn spelling", action: #selector(SpellMenuItem.apply(_:)), keyEquivalent: "")
            learn.target = learn
            learn.handler = { [weak self] in self?.spell.learn(word); if let d = self?.document(of: v) { self?.spell.invalidate(d.id) } }
            m.addItem(learn)
            m.addItem(.separator())
        }
        if let d = document(of: v), workspace.lsp.hasServer(d) {
            item("Go to definition", "goto_definition")
            item("Find references", "find_references")
            item("Rename symbol…", "rename_symbol")
            item("Code actions…", "code_actions")
            item("Format document", "format_document")
            m.addItem(.separator())
        } else {
            item("Go to definition", "goto_definition")
            m.addItem(.separator())
        }
        m.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        m.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        m.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        m.addItem(.separator())
        item("Toggle comment", "toggle_comment")
        item("Fold", "fold")
        item("Unfold all", "unfold_all")
        m.addItem(.separator())
        item("Split right", "split_right")
        item("Split down", "split_down")
        m.addItem(.separator())
        item("Reveal in sidebar", "reveal_in_side_bar")
        item("Copy file path", "copy_path")
        return m
    }
}

typealias FienThemeColor = FienTheme.ThemeColor

/// Menu item with a closure action.
final class SpellMenuItem: NSMenuItem {
    var handler: (() -> Void)?
    @objc func apply(_ sender: Any?) { handler?() }
}

import FienTheme
