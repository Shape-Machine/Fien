import AppKit
import SwiftUI
import FienTheme
import Observation
import FienBuffer
import FienEditor
import FienLSP
import FienSearch
import FienSettings
import FienSyntax
import FienWorkspace

struct PaletteItem: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String = ""
    var detail: String = ""
    var action: @MainActor () -> Void
    /// Called when the item becomes the selected row (used for live theme previews).
    var onHighlight: (@MainActor () -> Void)?
    init(title: String, subtitle: String = "", detail: String = "", action: @escaping @MainActor () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.detail = detail
        self.action = action
    }
}

enum PaletteMode {
    case commands, files, symbols, workspaceSymbols, line, themes, languages, encodings, lineEndings, indentation
    case list(title: String, items: [PaletteItem])

    var placeholder: String {
        switch self {
        case .commands: "Type a command"
        case .files: "Go to file (name:line, @symbol, :line, >command)"
        case .symbols: "Go to symbol in file"
        case .workspaceSymbols: "Go to symbol in project"
        case .line: "Line number (line:column)"
        case .themes: "Select or search for a theme (↑↓ to preview)"
        case .languages: "Set syntax"
        case .encodings: "Reopen with encoding"
        case .lineEndings: "Line endings"
        case .indentation: "Indentation"
        case .list(let t, _): t
        }
    }

    var initialQuery: String {
        switch self {
        case .symbols: "@"
        case .line: ":"
        default: ""
        }
    }
}

struct RankedItem: Identifiable {
    let item: PaletteItem
    let matched: [Int]
    var id: UUID { item.id }
}

/// Drives the palette overlay: a query, a candidate list and the current selection.
@MainActor
@Observable
final class PaletteModel {
    var query: String = "" { didSet { refilter() } }
    private(set) var results: [RankedItem] = []
    var selected = 0 { didSet { if selected != oldValue { highlightCurrent() } } }
    private(set) var mode: PaletteMode = .commands
    /// Run when the palette closes without choosing an item (restores a previewed theme).
    var onDismiss: (@MainActor () -> Void)?
    private var catalogItems: [PaletteItem] = []
    private var catalogTask: Task<Void, Never>?
    private var catalogQuery = ""
    private var base: [PaletteItem] = []
    private var symbolItems: [PaletteItem] = []
    private var symbolDoc: UUID?
    private var workspaceSymbolTask: Task<Void, Never>?
    weak var controller: WorkspaceWindowController?
    var focusSerial = 0
    /// Bumped on every refilter; async results tagged with an older generation are dropped so a
    /// slow search for an earlier query can't replace the current list.
    private(set) var queryGeneration = 0
    /// Bumped every time the palette opens (async loads for a previous session are dropped).
    private(set) var openSerial = 0

    func open(_ m: PaletteMode, controller c: WorkspaceWindowController) {
        controller = c
        mode = m
        openSerial += 1
        workspaceSymbolTask?.cancel()
        onDismiss = nil
        catalogItems = []
        catalogQuery = ""
        catalogTask?.cancel()
        if case .themes = m { onDismiss = { [weak c] in c?.app.setPreviewTheme(nil) } }
        base = buildItems(m)
        symbolItems = []
        symbolDoc = nil
        selected = 0
        focusSerial += 1
        let q = m.initialQuery
        if query == q { refilter() } else { query = q }
    }

    var placeholder: String { mode.placeholder }

    static func applyTheme(_ name: String, app: AppController) {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if dark { app.settings.update(\.themeDark, name) } else { app.settings.update(\.themeLight, name) }
        app.setPreviewTheme(nil)
    }

    /// Open VSX results for the typed query, one row per theme variant.
    private func searchCatalog(_ q: String) {
        guard let c = controller, q != catalogQuery else { return }
        catalogQuery = q
        catalogTask?.cancel()
        catalogItems = []
        guard q.count >= 2 else { return }
        let app = c.app
        let serial = openSerial
        catalogTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let entries = await app.themeStore.quickSearch(q)
            guard !Task.isCancelled, let self, case .themes = self.mode, self.openSerial == serial, self.catalogQuery == q else { return }
            let installed = Set(app.themes.availableThemeNames)
            var items: [PaletteItem] = []
            for e in entries where !app.themeStore.isInstalled(e.id) {
                for v in e.variants where !installed.contains(v.label) {
                    var item = PaletteItem(title: v.label, subtitle: "\(e.displayName) · Open VSX", detail: ThemeStoreFormat.count(e.downloads)) {
                        Task {
                            guard (try? await app.themeStore.install(e)) != nil else { return }
                            // Installed names may carry a disambiguating suffix ("Dracula (publisher)").
                            let names = app.themes.themeNames(inPackage: e.id)
                            let name = names.first { $0 == v.label } ?? names.first { $0.hasPrefix(v.label + " (") } ?? names.first ?? v.label
                            Self.applyTheme(name, app: app)
                        }
                    }
                    item.onHighlight = { [weak self] in
                        Task { [weak self] in
                            guard let themes = await app.themeStore.loadPreview(e) else { return }
                            // Only if this row is still the selected one.
                            guard let self, self.selected < self.results.count, self.results[self.selected].item.title == v.label,
                                  let t = themes.first(where: { $0.name == v.label }) ?? themes.first else { return }
                            app.setPreviewTheme(t)
                        }
                    }
                    items.append(item)
                }
            }
            self.catalogItems = items
            self.refilter()
        }
    }

    private func highlightCurrent() {
        guard selected < results.count else { return }
        results[selected].item.onHighlight?()
    }

    // MARK: Building

    private func buildItems(_ m: PaletteMode) -> [PaletteItem] {
        guard let c = controller else { return [] }
        let app = c.app
        let ws = c.workspace
        switch m {
        case .commands:
            return app.commands.paletteCommands.map { cmd in
                let keys = app.keymap.resolver.bindings(forCommand: cmd.id).first?.displayString ?? ""
                return PaletteItem(title: cmd.category.isEmpty || cmd.title.contains(":") ? cmd.title : "\(cmd.category): \(cmd.title)",
                                   detail: keys) { [weak c] in app.commands.run(cmd.id, window: c) }
            }
        case .files:
            var seen = Set<String>()
            var out: [PaletteItem] = []
            for d in ws.activeGroup.tabs.reversed() + ws.allDocuments {
                let key = d.url?.path ?? d.id.uuidString
                guard seen.insert(key).inserted else { continue }
                let rel = d.url.map { ws.displayPath(for: $0) } ?? d.displayName
                out.append(PaletteItem(title: rel, subtitle: "open") { [weak c] in
                    guard let c, let d = c.liveDocument(for: d) else { return }
                    c.workspace.select(d, in: c.workspace.activeGroup)
                    if !c.workspace.activeGroup.tabs.contains(where: { $0.id == d.id }) { c.workspace.activeGroup.tabs.append(d) }
                    c.activeEditorChanged()
                    c.focusEditor()
                })
            }
            for f in ws.fileIndex where !seen.contains(f.url.path) {
                out.append(PaletteItem(title: f.relativePath) { [weak c] in c?.openFile(f.url) })
            }
            return out
        case .themes:
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let current = dark ? app.settings.settings.themeDark : app.settings.settings.themeLight
            let names = app.themes.availableThemeNames
            // The current theme first, so opening the palette previews nothing new.
            return ([current] + names.filter { $0 != current }).filter(names.contains).map { name in
                var item = PaletteItem(title: name, subtitle: name == current ? "current" : "installed") {
                    Self.applyTheme(name, app: app)
                }
                item.onHighlight = { if let t = app.themes.theme(named: name) { app.setPreviewTheme(t) } }
                return item
            }
        case .languages:
            return ([Language.plainText] + LanguageRegistry.all).map { lang in
                PaletteItem(title: lang.name, subtitle: lang.id) { [weak c] in
                    guard let c, let d = c.workspace.activeDocument else { return }
                    d.setLanguage(lang, settings: c.workspace.settingsStore.settings(forLanguage: lang.id))
                    for (k, v) in c.editorViews where k.hasSuffix(d.id.uuidString) { v.highlighter = d.highlighter; v.style = c.style(for: d) }
                    c.workspace.lsp.documentClosed(d)
                    c.workspace.lsp.documentOpened(d)
                    c.ui.selectionRevision += 1
                }
            }
        case .encodings:
            return TextEncoding.allCases.flatMap { enc in [
                PaletteItem(title: "Reopen with \(enc.displayName)") { [weak c] in
                    guard let c, let d = c.workspace.activeDocument else { return }
                    if d.isDirty {
                        let a = NSAlert()
                        a.messageText = "Reopen \(d.displayName) with \(enc.displayName)?"
                        a.informativeText = "Unsaved changes are discarded."
                        a.addButton(withTitle: "Reopen")
                        a.addButton(withTitle: "Cancel")
                        guard a.runModal() == .alertFirstButtonReturn else { return }
                    }
                    do { try d.reopen(with: enc, settings: c.workspace.settings) } catch { c.app.alert("Can’t reopen \(d.displayName)", WorkspaceWindowController.reason(error)) }
                    for (k, v) in c.editorViews where k.hasSuffix(d.id.uuidString) { v.highlighter = d.highlighter }
                },
                PaletteItem(title: "Save with \(enc.displayName)") { [weak c] in
                    guard let c, let d = c.workspace.activeDocument else { return }
                    d.setEncoding(enc)
                    c.ui.selectionRevision += 1
                },
            ] }
        case .lineEndings:
            return LineEnding.allCases.map { le in
                PaletteItem(title: le.displayName, subtitle: le == .lf ? "Unix / macOS" : le == .crlf ? "Windows" : "Classic Mac") { [weak c] in
                    c?.workspace.activeDocument?.setLineEnding(le)
                    c?.ui.selectionRevision += 1
                }
            }
        case .indentation:
            var out: [PaletteItem] = [
                PaletteItem(title: "Indent using spaces") { [weak c] in c?.setIndentation(spaces: true, size: nil) },
                PaletteItem(title: "Indent using tabs") { [weak c] in c?.setIndentation(spaces: false, size: nil) },
            ]
            for n in [2, 3, 4, 8] {
                out.append(PaletteItem(title: "Tab width: \(n)") { [weak c] in
                    guard let c, let e = c.activeEditorView?.editor else { return }
                    c.setIndentation(spaces: e.config.insertSpaces, size: n)
                })
            }
            out.append(PaletteItem(title: "Convert indentation to spaces") { [weak c] in c?.convertIndentation(toSpaces: true) })
            out.append(PaletteItem(title: "Convert indentation to tabs") { [weak c] in c?.convertIndentation(toSpaces: false) })
            out.append(PaletteItem(title: "Detect indentation from contents") { [weak c] in
                guard let c, let e = c.activeEditorView?.editor, let g = IndentationDetector.detect(e.buffer) else { return }
                c.setIndentation(spaces: g.insertSpaces, size: g.insertSpaces ? g.tabSize : nil)
            })
            return out
        case .list(_, let items):
            return items
        case .symbols, .workspaceSymbols, .line:
            return []
        }
    }

    // MARK: Filtering

    private func effectiveMode() -> (PaletteMode, String) {
        if case .files = mode {
            if query.hasPrefix(">") { return (.commands, String(query.dropFirst())) }
            if query.hasPrefix("@") { return (.symbols, String(query.dropFirst())) }
            if query.hasPrefix(":") { return (.line, String(query.dropFirst())) }
            if query.hasPrefix("#") { return (.workspaceSymbols, String(query.dropFirst())) }
        }
        if case .symbols = mode { return (.symbols, query.hasPrefix("@") ? String(query.dropFirst()) : query) }
        if case .line = mode { return (.line, query.hasPrefix(":") ? String(query.dropFirst()) : query) }
        return (mode, query)
    }

    func refilter() {
        queryGeneration &+= 1
        let generation = queryGeneration
        let (m, q) = effectiveMode()
        switch m {
        case .line:
            let parts = q.split(separator: ":").compactMap { Int($0) }
            if let line = parts.first, let c = controller, let e = c.activeEditorView?.editor {
                let col = parts.count > 1 ? parts[1] : nil
                let l = max(1, min(line, e.buffer.lineCount))
                results = [RankedItem(item: PaletteItem(title: "Go to line \(l)\(col.map { ", column \($0)" } ?? "")", subtitle: "of \(e.buffer.lineCount)") { [weak c] in
                    guard let c, let d = c.workspace.activeDocument else { return }
                    let lineBytes = d.editor.buffer.lineBytes(l - 1)
                    let colOff = col.map { TextUnicode.byteOffset(ofUTF16: max(0, $0 - 1), in: lineBytes) } ?? 0
                    let off = d.editor.buffer.lineStart(l - 1) + min(colOff, lineBytes.count)
                    c.recordJump()
                    c.select(off..<off, in: d)
                }, matched: [])]
                c.activeEditorView?.scroll(toLine: l - 1, center: true)
            } else {
                results = [RankedItem(item: PaletteItem(title: "Type a line number", subtitle: "") {}, matched: [])]
            }
        case .symbols:
            loadSymbolsIfNeeded()
            rank(symbolItems, q)
        case .workspaceSymbols:
            workspaceSymbolTask?.cancel()
            guard let c = controller else { return }
            let query = q
            workspaceSymbolTask = Task { [weak self, weak c] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, let c else { return }
                let syms = await c.workspace.lsp.workspaceSymbols(query: query)
                guard !Task.isCancelled, self.isCurrent(generation) else { return }
                let items = syms.prefix(500).map { s in
                    PaletteItem(title: s.name, subtitle: s.containerName ?? "", detail: s.uri.flatMap { URL(string: $0)?.lastPathComponent } ?? "") { [weak c] in
                        guard let c, let uri = s.uri else { return }
                        c.navigate(to: Location(uri: uri, range: s.selectionRange))
                    }
                }
                self.rank(Array(items), query)
            }
        case .commands where !(isMode(.commands)):
            rank(buildItems(.commands), q)
        case .themes:
            rank(base, q)
            if !catalogItems.isEmpty {
                let sel = selected
                results += catalogItems.map { RankedItem(item: $0, matched: []) }
                selected = sel
            }
            searchCatalog(q)
        case .files:
            // Support "name:line" suffix for files.
            var fq = q
            var line: Int?
            if let r = q.range(of: ":\\d+(:\\d+)?$", options: .regularExpression) {
                line = Int(q[r].dropFirst().split(separator: ":").first ?? "")
                fq = String(q[..<r.lowerBound])
            }
            if let line {
                let items = base.map { it -> PaletteItem in
                    var copy = it
                    let act = it.action
                    copy.action = { [weak self] in
                        act()
                        guard let c = self?.controller, let d = c.workspace.activeDocument else { return }
                        let l = max(0, min(line - 1, d.editor.buffer.lineCount - 1))
                        let off = d.editor.buffer.lineStart(l)
                        c.select(off..<off, in: d)
                    }
                    return copy
                }
                rank(items, fq)
            } else {
                rank(base, fq)
            }
        default:
            rank(base, q)
        }
    }

    /// Go to file listing files (not one of its `>`, `@`, `:` or `#` prefixes).
    private var isFileMode: Bool {
        if case .files = effectiveMode().0 { return true }
        return false
    }

    private func isMode(_ m: PaletteMode) -> Bool {
        if case .commands = mode, case .commands = m { return true }
        return false
    }

    private func rank(_ items: [PaletteItem], _ q: String) {
        let titles = items.map(\.title)
        // File paths keep full fuzzy matching; titles drop letters scattered inside words,
        // so "sort" doesn’t list "Close other tabs".
        let ranked = isFileMode
            ? FuzzyMatcher.rank(query: q, candidates: titles, limit: 300)
            : FuzzyMatcher.rankTitles(query: q, titles: titles, limit: 300)
        results = ranked.map { RankedItem(item: items[$0.index], matched: $0.match.matchedIndices) }
        let old = selected
        selected = min(selected, max(0, results.count - 1))
        if !q.isEmpty { selected = 0 }
        if selected == old { highlightCurrent() }
    }

    /// True when no newer query has been filtered since `generation` was taken.
    func isCurrent(_ generation: Int) -> Bool { generation == queryGeneration }

    private func loadSymbolsIfNeeded() {
        guard let c = controller, let d = c.workspace.activeDocument, symbolDoc != d.id else { return }
        symbolDoc = d.id
        let serial = openSerial
        symbolItems = (d.highlighter?.symbols() ?? []).map { s in
            PaletteItem(title: s.name, subtitle: s.kind.rawValue, detail: "\(d.editor.buffer.line(at: s.range.lowerBound) + 1)") { [weak c] in
                c?.recordJump()
                c?.select(s.range, in: d)
            }
        }
        // Prefer language-server symbols when available (more complete), replacing the syntax ones.
        Task { [weak self, weak c] in
            guard let c, let syms = await c.workspace.lsp.documentSymbols(d), !syms.isEmpty, let self,
                  self.openSerial == serial, self.symbolDoc == d.id else { return }
            let enc = c.workspace.lsp.encoding(for: d)
            self.symbolItems = syms.flatMap(\.flattened).map { s in
                let off = LSPCoordinator.offset(s.selectionRange.start, in: d.editor.buffer, encoding: enc)
                let end = LSPCoordinator.offset(s.selectionRange.end, in: d.editor.buffer, encoding: enc)
                return PaletteItem(title: s.name, subtitle: s.detail ?? "", detail: "\(s.selectionRange.start.line + 1)") { [weak c] in
                    c?.recordJump()
                    c?.select(off..<max(off, end), in: d)
                }
            }
            self.refilter()
        }
    }

    func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selected = (selected + delta + results.count) % results.count
    }

    func commit() {
        guard selected < results.count else { return }
        let action = results[selected].item.action
        onDismiss = nil
        controller?.closePalette(refocus: true)
        action()
    }
}

extension WorkspaceWindowController {
    func showPalette(_ m: PaletteMode) {
        // The editor (an AppKit view) keeps first responder otherwise, and SwiftUI focus can't take it.
        window?.makeFirstResponder(nil)
        palette.open(m, controller: self)
        ui.palette = m
        ui.paletteSerial += 1
    }

    func closePalette(refocus: Bool) {
        palette.onDismiss?()
        palette.onDismiss = nil
        ui.palette = nil
        if refocus { focusEditor() }
    }
}

// MARK: View

struct PaletteView: View {
    @Bindable var model: PaletteModel
    let theme: ThemeColors
    let onClose: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            TextField(model.placeholder, text: $model.query)
                .textFieldStyle(.plain)
                .font(.ui(15))
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .focused($focused)
                .onSubmit { model.commit() }
                .onKeyPress(.downArrow) { model.move(1); return .handled }
                .onKeyPress(.upArrow) { model.move(-1); return .handled }
                .onKeyPress(.escape) { onClose(); return .handled }
                .onKeyPress(keys: [KeyEquivalent("n"), KeyEquivalent("p")], phases: .down) { press in
                    guard press.modifiers.contains(.control) else { return .ignored }
                    model.move(press.key == KeyEquivalent("n") ? 1 : -1)
                    return .handled
                }
            if !model.results.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.results.enumerated()), id: \.element.id) { i, r in
                                // Identity is the item alone (no index-based `.id`): with index ids the
                                // lazy stack reused rows from the previous query and showed stale titles.
                                PaletteRow(item: r, isSelected: i == model.selected)
                                    .contentShape(Rectangle())
                                    .onTapGesture { model.selected = i; model.commit() }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 380)
                    .onChange(of: model.selected) { _, s in
                        if s < model.results.count { proxy.scrollTo(model.results[s].id) }
                    }
                }
            }
        }
        .frame(width: 640)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
        .onAppear { focusField() }
        .onChange(of: model.focusSerial) { _, _ in focusField() }
    }

    /// Focus after the palette is in the window (setting it during the same update is ignored).
    private func focusField() {
        focused = false
        DispatchQueue.main.async { focused = true }
    }
}

private struct PaletteRow: View {
    let item: RankedItem
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                highlighted(item.item.title, item.matched)
                    .font(.ui(13))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !item.item.subtitle.isEmpty {
                    Text(item.item.subtitle).font(.ui(11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if !item.item.detail.isEmpty {
                Text(item.item.detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor.opacity(0.28) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
    }

    private func highlighted(_ s: String, _ idx: [Int]) -> Text {
        guard !idx.isEmpty else { return Text(s) }
        let set = Set(idx)
        var attr = AttributedString()
        for (i, ch) in s.enumerated() {
            var piece = AttributedString(String(ch))
            if set.contains(i) { piece.font = .ui(13, weight: .bold); piece.foregroundColor = .accentColor }
            attr += piece
        }
        return Text(attr)
    }
}

enum ThemeStoreFormat {
    static func count(_ n: Int) -> String {
        switch n {
        case 1_000_000...: String(format: "↓%.1fM", Double(n) / 1_000_000)
        case 1_000...: String(format: "↓%.0fK", Double(n) / 1_000)
        default: "↓\(n)"
        }
    }
}
