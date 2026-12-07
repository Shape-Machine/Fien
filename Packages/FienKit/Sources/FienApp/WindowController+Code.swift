import AppKit
import FienEditor
import FienSyntax
import FienEditorView
import FienIntelUI
import FienLSP
import FienWorkspace

extension WorkspaceWindowController {
    // MARK: Completion

    static func isIdentByte(_ b: UInt8) -> Bool {
        b == 95 || b == 36 || (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b >= 0x80
    }

    /// Start of the identifier ending at `offset`.
    func wordStart(_ e: Editor, _ offset: Int) -> Int {
        let line = e.buffer.line(at: offset)
        let ls = e.buffer.lineStart(line)
        let bytes = e.lineBytes(line)
        var i = min(offset - ls, bytes.count)
        while i > 0 && Self.isIdentByte(bytes[i - 1]) { i -= 1 }
        return ls + i
    }

    func textTyped(_ text: String, in v: EditorView) {
        guard let d = document(of: v), let last = text.unicodeScalars.last else { return }
        let c = completion(for: v)
        let settings = workspace.settingsStore.settings(forLanguage: d.language.id)
        Task { [weak self, weak v] in
            guard let self, let v else { return }
            let caps = await self.workspace.lsp.capabilities(d)
            let ch = String(last)
            if let caps, caps.signatureHelpTriggerCharacters.contains(ch) || caps.signatureHelpRetriggerCharacters.contains(ch) {
                self.requestSignatureHelp(trigger: ch)
            } else if ch == ")" {
                self.signature.hide()
            } else if self.signature.isVisible {
                self.requestSignatureHelp(trigger: nil)
            }
            if c.isVisible {
                // Plain typing is refiltered by the popup's own selection observer.
                if let caps, caps.completionTriggerCharacters.contains(ch) { self.triggerCompletion(character: ch, view: v) }
                return
            }
            guard settings.completionAutoTrigger, !v.editor.isLargeFile else { return }
            if let caps, caps.completionTriggerCharacters.contains(ch) {
                self.triggerCompletion(character: ch, view: v)
            } else if last.properties.isAlphabetic || last == "_" {
                let e = v.editor
                let head = e.selections.primary.head
                if head - self.wordStart(e, head) >= 2 || (caps != nil && head - self.wordStart(e, head) >= 1) {
                    self.triggerCompletion(character: nil, view: v, auto: true)
                }
            }
        }
    }

    func triggerCompletion(character: String?, view: EditorView? = nil, auto: Bool = false) {
        guard let v = view ?? activeEditorView, let d = document(of: v) else { return }
        completionTask?.cancel()
        let e = v.editor
        let head = e.selections.primary.head
        let anchor = wordStart(e, head)
        let version = e.version
        completionTask = Task { [weak self, weak v] in
            if auto { try? await Task.sleep(for: .milliseconds(40)) }
            guard !Task.isCancelled, let self, let v else { return }
            var items: [CompletionItem] = []
            var enc: PositionEncoding = .utf16
            if let r = await self.workspace.lsp.completion(d, at: e.selections.primary.head, triggerCharacter: character) {
                items = r.items
                enc = r.encoding
            }
            guard !Task.isCancelled else { return }
            let caret = e.selections.primary.head
            guard caret >= anchor, e.buffer.line(at: caret) == e.buffer.line(at: anchor) else { return }
            let prefix = e.buffer.string(in: anchor..<caret)
            if self.workspace.settingsStore.settings(forLanguage: d.language.id).wordCompletion, !prefix.isEmpty {
                let known = Set(items.map(\.label))
                let words = WordCompletion.candidates(in: e.buffer, prefix: prefix, near: caret).filter { !known.contains($0) }
                items += words.map { CompletionItem(label: $0, kind: .text) }
            }
            _ = version
            guard !items.isEmpty else { self.completion(for: v).hide(); return }
            self.completion(for: v).show(items: items, anchor: anchor, encoding: enc)
        }
    }

    // MARK: Signature help

    func requestSignatureHelp(trigger: String?) {
        guard let v = activeEditorView, let d = document(of: v) else { return }
        signatureTask?.cancel()
        signatureTask = Task { [weak self, weak v] in
            guard let self, let v else { return }
            let off = v.editor.selections.primary.head
            guard let help = await self.workspace.lsp.signatureHelp(d, at: off, triggerCharacter: trigger),
                  !help.signatures.isEmpty, !Task.isCancelled else {
                self.signature.hide()
                return
            }
            self.signature.show(help, at: v.caretRect(for: v.editor.selections.primary.head), in: v)
        }
    }

    // MARK: Hover

    func hoverRequested(at offset: Int, rect: NSRect, in v: EditorView) {
        guard let d = document(of: v) else { return }
        hoverTask?.cancel()
        let diags = d.diagnostics.filter { $0.range.contains(offset) || ($0.range.isEmpty && $0.range.lowerBound == offset) }
        if !diags.isEmpty {
            hover.showDiagnostics(diags.map(\.message), at: rect, in: v)
            return
        }
        guard workspace.lsp.hasServer(d) else { return }
        hoverTask = Task { [weak self, weak v] in
            guard let self, let v, let md = await self.workspace.lsp.hover(d, at: offset), !Task.isCancelled else { return }
            self.hover.show(markdown: md, at: rect, in: v)
        }
    }

    func showHoverAtCaret() {
        guard let v = activeEditorView else { return }
        let off = v.editor.selections.primary.head
        hoverRequested(at: off, rect: v.caretRect(for: off), in: v)
    }

    // MARK: Definition & references

    func gotoDefinition() {
        guard let v = activeEditorView, let d = document(of: v) else { return }
        let off = v.editor.selections.primary.head
        if openTemplateReference(in: d, at: off) { return }
        Task { [weak self] in
            guard let self else { return }
            let locs = await self.workspace.lsp.definition(d, at: off)
            if locs.count == 1 { self.navigate(to: locs[0]); return }
            if locs.count > 1 { self.showLocations(locs, title: "Definitions"); return }
            // Fallback: syntax symbols with the same name in open documents.
            let word = v.editor.buffer.string(in: v.editor.wordRange(at: off))
            guard !word.isEmpty else { NSSound.beep(); return }
            for doc in [d] + self.workspace.allDocuments.filter({ $0.id != d.id }) {
                if let s = doc.highlighter?.symbols().first(where: { $0.name == word }) {
                    self.recordJump()
                    self.select(s.range, in: doc)
                    return
                }
            }
            self.workspace.statusMessage = "No definition found for \(word)"
            NSSound.beep()
        }
    }

    /// Go to definition on a template name (`{% extends "base.html" %}`, `@include('nav')`,
    /// `render "form"`) opens that template. Returns false when the caret isn't on one or the
    /// name doesn't resolve to a file (so the LSP / symbol fallback runs).
    func openTemplateReference(in d: Document, at off: Int) -> Bool {
        let grammar = d.language.grammar
        guard TemplateNavigation.isTemplate(grammar: grammar), let grammar else { return false }
        let buf = d.editor.buffer
        let line = buf.line(at: off)
        let text = buf.string(in: buf.lineStart(line)..<(buf.lineStart(line) + buf.lineBytes(line).count))
        guard let name = TemplateNavigation.reference(grammar: grammar, line: text, column: off - buf.lineStart(line)) else { return false }
        let docPath = d.url?.path ?? ""
        let fm = FileManager.default
        let relative = TemplateNavigation.documentRelativeCandidates(grammar: grammar, name: name, documentPath: docPath)
            .filter { fm.fileExists(atPath: $0) }
        let indexed = TemplateNavigation.resolve(grammar: grammar, name: name,
                                                 files: workspace.fileIndex.map(\.url.path), from: docPath)
        // Explicitly relative names ("./x", "../x") mean the document's folder; others are looked
        // up in the project first, falling back to the document's folder.
        let explicit = name.hasPrefix("./") || name.hasPrefix("../")
        // Nothing found: let the language server / symbol fallback have a go.
        guard let target = (explicit ? relative + indexed : indexed + relative).first else { return false }
        recordJump()
        _ = openFile(URL(fileURLWithPath: target), recordingJump: false)
        return true
    }

    func findReferences() {
        guard let v = activeEditorView, let d = document(of: v) else { return }
        let off = v.editor.selections.primary.head
        Task { [weak self] in
            guard let self else { return }
            let locs = await self.workspace.lsp.references(d, at: off)
            if locs.isEmpty { self.workspace.statusMessage = "No references found"; NSSound.beep(); return }
            self.showLocations(locs, title: "References")
        }
    }

    func navigate(to loc: Location) {
        guard let url = loc.url else { return }
        // Exactly one jump point, recorded at the origin before anything is opened.
        recordJump()
        guard let doc = workspace.document(for: url) ?? openFile(url, recordingJump: false) else { return }
        let enc = workspace.lsp.encoding(for: doc)
        let lo = LSPCoordinator.offset(loc.range.start, in: doc.editor.buffer, encoding: enc)
        let hi = LSPCoordinator.offset(loc.range.end, in: doc.editor.buffer, encoding: enc)
        select(lo..<max(lo, hi), in: doc)
    }

    func showLocations(_ locs: [Location], title: String) {
        let items = locs.map { loc -> PaletteItem in
            let path = loc.url?.path ?? loc.uri
            let rel = loc.url.map { workspace.displayPath(for: $0) } ?? path
            let preview = Self.linePreview(url: loc.url, line: loc.range.start.line, workspace: workspace)
            return PaletteItem(title: preview.isEmpty ? rel : preview, subtitle: "\(rel):\(loc.range.start.line + 1)") { [weak self] in
                self?.navigate(to: loc)
            }
        }
        showPalette(.list(title: title, items: items))
    }

    static func linePreview(url: URL?, line: Int, workspace: Workspace) -> String {
        guard let url else { return "" }
        if let d = workspace.document(for: url), line < d.editor.buffer.lineCount {
            return d.editor.buffer.lineString(line).trimmingCharacters(in: .whitespaces)
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 20_000_000 else { return "" }
        var cur = 0
        var start = 0
        for (i, b) in data.enumerated() where b == 10 {
            if cur == line { return String(decoding: data[start..<i], as: UTF8.self).trimmingCharacters(in: .whitespaces) }
            cur += 1
            start = i + 1
        }
        return cur == line ? String(decoding: data[start...], as: UTF8.self).trimmingCharacters(in: .whitespaces) : ""
    }

    // MARK: Rename / actions / format

    func renameSymbol() {
        guard let v = activeEditorView, let d = document(of: v) else { return }
        let e = v.editor
        let off = e.selections.primary.head
        let wr = e.wordRange(at: off)
        let current = e.buffer.string(in: wr)
        guard workspace.lsp.hasServer(d) else {
            // No server: Sublime-style fallback — select every occurrence for multi-cursor editing.
            e.setSelection(Selection(anchor: wr.lowerBound, head: wr.upperBound))
            e.selectAllOccurrences()
            workspace.statusMessage = "No language server: selected all occurrences of \(current)"
            return
        }
        let a = NSAlert()
        a.messageText = "Rename symbol"
        a.informativeText = "New name for \(current):"
        let field = NSTextField(string: current)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: "Rename")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !newName.isEmpty, newName != current else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                if try await self.workspace.lsp.rename(d, at: off, to: newName) {
                    self.showStatus("Renamed \(current) to \(newName)")
                } else {
                    self.workspace.statusMessage = "Can’t rename \(current): the language server returned no edits"
                }
            } catch {
                self.app.alert("Can’t rename \(current)", Self.reason(error))
            }
        }
    }

    func showCodeActions() {
        guard let v = activeEditorView, let d = document(of: v) else { return }
        let r = v.editor.selections.primary.range
        Task { [weak self] in
            guard let self else { return }
            let actions = await self.workspace.lsp.codeActions(d, range: r)
            guard !actions.isEmpty else { self.workspace.statusMessage = "No code actions available"; return }
            let items = actions.map { a -> PaletteItem in
                let (title, sub): (String, String) = switch a {
                case .command(let c): (c.title, "command")
                case .action(let x): (x.title, x.kind ?? "")
                }
                return PaletteItem(title: title, subtitle: sub) { [weak self] in
                    guard let self else { return }
                    Task { await self.workspace.lsp.perform(a, for: d) }
                }
            }
            self.showPalette(.list(title: "Code actions", items: items))
        }
    }

    func formatDocument() {
        guard let d = workspace.activeDocument else { return }
        Task { [weak self] in
            guard let self else { return }
            if await self.workspace.lsp.format(d) {
                self.showStatus("Formatted")
            } else {
                self.workspace.statusMessage = "No formatter available for \(d.language.name)"
            }
        }
    }

    // MARK: Diagnostics

    func gotoDiagnostic(forward: Bool) {
        guard let v = activeEditorView, let d = document(of: v), !d.diagnostics.isEmpty else { NSSound.beep(); return }
        let head = v.editor.selections.primary.head
        let sorted = d.diagnostics.sorted { $0.range.lowerBound < $1.range.lowerBound }
        let target = forward ? (sorted.first { $0.range.lowerBound > head } ?? sorted.first!)
                             : (sorted.last { $0.range.lowerBound < head } ?? sorted.last!)
        select(target.range.lowerBound..<target.range.lowerBound, in: d)
        DispatchQueue.main.async { [weak self, weak v] in
            guard let self, let v else { return }
            self.hover.showDiagnostics([target.message], at: v.caretRect(for: target.range.lowerBound), in: v)
        }
    }
}
