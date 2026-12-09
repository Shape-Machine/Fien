import AppKit
import SwiftUI
import Observation
import FienEditor
import FienEditorView
import FienIntelUI
import FienSearchUI
import FienSettings
import FienTerminal
import FienTheme
import FienWorkspace

enum PanelKind: String, CaseIterable, Identifiable {
    case search, problems, output
    var id: String { rawValue }
    var title: String {
        switch self {
        case .search: "Find in files"
        case .problems: "Problems"
        case .output: "Output"
        }
    }
}

enum SidebarMode: String { case files, changes }

/// Per-window UI state observed by SwiftUI.
@MainActor
@Observable
final class WindowUIState {
    var sidebarVisible = true
    /// The sidebar shows the file tree or the Changes view.
    var sidebarMode: SidebarMode = .files
    var panel: PanelKind?
    var panelHeight: CGFloat = 260
    var palette: PaletteMode?
    var paletteSerial = 0
    var focusSidebarRequest = 0
    /// Bumped on selection/caret changes so the status bar refreshes.
    var selectionRevision = 0
    /// Bumped when per-view decorations change (find/spell/word highlights).
    var decorationRevision = 0
    var chordHint: String?
    var terminalRevision = 0
    /// The terminal tab whose title is being edited in place.
    var renamingTab: UUID?
}

@MainActor
public final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
    public let workspace: Workspace
    unowned let app: AppController
    let ui = WindowUIState()
    let findBar = FindBarModel()
    let palette = PaletteModel()
    lazy var projectSearch: ProjectSearchModel = {
        let m = ProjectSearchModel(workspace: workspace)
        m.noFolderMessage = { [unowned self] in self.app.keymap.noFolderMessage }
        return m
    }()
    let hover = HoverController()
    let signature = SignatureHelpController()
    let spell = SpellChecker()
    var sidebarVisibleInitial: Bool = true { didSet { ui.sidebarVisible = sidebarVisibleInitial } }

    private(set) var editorViews: [String: EditorView] = [:]
    private var completions: [String: CompletionController] = [:]
    private var viewObservers: [String: [UUID]] = [:]
    private var pendingStrokes: [KeyStroke] = []
    private var keyMonitor: Any?
    private var findMatches: [Range<Int>] = []
    private var currentFindMatch: Range<Int>?
    private var wordHighlights: [String: [Range<Int>]] = [:]
    var wordHighlightTask: Task<Void, Never>?
    var completionTask: Task<Void, Never>?
    var signatureTask: Task<Void, Never>?
    var hoverTask: Task<Void, Never>?
    /// Shell sessions keyed by the id of the terminal tab that shows them.
    var terminalSessions: [UUID: TerminalSession] = [:]
    var terminals: [TerminalSession] { Array(terminalSessions.values) }
    /// The last text tab that was active, so ⌃` can hop back from a terminal.
    var lastTextTab: UUID?
    private var waiters: [(docs: Set<UUID>, done: () -> Void)] = []
    var jumpBack: [(UUID, URL?, Int)] = []
    var jumpForward: [(UUID, URL?, Int)] = []

    init(workspace: Workspace, app: AppController) {
        self.workspace = workspace
        self.app = app
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        // No toolbar: the tab row shares the title bar's strip with the traffic lights.
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.tabbingMode = .disallowed
        win.minSize = NSSize(width: 520, height: 320)
        win.isReleasedWhenClosed = false
        win.center()
        super.init(window: win)
        win.delegate = self
        // The interface font is the default for all chrome text (views may still set their own `.ui` size).
        let hosting = NSHostingView(rootView: RootView(controller: self).interfaceFont())
        // Content starts at the very top: the tab row shares the title bar strip with the traffic lights.
        hosting.safeAreaRegions = []
        win.contentView = hosting
        win.setFrameAutosaveName("FienWorkspace-\(workspace.id.uuidString.prefix(8))")
        findBar.onDecorationsChanged = { [weak self] m, cur in
            self?.findMatches = m
            self?.currentFindMatch = cur
            if let v = self?.activeEditorView { self?.refreshDecorations(v) }
        }
        findBar.onReveal = { [weak self] r in
            guard let v = self?.activeEditorView else { return }
            v.scroll(toLine: v.editor.buffer.line(at: r.lowerBound), center: true)
        }
        spell.onUpdate = { [weak self] docID in
            guard let self else { return }
            for (k, v) in self.editorViews where k.hasSuffix(docID.uuidString) { self.refreshDecorations(v) }
        }
        workspace.confirmReloadDirty = { doc in
            let a = NSAlert()
            a.messageText = "Reload \(doc.displayName) from disk?"
            a.informativeText = "It changed on disk. Reloading discards your unsaved changes."
            a.addButton(withTitle: "Keep my changes")
            a.addButton(withTitle: "Reload")
            return a.runModal() == .alertSecondButtonReturn
        }
        updateTitle()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            let used = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.routeKey(e) == nil
            }
            return used ? nil : e
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Title

    func updateTitle() {
        guard let w = window else { return }
        let doc = workspace.activeDocument
        w.title = doc.map { $0.displayName + ($0.isDirty ? " •" : "") } ?? workspace.title
        w.subtitle = workspace.projectName ?? ""
        w.representedURL = doc?.url
        w.isDocumentEdited = !workspace.dirtyDocuments.isEmpty
    }

    // MARK: Editor views

    static func key(_ g: EditorGroup, _ d: Document) -> String { "\(g.id.uuidString)|\(d.id.uuidString)" }

    var activeEditorView: EditorView? {
        guard let d = workspace.activeDocument else { return nil }
        return editorViews[Self.key(workspace.activeGroup, d)]
    }

    func group(of view: EditorView) -> EditorGroup? {
        guard let k = editorViews.first(where: { $0.value === view })?.key else { return nil }
        let gid = k.split(separator: "|").first.map(String.init)
        return workspace.groups.first { $0.id.uuidString == gid }
    }

    func document(of view: EditorView) -> Document? {
        workspace.allDocuments.first { $0.editor === view.editor }
    }

    func editorView(for doc: Document, in group: EditorGroup) -> EditorView {
        let k = Self.key(group, doc)
        if let v = editorViews[k] { return v }
        // A second view on the same document shares the Editor (and its selections).
        let v = EditorView(editor: doc.editor, theme: app.theme, style: workspace.editorStyle(for: doc))
        v.highlighter = doc.highlighter
        configure(v, doc: doc)
        editorViews[k] = v
        let sel = doc.editor.observeSelection { [weak self, weak v] in
            guard let self, let v else { return }
            self.selectionChanged(in: v)
        }
        viewObservers[k] = [sel]
        DispatchQueue.main.async { [weak v] in
            guard let v else { return }
            if doc.topLine > 0 { v.setScrollPosition(topLine: doc.topLine) } else { v.scrollToCaret(center: true) }
        }
        return v
    }

    private func configure(_ v: EditorView, doc: Document) {
        v.keyHandler = { [weak self, weak v] event in
            guard let self, let v else { return false }
            return self.handleKey(event, in: v)
        }
        v.onFocusChange = { [weak self, weak v] focused in
            guard let self, let v, focused, let g = self.group(of: v), let d = self.document(of: v) else { return }
            if self.workspace.activeGroup.id != g.id || self.workspace.activeDocument?.id != d.id {
                self.workspace.select(d, in: g)
                self.activeEditorChanged()
            }
        }
        v.onTextTyped = { [weak self, weak v] text in
            guard let self, let v else { return }
            self.textTyped(text, in: v)
        }
        v.onEscape = { [weak self] in self?.escapePressed() ?? false }
        v.onGotoDefinition = { [weak self, weak v] off in
            guard let self, let v else { return }
            v.editor.setSelection(Selection(caret: off))
            self.gotoDefinition()
        }
        v.onHover = { [weak self, weak v] off, rect in
            guard let self, let v else { return }
            self.hoverRequested(at: off, rect: rect, in: v)
        }
        v.onHoverEnd = { [weak self] in
            self?.hoverTask?.cancel()
            self?.hover.hide()
        }
        v.contextMenuProvider = { [weak self, weak v] off in
            guard let self, let v else { return nil }
            return self.contextMenu(at: off, in: v)
        }
        v.onDropFiles = { [weak self] urls in self?.app.open(urls: urls, newWindow: false) }
        v.onViewportChange = { [weak self, weak v] in
            guard let self, let v, let d = self.document(of: v) else { return }
            d.topLine = v.firstVisibleLine
            self.spell.schedule(doc: d, lines: v.visibleLineRange, enabled: self.spellEnabled(for: d))
            self.hover.hide()
            // Scrolling only to follow the caret (typing) keeps completion and signature help open:
            // those popups close themselves when the caret leaves the word / on Esc / on ")".
            guard !v.isFollowingCaret else { return }
            self.signature.hide()
            if let k = self.editorViews.first(where: { $0.value === v })?.key { self.completions[k]?.hide() }
        }
    }

    func releaseEditorView(group: EditorGroup, doc: Document) {
        let k = Self.key(group, doc)
        if let obs = viewObservers[k] { for o in obs { doc.editor.removeObserver(o) } }
        viewObservers[k] = nil
        completions[k]?.hide()
        completions[k] = nil
        editorViews[k]?.removeFromSuperview()
        editorViews[k] = nil
    }

    /// Drops views for tabs that are no longer in their group.
    func pruneEditorViews() {
        var live = Set<String>()
        for g in workspace.groups { for d in g.tabs { live.insert(Self.key(g, d)) } }
        for k in editorViews.keys where !live.contains(k) {
            let parts = k.split(separator: "|")
            if let v = editorViews[k], let obs = viewObservers[k] { for o in obs { v.editor.removeObserver(o) } }
            viewObservers[k] = nil
            completions[k] = nil
            editorViews[k] = nil
            _ = parts
        }
        let liveDocs = Set(workspace.groups.flatMap { $0.tabs.map(\.id) })
        for (id, t) in terminalSessions where !liveDocs.contains(id) {
            t.onExit = nil
            t.terminate()
            terminalSessions[id] = nil
        }
    }

    func completion(for v: EditorView) -> CompletionController {
        let k = editorViews.first { $0.value === v }?.key ?? "?"
        if let c = completions[k] { return c }
        let c = CompletionController(editorView: v)
        c.resolve = { [weak self, weak v] item in
            guard let self, let v, let d = self.document(of: v) else { return item }
            return await self.workspace.lsp.resolve(item, for: d)
        }
        c.onCommitted = { [weak self, weak v] item in
            guard let self, let v, let d = self.document(of: v) else { return }
            if let cmd = item.command { Task { await self.workspace.lsp.perform(.command(cmd), for: d) } }
            if item.isSnippet || item.label.hasSuffix("(") || item.effectiveInsertText.hasSuffix("(") { self.requestSignatureHelp(trigger: "(") }
        }
        completions[k] = c
        return c
    }

    func focusEditor() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let d = self.workspace.activeDocument, d.kind == .terminal {
                if let t = self.terminalSessions[d.id], t.view.window != nil { self.window?.makeFirstResponder(t.view) }
                return
            }
            guard let v = self.activeEditorView, v.window != nil else { return }
            self.window?.makeFirstResponder(v)
        }
    }

    func activeEditorChanged() {
        if let d = workspace.activeDocument {
            if d.kind == .text { lastTextTab = d.id } else if d.kind == .terminal { focusEditor() }
        }
        updateTitle()
        ui.selectionRevision += 1
        if findBar.isVisible { findBar.editor = activeEditorView?.editor }
        hover.hide()
        signature.hide()
        for c in completions.values { c.hide() }
    }

    // MARK: Decorations

    func refreshDecorations(_ v: EditorView) {
        guard let d = document(of: v) else { return }
        var dec = EditorDecorations()
        dec.diagnostics = d.diagnostics
        dec.gutterMarks = d.gutterMarks
        if v === activeEditorView && findBar.isVisible {
            dec.findMatches = findMatches
            dec.currentFindMatch = currentFindMatch
        }
        dec.spellErrors = spell.errors[d.id] ?? []
        dec.wordHighlights = wordHighlights[editorViews.first { $0.value === v }?.key ?? ""] ?? []
        // Called from EditorHost.updateNSView (possibly every keystroke): skip the redraw when nothing changed.
        guard !Self.sameDecorations(v.decorations, dec) else { return }
        v.decorations = dec
    }

    static func sameDecorations(_ a: EditorDecorations, _ b: EditorDecorations) -> Bool {
        a.diagnostics == b.diagnostics && a.gutterMarks == b.gutterMarks && a.findMatches == b.findMatches
            && a.currentFindMatch == b.currentFindMatch && a.spellErrors == b.spellErrors
            && a.wordHighlights == b.wordHighlights && a.snippetPlaceholders == b.snippetPlaceholders
    }

    private func selectionChanged(in v: EditorView) {
        if v === activeEditorView { ui.selectionRevision += 1 }
        // The completion popup refilters from its own selection observer (once per edit).
        scheduleWordHighlight(v)
    }

    /// Highlights other occurrences of the word under the caret (small files only).
    private func scheduleWordHighlight(_ v: EditorView) {
        wordHighlightTask?.cancel()
        let k = editorViews.first { $0.value === v }?.key ?? ""
        let e = v.editor
        guard e.buffer.length < 4_000_000, e.selections.count == 1 else {
            if wordHighlights[k] != nil { wordHighlights[k] = nil; refreshDecorations(v) }
            return
        }
        wordHighlightTask = Task { [weak self, weak v] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self, let v else { return }
            let sel = e.selections.primary
            var word = sel.isEmpty ? e.wordRange(at: sel.head) : sel.range
            if word.count > 80 || word.isEmpty { word = 0..<0 }
            var ranges: [Range<Int>] = []
            if !word.isEmpty {
                let bytes = e.buffer.bytes(in: word)
                let isIdent = bytes.allSatisfy { $0 == 95 || ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 >= 0x80 }
                if isIdent {
                    let vis = v.visibleLineRange
                    let lo = e.buffer.lineStart(max(0, vis.lowerBound - 50))
                    let hi = e.buffer.lineEnd(min(e.buffer.lineCount - 1, vis.upperBound + 50))
                    let q = FindQuery(pattern: String(decoding: bytes, as: UTF8.self), isRegex: false, caseSensitive: true, wholeWord: true)
                    ranges = ((try? InBufferSearch.findAll(q, in: e.buffer, limit: 2000, range: lo..<hi)) ?? []).filter { $0 != word }
                }
            }
            if self.wordHighlights[k] != ranges {
                self.wordHighlights[k] = ranges.isEmpty ? nil : ranges
                self.refreshDecorations(v)
            }
        }
    }

    // MARK: Keys

    private func keyContext(for v: EditorView) -> Set<String> {
        var c: Set<String> = ["editorFocus"]
        if findBar.isVisible { c.insert("findVisible") }
        if v.editor.selections.count > 1 { c.insert("multipleSelections") }
        if v.editor.selections.all.contains(where: { !$0.isEmpty }) { c.insert("hasSelection") }
        if ui.panel != nil { c.insert("panelVisible") }
        if let d = document(of: v) { c.insert("lang.\(d.language.id)") }
        return c
    }

    static func stroke(for event: NSEvent) -> KeyStroke? {
        let f = event.modifierFlags
        let special: [UInt16: String] = [
            36: "enter", 76: "keypad_enter", 48: "tab", 53: "escape", 49: "space", 51: "backspace", 117: "delete",
            126: "up", 125: "down", 123: "left", 124: "right", 115: "home", 119: "end", 116: "pageup", 121: "pagedown",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
            103: "f11", 111: "f12", 105: "f13", 107: "f14", 113: "f15",
        ]
        let key: String
        if let s = special[event.keyCode] {
            key = s
        } else if let ch = event.characters(byApplyingModifiers: []), !ch.isEmpty {
            key = ch.lowercased()
        } else if let ch = event.charactersIgnoringModifiers, !ch.isEmpty {
            key = ch.lowercased()
        } else {
            return nil
        }
        return KeyStroke(key: key, command: f.contains(.command), control: f.contains(.control),
                         option: f.contains(.option), shift: f.contains(.shift))
    }

    func handleKey(_ event: NSEvent, in v: EditorView) -> Bool {
        let k = editorViews.first { $0.value === v }?.key ?? ""
        if let c = completions[k], c.isVisible, c.handleKey(event) { return true }
        if signature.isVisible, signature.handleKey(event) { return true }
        guard let stroke = Self.stroke(for: event) else { return false }
        // Plain typing never goes through the keymap.
        let isPlainChar = !stroke.command && !stroke.control && stroke.key.count == 1 && pendingStrokes.isEmpty
        if isPlainChar { return false }
        let seq = pendingStrokes + [stroke]
        switch app.keymap.resolver.resolve(seq, context: keyContext(for: v)) {
        case .command(let b):
            pendingStrokes = []
            ui.chordHint = nil
            app.commands.run(b.command, args: b.args ?? [:], window: self)
            return true
        case .prefix:
            pendingStrokes = seq
            ui.chordHint = KeySequence(seq).displayString + " pressed, waiting for the next key…"
            return true
        case .none:
            if !pendingStrokes.isEmpty {
                pendingStrokes = []
                ui.chordHint = nil
                NSSound.beep()
                return true
            }
            return false
        }
    }

    /// Runs the keymap for focused views other than code editors: terminals, diffs, the sidebar.
    /// Code editors run it themselves (`handleKey(_:in:)`); text fields keep all their keys.
    /// Returns nil when the key was used.
    private func routeKey(_ event: NSEvent) -> NSEvent? {
        guard let w = window, event.window === w, w.isKeyWindow else { return event }
        let responder = w.firstResponder
        if responder is EditorView || responder is NSText { return event }
        let terminal = (responder as? NSView).flatMap { v in terminals.first { v === $0.view || v.isDescendant(of: $0.view) } }
        guard let stroke = Self.stroke(for: event) else { return event }
        // Typing, arrows, Return and Escape belong to the focused view (function keys too, in a terminal).
        let isFunctionKey = stroke.key.count > 1 && stroke.key.hasPrefix("f") && Int(stroke.key.dropFirst()) != nil
        if pendingStrokes.isEmpty && !stroke.command && !stroke.control && !stroke.option && (terminal != nil || !isFunctionKey) {
            return event
        }
        var context: Set<String> = terminal != nil ? [TerminalKeys.context] : []
        if ui.panel != nil { context.insert("panelVisible") }
        let first = pendingStrokes.first ?? stroke
        let seq = pendingStrokes + [stroke]

        /// The key goes to the terminal's program. Control keys are delivered directly, so a menu
        /// item with the same shortcut (⌃G) can't take them.
        func toTerminal() -> NSEvent? {
            guard let terminal, !stroke.command else { return event }
            if stroke.control { terminal.view.keyDown(with: event); return nil }
            return event
        }

        switch app.keymap.resolver.resolve(seq, context: context) {
        case .command(let b):
            pendingStrokes = []
            ui.chordHint = nil
            if terminal != nil, !TerminalKeys.fienHandles(first: first, binding: b) { return toTerminal() }
            // A command with nothing to act on here (an editor command over a terminal) leaves the key alone.
            guard app.commands.isEnabled(b.command, window: self) else { return seq.count > 1 ? nil : toTerminal() }
            app.commands.run(b.command, args: b.args ?? [:], window: self)
            return nil
        case .prefix:
            if terminal != nil, !TerminalKeys.mayStartChord(first) { return toTerminal() }
            pendingStrokes = seq
            ui.chordHint = KeySequence(seq).displayString + " pressed, waiting for the next key…"
            return nil
        case .none:
            if !pendingStrokes.isEmpty {
                pendingStrokes = []
                ui.chordHint = nil
                NSSound.beep()
                return nil
            }
            return toTerminal()
        }
    }

    func escapePressed() -> Bool {
        var consumed = false
        for c in completions.values where c.isVisible { c.hide(); consumed = true }
        if signature.isVisible { signature.hide(); consumed = true }
        if hover.isVisible { hover.hide(); consumed = true }
        if consumed { return true }
        if let e = activeEditorView?.editor, e.selections.count > 1 { e.singleSelection(); return true }
        if findBar.isVisible { hideFind(); return true }
        if ui.panel != nil { ui.panel = nil; return true }
        return false
    }

    // MARK: Theme & settings

    func themeChanged() {
        // Window chrome (sidebar text, palette, menus) follows the theme, not the system:
        // a light theme in Dark mode would otherwise get white sidebar text on a light background.
        window?.appearance = NSAppearance(named: app.theme.isDark ? .darkAqua : .aqua)
        for v in editorViews.values { v.theme = app.theme }
        for t in terminals { applyTerminalTheme(t) }
    }

    func settingsChanged() {
        workspace.applySettings()
        for (k, v) in editorViews {
            let docID = k.split(separator: "|").last.map(String.init)
            let d = workspace.allDocuments.first { $0.id.uuidString == docID }
            var st = workspace.editorStyle(for: d)
            if let d, wordWrapOverride[d.id] != nil { st.wordWrap = wordWrapOverride[d.id]! }
            if v.style != st { v.style = st }
        }
        let s = workspace.settings
        for t in terminals { t.setFont(family: s.effectiveTerminalFontFamily, size: CGFloat(s.effectiveTerminalFontSize)) }
        workspace.lsp.applyOverrides()
    }

    var wordWrapOverride: [UUID: Bool] = [:]

    func style(for doc: Document) -> EditorStyle {
        var st = workspace.editorStyle(for: doc)
        if let o = wordWrapOverride[doc.id] { st.wordWrap = o }
        return st
    }

    func toggleWordWrap() {
        guard let d = workspace.activeDocument else { return }
        let cur = wordWrapOverride[d.id] ?? workspace.editorStyle(for: d).wordWrap
        wordWrapOverride[d.id] = !cur
        for (k, v) in editorViews where k.hasSuffix(d.id.uuidString) { v.style = style(for: d) }
    }

    func spellEnabled(for d: Document) -> Bool {
        workspace.settingsStore.settings(forLanguage: d.language.id).spellCheck && !d.isLargeFile
    }

    // MARK: Waiters (fien --wait)

    func waitForClose(documents: Set<UUID>, done: @escaping () -> Void) {
        waiters.append((documents, done))
    }

    func checkWaiters() {
        let open = Set(workspace.allDocuments.map(\.id))
        var remaining: [(docs: Set<UUID>, done: () -> Void)] = []
        for w in waiters {
            if w.docs.isDisjoint(with: open) { w.done() } else { remaining.append(w) }
        }
        waiters = remaining
    }

    // MARK: NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard Self.confirmTerminateRunningJobs(terminals) else { return false }
        return confirmCloseDirtyDocuments(workspace.dirtyDocuments)
    }

    public func windowWillClose(_ notification: Notification) {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        for w in waiters { w.done() }
        waiters = []
        for t in terminals {
            t.onExit = nil   // its handler would mutate tabs of a window that is going away
            t.terminate()
        }
        for c in completions.values { c.hide() }
        hover.hide()
        signature.hide()
        let ws = workspace
        ws.close()
        Task { await ws.shutdown() }
        app.windowClosed(self)
        // The hosting view's RootView holds this controller: drop it so the controller, its
        // workspace and their file watchers are freed.
        window?.contentView = nil
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        workspace.checkExternalChanges()
    }
}
