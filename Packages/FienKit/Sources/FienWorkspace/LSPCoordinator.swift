import Foundation
import Observation
import FienBuffer
import FienEditor
import FienEditorView
import FienLSP
import FienSettings

/// Connects open documents to language servers: lifecycle, incremental sync, diagnostics and requests.
@MainActor
@Observable
public final class LSPCoordinator {
    public let manager: ServerManager
    public var rootURL: URL?
    /// All project folders; running servers are told when this changes.
    public var workspaceFolders: [URL] = [] {
        didSet {
            guard workspaceFolders != oldValue else { return }
            let folders = workspaceFolders
            for c in clients.values { Task { await c.setWorkspaceFolders(folders) } }
        }
    }
    /// Short status for the status bar, keyed by language id ("sourcekit-lsp", "indexing…", "not installed").
    public private(set) var statusByLanguage: [String: String] = [:]
    public private(set) var progressText: String?
    /// Diagnostics for every file a server reported on, for the Problems panel.
    public private(set) var allDiagnostics: [URL: [Diagnostic]] = [:]
    public private(set) var logLines: [String] = []

    @ObservationIgnored private let settingsStore: SettingsStore
    @ObservationIgnored private var clients: [String: LanguageServerClient] = [:]        // server id → client
    @ObservationIgnored private var starting: [String: Task<LanguageServerClient?, Never>] = [:]
    @ObservationIgnored private var docServer: [UUID: String] = [:]                      // doc → server id
    @ObservationIgnored private var openURIs: [UUID: URL] = [:]
    @ObservationIgnored private var docs: [UUID: WeakDoc] = [:]
    @ObservationIgnored private var chain: [String: Task<Void, Never>] = [:]             // per-server ordered sends
    @ObservationIgnored private var failedLanguages: Set<String> = []
    @ObservationIgnored public weak var workspace: Workspace?

    final class WeakDoc { weak var doc: Document?; init(_ d: Document) { doc = d } }
    final class WeakSelf: @unchecked Sendable { weak var value: LSPCoordinator?; init(_ v: LSPCoordinator) { value = v } }

    public init(settingsStore: SettingsStore, manager: ServerManager = ServerManager()) {
        self.settingsStore = settingsStore
        self.manager = manager
        applyOverrides()
    }

    public func applyOverrides() {
        var paths: [String: String] = [:]
        for (id, o) in settingsStore.settings.lsp { if let p = o.path, !p.isEmpty { paths[id] = (p as NSString).expandingTildeInPath } }
        let m = manager
        Task { await m.setCustomPaths(paths) }
    }

    private func eligible(_ doc: Document) -> Bool {
        guard doc.url != nil, !doc.isLargeFile, !doc.looksBinary else { return false }
        let max = Int(settingsStore.settings.lspMaxFileMB * 1_048_576)
        return doc.editor.buffer.length <= max && doc.language.id != "plaintext"
    }

    // MARK: Client lifecycle

    private func client(forLanguage lang: String) async -> (String, LanguageServerClient)? {
        guard let root = rootURL ?? openURIs.values.first?.deletingLastPathComponent() else { return nil }
        guard let resolved = await manager.resolve(languageId: lang) else {
            statusByLanguage[lang] = "No server"
            return nil
        }
        let sid = resolved.definition.id
        if settingsStore.settings.lsp[sid]?.enabled == false { statusByLanguage[lang] = "Disabled"; return nil }
        if let c = clients[sid] { return (sid, c) }
        if let t = starting[sid] { return await t.value.map { (sid, $0) } }
        var server = resolved
        if let args = settingsStore.settings.lsp[sid]?.args { server.arguments = args }
        statusByLanguage[lang] = "Starting \(resolved.definition.name)…"
        let box = WeakSelf(self)
        let folders = workspaceFolders
        let task = Task<LanguageServerClient?, Never> {
            let c = LanguageServerClient(server: server, rootURL: root, workspaceFolders: folders)
            await c.setHandlers(
                onDiagnostics: { url, diags in Task { @MainActor in box.value?.receive(url: url, diagnostics: diags) } },
                onApplyEdit: { edit in await MainActor.run { box.value?.apply(edit) ?? false } },
                onLog: { line in Task { @MainActor in box.value?.log(line) } },
                onExit: { status in Task { @MainActor in box.value?.serverExited(sid, status: status) } },
                onProgress: { text, done in Task { @MainActor in box.value?.progressText = done ? nil : text } })
            do {
                try await c.start()
                return c
            } catch {
                await MainActor.run {
                    box.value?.log("[\(sid)] failed to start: \(error.localizedDescription)")
                    box.value?.statusByLanguage[lang] = "Failed"
                }
                return nil
            }
        }
        starting[sid] = task
        let c = await task.value
        starting[sid] = nil
        if let c {
            clients[sid] = c
            await refreshCaps(sid, c)
            statusByLanguage[lang] = resolved.definition.name
            return (sid, c)
        }
        return nil
    }

    private func serverExited(_ sid: String, status: Int32) {
        clients[sid] = nil
        log("[\(sid)] exited with status \(status)")
        for (id, s) in docServer where s == sid { docServer[id] = nil; openURIs[id] = nil }
        for (lang, _) in statusByLanguage { statusByLanguage[lang] = statusByLanguage[lang] == nil ? nil : "Stopped" }
    }

    private func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 2000 { logLines.removeFirst(500) }
    }

    /// Restarts every running server and reopens documents.
    public func restartAll() async {
        let docsToReopen = docs.values.compactMap(\.doc)
        await shutdownAll()
        for d in docsToReopen { documentOpened(d) }
    }

    public func shutdownAll() async {
        let cs = Array(clients.values)
        clients.removeAll()
        docServer.removeAll()
        openURIs.removeAll()
        await withTaskGroup(of: Void.self) { g in for c in cs { g.addTask { await c.shutdown() } } }
    }

    private func enqueue(_ sid: String, _ op: @escaping @Sendable () async -> Void) {
        let prev = chain[sid]
        chain[sid] = Task {
            await prev?.value
            await op()
        }
    }

    // MARK: Document sync

    public func documentOpened(_ doc: Document) {
        docs[doc.id] = WeakDoc(doc)
        guard eligible(doc), let url = doc.url else { return }
        let lang = doc.language.id
        Task { [weak self, weak doc] in
            guard let self, let doc, let (sid, c) = await self.client(forLanguage: lang) else { return }
            guard self.openURIs[doc.id] == nil else { return }
            self.docServer[doc.id] = sid
            self.openURIs[doc.id] = url
            let text = doc.editor.buffer.string
            let version = doc.lspVersion
            self.enqueue(sid) { try? await c.didOpen(uri: url, languageId: lang, version: version, text: text) }
        }
    }

    public func documentChanged(_ doc: Document, change: EditorChange) {
        guard let sid = docServer[doc.id], let c = clients[sid], let url = openURIs[doc.id] else { return }
        let version = doc.lspVersion
        let enc = cachedEncoding[sid] ?? .utf16
        let fullSync = cachedSync[sid] == .full
        if fullSync {
            let text = change.newBuffer.string
            enqueue(sid) { try? await c.didChange(uri: url, version: version, fullText: text) }
            return
        }
        // Edits are applied highest-first, so each change's coordinates are valid in sequence and the
        // line prefixes needed to convert columns are unchanged from the old buffer.
        let old = change.oldBuffer
        let lspChanges = change.changes.map { ch -> TextDocumentContentChange in
            let s = LSPCoordinator.position(ch.start, in: old, encoding: enc)
            let e = LSPCoordinator.position(ch.oldEnd, in: old, encoding: enc)
            return .incremental(LSPRange(start: s, end: e), String(decoding: ch.newText, as: UTF8.self))
        }
        enqueue(sid) { try? await c.didChange(uri: url, version: version, changes: lspChanges) }
    }

    public func documentSaved(_ doc: Document) {
        guard let sid = docServer[doc.id], let c = clients[sid], let url = openURIs[doc.id] else { return }
        let text = doc.editor.buffer.string
        enqueue(sid) { try? await c.didSave(uri: url, text: text) }
    }

    public func documentClosed(_ doc: Document, url: URL? = nil) {
        docs[doc.id] = nil
        guard let sid = docServer[doc.id], let c = clients[sid], let u = url ?? openURIs[doc.id] else { return }
        docServer[doc.id] = nil
        openURIs[doc.id] = nil
        enqueue(sid) { try? await c.didClose(uri: u) }
    }

    @ObservationIgnored private var cachedEncoding: [String: PositionEncoding] = [:]
    @ObservationIgnored private var cachedSync: [String: TextDocumentSyncKind] = [:]

    private func refreshCaps(_ sid: String, _ c: LanguageServerClient) async {
        cachedEncoding[sid] = await c.positionEncoding
        cachedSync[sid] = await c.serverCapabilities.textDocumentSync
    }

    // MARK: Diagnostics

    private func receive(url: URL, diagnostics: [Diagnostic]) {
        let key = url.standardizedFileURL
        allDiagnostics[key] = diagnostics.isEmpty ? nil : diagnostics
        for w in docs.values {
            guard let d = w.doc, d.url?.standardizedFileURL == key else { continue }
            let enc = docServer[d.id].flatMap { cachedEncoding[$0] } ?? .utf16
            let buf = d.editor.buffer
            d.diagnostics = diagnostics.map { diag in
                let lo = LSPCoordinator.offset(diag.range.start, in: buf, encoding: enc)
                var hi = LSPCoordinator.offset(diag.range.end, in: buf, encoding: enc)
                if hi <= lo { hi = min(buf.length, lo + 1) }
                let sev: FienEditorView.DiagnosticSeverity = switch diag.severity {
                case .error?: .error
                case .warning?: .warning
                case .information?: .info
                case .hint?: .hint
                case nil: .error
                }
                return DiagnosticMark(range: lo..<max(lo, hi), severity: sev, message: diag.source.map { "\($0): \(diag.message)" } ?? diag.message)
            }
        }
    }

    public var errorCount: Int { allDiagnostics.values.reduce(0) { $0 + $1.filter { ($0.severity ?? .error) == .error }.count } }
    public var warningCount: Int { allDiagnostics.values.reduce(0) { $0 + $1.filter { $0.severity == .warning }.count } }

    // MARK: Position conversion

    public static func position(_ p: TextPosition, in buffer: TextBuffer, encoding: PositionEncoding) -> Position {
        guard p.line < buffer.lineCount else { return Position(line: p.line, character: 0) }
        let bytes = buffer.lineBytes(p.line)
        return PositionConverter.position(line: p.line, utf8Column: min(p.column, bytes.count), lineText: bytes, encoding: encoding)
    }

    public static func position(ofOffset off: Int, in buffer: TextBuffer, encoding: PositionEncoding) -> Position {
        position(buffer.position(of: max(0, min(off, buffer.length))), in: buffer, encoding: encoding)
    }

    public static func offset(_ p: Position, in buffer: TextBuffer, encoding: PositionEncoding) -> Int {
        guard p.line < buffer.lineCount else { return buffer.length }
        let bytes = buffer.lineBytes(max(0, p.line))
        let col = PositionConverter.utf8Column(of: p, lineText: bytes, encoding: encoding)
        return buffer.lineStart(max(0, p.line)) + min(col, bytes.count)
    }

    // MARK: Requests

    private func ready(_ doc: Document) async -> (LanguageServerClient, URL, PositionEncoding)? {
        guard let sid = docServer[doc.id], let c = clients[sid], let url = openURIs[doc.id] else { return nil }
        if cachedEncoding[sid] == nil { await refreshCaps(sid, c) }
        await chain[sid]?.value   // make sure pending edits reached the server
        return (c, url, cachedEncoding[sid] ?? .utf16)
    }

    public func hasServer(_ doc: Document) -> Bool { docServer[doc.id].flatMap { clients[$0] } != nil }

    public func capabilities(_ doc: Document) async -> ServerCapabilities? {
        guard let sid = docServer[doc.id], let c = clients[sid] else { return nil }
        return await c.serverCapabilities
    }

    public struct CompletionResponse {
        public var items: [CompletionItem]
        public var isIncomplete: Bool
        public var encoding: PositionEncoding
    }

    public func completion(_ doc: Document, at offset: Int, triggerCharacter: String?) async -> CompletionResponse? {
        guard let (c, url, enc) = await ready(doc) else { return nil }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        guard let r = try? await c.completion(uri: url, position: pos, triggerKind: triggerCharacter == nil ? .invoked : .triggerCharacter,
                                              triggerCharacter: triggerCharacter) else { return nil }
        return CompletionResponse(items: r.items, isIncomplete: r.isIncomplete, encoding: enc)
    }

    public func resolve(_ item: CompletionItem, for doc: Document) async -> CompletionItem {
        guard let sid = docServer[doc.id], let c = clients[sid], await c.serverCapabilities.supportsCompletionResolve else { return item }
        return (try? await c.resolveCompletion(item)) ?? item
    }

    public func hover(_ doc: Document, at offset: Int) async -> String? {
        guard let (c, url, enc) = await ready(doc) else { return nil }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        guard let h = try? await c.hover(uri: url, position: pos), !h.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return h.markdown
    }

    public func signatureHelp(_ doc: Document, at offset: Int, triggerCharacter: String?) async -> SignatureHelp? {
        guard let (c, url, enc) = await ready(doc) else { return nil }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        return try? await c.signatureHelp(uri: url, position: pos, triggerCharacter: triggerCharacter)
    }

    public func definition(_ doc: Document, at offset: Int) async -> [Location] {
        guard let (c, url, enc) = await ready(doc) else { return [] }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        return (try? await c.definition(uri: url, position: pos)) ?? []
    }

    public func references(_ doc: Document, at offset: Int) async -> [Location] {
        guard let (c, url, enc) = await ready(doc) else { return [] }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        return (try? await c.references(uri: url, position: pos)) ?? []
    }

    public func rename(_ doc: Document, at offset: Int, to newName: String) async throws -> Bool {
        guard let (c, url, enc) = await ready(doc) else { return false }
        let pos = LSPCoordinator.position(ofOffset: offset, in: doc.editor.buffer, encoding: enc)
        guard let edit = try await c.rename(uri: url, position: pos, newName: newName) else { return false }
        return apply(edit)
    }

    public func format(_ doc: Document) async -> Bool {
        guard let (c, url, enc) = await ready(doc) else { return false }
        let opts = FormattingOptions(tabSize: doc.editor.config.tabSize, insertSpaces: doc.editor.config.insertSpaces)
        guard let edits = try? await c.formatting(uri: url, options: opts), !edits.isEmpty else { return false }
        applyTextEdits(edits, to: doc, encoding: enc)
        return true
    }

    public func codeActions(_ doc: Document, range: Range<Int>) async -> [CodeActionOrCommand] {
        guard let (c, url, enc) = await ready(doc) else { return [] }
        let buf = doc.editor.buffer
        let r = LSPRange(start: LSPCoordinator.position(ofOffset: range.lowerBound, in: buf, encoding: enc),
                         end: LSPCoordinator.position(ofOffset: range.upperBound, in: buf, encoding: enc))
        let diags = (allDiagnostics[url.standardizedFileURL] ?? []).filter { d in
            !(d.range.end < r.start || r.end < d.range.start)
        }
        return (try? await c.codeActions(uri: url, range: r, diagnostics: diags)) ?? []
    }

    public func perform(_ action: CodeActionOrCommand, for doc: Document) async {
        guard let sid = docServer[doc.id], let c = clients[sid] else { return }
        switch action {
        case .command(let cmd):
            _ = try? await c.executeCommand(cmd)
        case .action(var a):
            if a.edit == nil, await c.serverCapabilities.supportsCodeActionResolve, let r = try? await c.resolveCodeAction(a) { a = r }
            if let e = a.edit { _ = apply(e) }
            if let cmd = a.command { _ = try? await c.executeCommand(cmd) }
        }
    }

    public func documentSymbols(_ doc: Document) async -> [Symbol]? {
        guard let (c, url, _) = await ready(doc), await c.serverCapabilities.supportsDocumentSymbols else { return nil }
        return try? await c.documentSymbols(uri: url)
    }

    public func workspaceSymbols(query: String) async -> [Symbol] {
        var out: [Symbol] = []
        for c in clients.values where await c.serverCapabilities.supportsWorkspaceSymbols {
            out += (try? await c.workspaceSymbols(query: query)) ?? []
        }
        return out
    }

    public func encoding(for doc: Document) -> PositionEncoding {
        docServer[doc.id].flatMap { cachedEncoding[$0] } ?? .utf16
    }

    // MARK: Applying edits

    /// Applies LSP text edits to a document as one undoable transaction.
    public func applyTextEdits(_ edits: [FienLSP.TextEdit], to doc: Document, encoding enc: PositionEncoding) {
        let buf = doc.editor.buffer
        let mapped = edits.map { e in
            FienEditor.TextEdit(range: LSPCoordinator.offset(e.range.start, in: buf, encoding: enc)..<max(
                LSPCoordinator.offset(e.range.start, in: buf, encoding: enc), LSPCoordinator.offset(e.range.end, in: buf, encoding: enc)),
                string: e.newText)
        }
        doc.editor.transact(mapped, kind: .external)
    }

    /// Applies a workspace edit, opening files as needed. Returns false if a file could not be edited.
    @discardableResult
    public func apply(_ edit: WorkspaceEdit) -> Bool {
        guard let ws = workspace else { return false }
        var ok = true
        for op in edit.fileOperations {
            switch op {
            case .create(let c):
                if let u = DocumentURI.url(from: c.uri), !FileManager.default.fileExists(atPath: u.path) {
                    ok = FileManager.default.createFile(atPath: u.path, contents: Data()) && ok
                }
            case .rename(let r):
                if let a = DocumentURI.url(from: r.oldUri), let b = DocumentURI.url(from: r.newUri) {
                    do { try FileManager.default.moveItem(at: a, to: b); ws.document(for: a)?.rename(to: b) } catch { ok = false }
                }
            case .delete(let d):
                if let u = DocumentURI.url(from: d.uri) { ok = ((try? FileManager.default.trashItem(at: u, resultingItemURL: nil)) != nil) && ok }
            default: break
            }
        }
        for entry in edit.textEditsByURI {
            guard let url = DocumentURI.url(from: entry.uri) else { ok = false; continue }
            let doc = ws.document(for: url) ?? (try? ws.open(url, activate: false))
            guard let doc else { ok = false; continue }
            applyTextEdits(entry.edits, to: doc, encoding: encoding(for: doc))
        }
        return ok
    }
}
