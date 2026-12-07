import Foundation
import Observation
import FienBuffer
import FienEditor
import FienEditorView
import FienLSP
import FienSettings

/// Connects open documents to language servers: lifecycle, incremental sync, diagnostics and requests.
///
/// Servers are shared app-wide through `LSPCoordinator.pool`: windows on the same root reuse one
/// process per server, each URI is opened on the server once (the first window's document owns
/// sync for it), and a server with no open documents is stopped after `pool.idleGrace`.
@MainActor
@Observable
public final class LSPCoordinator {
    /// App-wide server registry shared by every window's coordinator.
    public static let pool: ServerPool<LanguageServerClient, LSPCoordinator> = makePool()

    private static func makePool() -> ServerPool<LanguageServerClient, LSPCoordinator> {
        ServerPool(idleGrace: .seconds(60), stopClient: stopServer)
    }

    private nonisolated static func stopServer(_ c: LanguageServerClient) async {
        await c.shutdown(timeout: .seconds(3))
    }

    public let manager: ServerManager
    public var rootURL: URL?
    /// All project folders; running servers are told when this changes.
    public var workspaceFolders: [URL] = [] {
        didSet {
            guard workspaceFolders != oldValue else { return }
            for sid in clients.keys { syncWorkspaceFolders(sid) }
        }
    }
    /// Short status for the status bar, keyed by language id ("sourcekit-lsp", "indexing…", "not installed").
    public private(set) var statusByLanguage: [String: String] = [:]
    public private(set) var progressText: String?
    /// Diagnostics for every file a server reported on, for the Problems panel.
    public private(set) var allDiagnostics: [URL: [Diagnostic]] = [:]
    public private(set) var logLines: [String] = []
    /// Totals over `allDiagnostics`, maintained incrementally in `receive` (read several times per render).
    public private(set) var errorCount = 0
    public private(set) var warningCount = 0

    @ObservationIgnored private let settingsStore: SettingsStore
    @ObservationIgnored private var clients: [String: LanguageServerClient] = [:]        // server id → client
    @ObservationIgnored private var keys: [String: ServerPoolKey] = [:]                   // server id → pool key
    @ObservationIgnored private var languageServer: [String: String] = [:]                // language → server id (cache)
    @ObservationIgnored private var appliedPaths: [String: String]?
    @ObservationIgnored private var docServer: [UUID: String] = [:]                      // doc → server id
    @ObservationIgnored private var openURIs: [UUID: URL] = [:]
    @ObservationIgnored private var docs: [UUID: WeakDoc] = [:]
    @ObservationIgnored private var diagnosticCounts: [URL: (errors: Int, warnings: Int)] = [:]
    /// Set by `shutdownAll`; async work that resumes afterwards must not register anything.
    @ObservationIgnored private var isShutDown = false
    /// Recent crash times per server id, to stop auto-restarting a server that keeps crashing.
    @ObservationIgnored private var crashTimes: [String: [ContinuousClock.Instant]] = [:]
    static let maxCrashRestarts = 3
    static let crashWindow: Duration = .seconds(60)
    @ObservationIgnored public weak var workspace: Workspace?

    final class WeakDoc { weak var doc: Document?; init(_ d: Document) { doc = d } }

    public init(settingsStore: SettingsStore, manager: ServerManager = ServerManager()) {
        self.settingsStore = settingsStore
        self.manager = manager
        applyOverrides()
    }

    public func applyOverrides() {
        var paths: [String: String] = [:]
        for (id, o) in settingsStore.settings.lsp { if let p = o.path, !p.isEmpty { paths[id] = (p as NSString).expandingTildeInPath } }
        guard paths != appliedPaths else { return }
        if appliedPaths != nil { languageServer.removeAll() }
        appliedPaths = paths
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
        // Fast path: a known server for this language that is already running (no PATH scan).
        if let sid = languageServer[lang] {
            if settingsStore.settings.lsp[sid]?.enabled == false { statusByLanguage[lang] = "Disabled"; return nil }
            if let c = clients[sid] { return (sid, c) }
        }
        guard let resolved = await manager.resolve(languageId: lang) else {
            statusByLanguage[lang] = "No language server"
            return nil
        }
        let sid = resolved.definition.id
        languageServer[lang] = sid
        if settingsStore.settings.lsp[sid]?.enabled == false { statusByLanguage[lang] = "Disabled"; return nil }
        if let c = clients[sid] { return (sid, c) }
        var server = resolved
        if let args = settingsStore.settings.lsp[sid]?.args { server.arguments = args }
        let key = ServerPoolKey(serverID: sid, root: root)
        let pool = Self.pool
        if pool.existingClient(for: key) == nil { statusByLanguage[lang] = "Starting \(resolved.definition.name)…" }
        let box = WeakSelf(self)
        let folders = workspaceFolders
        let c = await pool.client(for: key, holder: self) {
            let c = LanguageServerClient(server: server, rootURL: root, workspaceFolders: folders)
            let cid = ObjectIdentifier(c)
            // Events fan out to every window sharing this server.
            await c.setHandlers(
                onDiagnostics: { url, diags in Task { @MainActor in pool.publish(diags, for: url.standardizedFileURL, key: key) } },
                onApplyEdit: { [weak c] edit in
                    // Positions in the edit are in this server's negotiated encoding, not whatever
                    // encoding the target documents' own servers use.
                    let enc = await c?.positionEncoding ?? .utf16
                    return await MainActor.run {
                        pool.holders(of: key).first?.apply(edit, encoding: enc) ?? box.value?.apply(edit, encoding: enc) ?? false
                    }
                },
                onLog: { line in Task { @MainActor in for h in pool.holders(of: key) { h.log(line) } } },
                onExit: { status in Task { @MainActor in pool.clientExited(key, client: cid, status: status) } },
                onProgress: { text, done in
                    Task { @MainActor in for h in pool.holders(of: key) { h.progressText = done ? nil : text } }
                })
            do {
                try await c.start()
                return c
            } catch {
                box.value?.log("[\(sid)] failed to start: \(error.localizedDescription)")
                return nil
            }
        }
        if isShutDown {
            // The window shut down while the server was starting: drop our hold on it again.
            await pool.release(holder: self, key: key) { c, uri in try? await c.didClose(uri: uri) }
            return nil
        }
        guard let c else {
            statusByLanguage[lang] = "Can’t start \(resolved.definition.name)"
            return nil
        }
        if let existing = clients[sid] { return (sid, existing) }  // raced with another open
        clients[sid] = c
        keys[sid] = key
        await refreshCaps(sid, c)
        guard clients[sid] === c else { return nil }  // stopped or shut down while querying caps
        statusByLanguage[lang] = resolved.definition.name
        syncWorkspaceFolders(sid)
        return (sid, c)
    }

    final class WeakSelf: @unchecked Sendable { weak var value: LSPCoordinator?; init(_ v: LSPCoordinator) { value = v } }

    /// A shared server sees the union of every sharing window's folders (its root first).
    private func syncWorkspaceFolders(_ sid: String) {
        guard let key = keys[sid], let c = clients[sid] else { return }
        var seen = Set<URL>()
        var folders: [URL] = []
        let others = Self.pool.holders(of: key).filter { $0 !== self }
        for h in [self] + others {
            for f in h.workspaceFolders where seen.insert(f.standardizedFileURL).inserted { folders.append(f) }
        }
        Task { await c.setWorkspaceFolders(folders) }
    }

    /// Forgets a stopped server and returns the documents that were attached to it.
    @discardableResult
    private func detach(_ sid: String) -> [Document] {
        clients[sid] = nil
        keys[sid] = nil
        cachedEncoding[sid] = nil
        cachedSync[sid] = nil
        var detached: [Document] = []
        for (id, s) in docServer where s == sid {
            docServer[id] = nil
            openURIs[id] = nil
            if let d = docs[id]?.doc { detached.append(d) }
        }
        return detached
    }

    private func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 2000 { logLines.removeFirst(500) }
    }

    /// Restarts every server this window uses (shared servers restart for every window) and reopens documents.
    public func restartAll() async {
        let pending = docs.values.compactMap(\.doc).filter { docServer[$0.id] == nil }
        for key in Array(keys.values) { await Self.pool.restart(key) }  // holders reopen their docs on .restarted
        for d in pending { documentOpened(d) }
    }

    /// Releases this window's servers. A server no other window uses stops now (and is awaited).
    public func shutdownAll() async {
        isShutDown = true
        let held = Array(keys.values)
        clients.removeAll()
        keys.removeAll()
        docServer.removeAll()
        openURIs.removeAll()
        for key in held {
            await Self.pool.release(holder: self, key: key) { c, uri in try? await c.didClose(uri: uri) }
        }
    }

    private func enqueue(_ sid: String, _ op: @escaping @Sendable () async -> Void) {
        guard let key = keys[sid] else { return }
        Self.pool.enqueue(key, op)
    }

    private func isOwner(_ doc: Document, _ sid: String, _ url: URL) -> Bool {
        guard let key = keys[sid] else { return false }
        return Self.pool.isOwner(url, doc: doc.id, key: key, holder: self)
    }

    // MARK: Document sync

    public func documentOpened(_ doc: Document) {
        guard !isShutDown else { return }
        // Each open gets a fresh token; a close (or a newer open, e.g. after a rename) replaces or
        // removes it, which tells the pending attach below that it is stale.
        let token = WeakDoc(doc)
        docs[doc.id] = token
        guard eligible(doc), let url = doc.url else { return }
        let lang = doc.language.id
        Task { [weak self, weak doc] in
            guard let self, let doc, let (sid, _) = await self.client(forLanguage: lang), let key = self.keys[sid] else { return }
            // The tab/window may have closed (or the document been renamed/reopened) while the
            // server was starting: registering now would leave the file open on the server forever.
            guard !self.isShutDown, self.docs[doc.id] === token, doc.url == url else { return }
            guard self.openURIs[doc.id] == nil else { return }
            self.docServer[doc.id] = sid
            self.openURIs[doc.id] = url
            let text = doc.editor.buffer.string
            let version = doc.lspVersion
            let owner = Self.pool.open(url, doc: doc.id, key: key, holder: self) { c in
                try? await c.didOpen(uri: url, languageId: lang, version: version, text: text)
            }
            // Another window already has this file open on the shared server: show its diagnostics.
            if !owner, let diags = Self.pool.cachedPayload(for: url.standardizedFileURL, key: key) {
                self.receive(url: url, diagnostics: diags)
            }
        }
    }

    public func documentChanged(_ doc: Document, change: EditorChange) {
        guard let sid = docServer[doc.id], let c = clients[sid], let url = openURIs[doc.id], isOwner(doc, sid, url) else { return }
        let version = doc.lspVersion
        let enc = cachedEncoding[sid] ?? .utf16
        // A buffer reset (reload, Reopen with Encoding, hot-exit restore) reports one whole-buffer
        // change without the new bytes (`newText` empty, `newLength` > 0): an incremental change built
        // from it would tell the server the file is now empty. Send the whole document instead.
        let textMissing = change.changes.contains { $0.newText.count != $0.newLength }
        let fullSync = cachedSync[sid] == .full || textMissing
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
        guard let sid = docServer[doc.id], let c = clients[sid], let url = openURIs[doc.id], isOwner(doc, sid, url) else { return }
        let text = doc.editor.buffer.string
        enqueue(sid) { try? await c.didSave(uri: url, text: text) }
    }

    public func documentClosed(_ doc: Document, url: URL? = nil) {
        docs[doc.id] = nil
        guard let sid = docServer[doc.id], let key = keys[sid], let opened = openURIs[doc.id] else { return }
        let u = url ?? opened
        docServer[doc.id] = nil
        openURIs[doc.id] = nil
        // Bookkeeping is by the URI the server was told about; didClose uses the caller's URL as before.
        Self.pool.close(opened, doc: doc.id, key: key, holder: self) { c in try? await c.didClose(uri: u) }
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
        updateCounts(key, diagnostics)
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

    private func updateCounts(_ url: URL, _ diagnostics: [Diagnostic]) {
        var e = 0, w = 0
        for d in diagnostics {
            switch d.severity ?? .error {
            case .error: e += 1
            case .warning: w += 1
            default: break
            }
        }
        let old = diagnosticCounts[url] ?? (0, 0)
        diagnosticCounts[url] = (e == 0 && w == 0) ? nil : (e, w)
        if old.errors != e { errorCount += e - old.errors }
        if old.warnings != w { warningCount += w - old.warnings }
    }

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
        if let key = keys[sid] { await Self.pool.drain(key) }   // make sure pending edits reached the server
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
        return apply(edit, encoding: enc)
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
            if let e = a.edit {
                let enc = await c.positionEncoding
                _ = apply(e, encoding: enc)
            }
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
    ///
    /// Operations run strictly in order (`documentChanges` may interleave creates, renames, deletes
    /// and text edits that depend on each other). `encoding` is the position encoding negotiated with
    /// the server that produced the edit; nil falls back to each target document's own server.
    @discardableResult
    public func apply(_ edit: WorkspaceEdit, encoding: PositionEncoding? = nil) -> Bool {
        guard let ws = workspace else { return false }
        var ok = true
        for op in edit.operations {
            switch op {
            case .create(let c):
                guard let u = DocumentURI.url(from: c.uri) else { ok = false; continue }
                if !FileManager.default.fileExists(atPath: u.path) {
                    ok = FileManager.default.createFile(atPath: u.path, contents: Data()) && ok
                }
            case .rename(let r):
                guard let a = DocumentURI.url(from: r.oldUri), let b = DocumentURI.url(from: r.newUri) else { ok = false; continue }
                do { try FileManager.default.moveItem(at: a, to: b); ws.document(for: a)?.rename(to: b) } catch { ok = false }
            case .delete(let d):
                guard let u = DocumentURI.url(from: d.uri) else { ok = false; continue }
                ok = ((try? FileManager.default.trashItem(at: u, resultingItemURL: nil)) != nil) && ok
            case .edit(let e):
                guard let url = DocumentURI.url(from: e.textDocument.uri) else { ok = false; continue }
                let doc = ws.document(for: url) ?? (try? ws.open(url, activate: false))
                guard let doc else { ok = false; continue }
                applyTextEdits(e.edits, to: doc, encoding: encoding ?? self.encoding(for: doc))
            }
        }
        return ok
    }
}

// MARK: - Shared server pool events

extension LSPCoordinator: ServerPoolHolder {
    public typealias Payload = [Diagnostic]

    public func serverPool(_ key: ServerPoolKey, didStop reason: ServerPoolStopReason) {
        let sid = key.serverID
        guard keys[sid] == key else { return }
        let detached = detach(sid)
        switch reason {
        case .exited(let status):
            log("[\(sid)] exited with status \(status)")
            handleCrash(sid, detached: detached)
        case .idle:
            log("[\(sid)] stopped (no open documents)")
            for (lang, s) in languageServer where s == sid && statusByLanguage[lang] != nil { statusByLanguage[lang] = "Stopped" }
        case .restarted:
            for d in detached { documentOpened(d) }
        }
    }

    /// A server exited unexpectedly: only its languages change status, and its documents are
    /// reattached (which starts a fresh server and re-sends didOpen), unless it keeps crashing.
    private func handleCrash(_ sid: String, detached: [Document]) {
        let now = ContinuousClock.now
        var recent = (crashTimes[sid] ?? []).filter { now - $0 < Self.crashWindow }
        recent.append(now)
        crashTimes[sid] = recent
        let restart = !isShutDown && !detached.isEmpty && recent.count <= Self.maxCrashRestarts
        let reopenLangs = restart ? Set(detached.map(\.language.id)) : []
        for (lang, s) in languageServer where s == sid && statusByLanguage[lang] != nil {
            statusByLanguage[lang] = reopenLangs.contains(lang) ? "Restarting…" : "Stopped"
        }
        guard restart else {
            if !detached.isEmpty { log("[\(sid)] crashed \(recent.count) times in \(Self.crashWindow); not restarting") }
            return
        }
        for lang in reopenLangs where statusByLanguage[lang] == nil { statusByLanguage[lang] = "Restarting…" }
        log("[\(sid)] restarting (attempt \(recent.count))")
        let delay = Duration.milliseconds(250 * recent.count)
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !self.isShutDown else { return }
            for d in detached where self.docs[d.id]?.doc === d && self.docServer[d.id] == nil {
                self.documentOpened(d)
            }
        }
    }

    public func serverPool(_ key: ServerPoolKey, didTransfer uri: URL, to docID: UUID) {
        let sid = key.serverID
        guard keys[sid] == key, let c = clients[sid], let doc = docs[docID]?.doc, let url = openURIs[docID] else { return }
        // This window's copy now owns sync for the file: (re)open it with this buffer's contents.
        let text = doc.editor.buffer.string
        let version = doc.lspVersion
        let lang = doc.language.id
        enqueue(sid) { try? await c.didOpen(uri: url, languageId: lang, version: version, text: text) }
    }

    public func serverPool(_ key: ServerPoolKey, didPublish payload: [Diagnostic], for uri: URL) {
        receive(url: uri, diagnostics: payload)
    }
}
