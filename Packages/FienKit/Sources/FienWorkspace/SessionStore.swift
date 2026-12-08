import Foundation
import FienBuffer
import FienEditor
import FienSettings

/// Serializable window/session state for hot exit and session restore.
public struct SessionState: Codable, Sendable {
    public struct Tab: Codable, Sendable {
        public var documentID: UUID
        public var path: String?
        public var untitledName: String?
        /// Unsaved content backed up in the hot-exit directory under `documentID`.
        public var hasBackup: Bool
        public var selectionAnchor: Int
        public var selectionHead: Int
        public var topLine: Int
        public var languageID: String?
        /// The tab's folds when they differ from what `fold_on_open` would produce (absent in older sessions).
        public var folds: RememberedFolds?
        /// Pinned in its group (absent in older sessions and for unpinned tabs).
        public var pinned: Bool?
    }
    public struct Group: Codable, Sendable {
        public var tabs: [Tab]
        public var selectedIndex: Int?
    }
    public struct Window: Codable, Sendable {
        public var id: UUID
        public var rootPath: String?
        public var groups: [Group]
        public var activeGroup: Int
        public var splitAxis: SplitAxis
        /// How the groups are split (absent in older sessions: all along `splitAxis`).
        public var layout: SavedSplitNode?
        public var frame: String?
        public var sidebarVisible: Bool?
        public var panelVisible: Bool?
        /// Project folders after the primary `rootPath` (absent in older sessions).
        public var extraRootPaths: [String]?
        /// Project folders collapsed under their sidebar header (absent in older sessions).
        public var collapsedFolders: [String]?
        /// Folds of files closed in this window (absent in older sessions).
        public var foldMemory: [String: RememberedFolds]?
        /// `foldMemory` paths, least recently closed first (absent in older sessions).
        public var foldMemoryOrder: [String]?
    }
    public var version = 1
    public var windows: [Window] = []
    public var recentFolders: [String] = []
    public var recentFiles: [String] = []
    public init() {}
}

/// Persists sessions and dirty buffers to `~/Library/Application Support/Fien/HotExit`.
@MainActor
public final class SessionStore {
    public let directory: URL
    private var sessionFile: URL { directory.appendingPathComponent("session.json") }
    private var backups: URL { directory.appendingPathComponent("buffers", isDirectory: true) }
    private var pending: Task<Void, Never>?
    /// Last written content hash per document, to avoid rewriting unchanged backups.
    private var writtenRevisions: [UUID: Int] = [:]

    public init(directory: URL = FienPaths.supportDirectory.appendingPathComponent("HotExit", isDirectory: true)) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
    }

    public func load() -> SessionState? {
        guard let data = try? Data(contentsOf: sessionFile) else { return nil }
        return try? JSONDecoder().decode(SessionState.self, from: data)
    }

    public func backupText(for id: UUID) -> String? {
        let url = backups.appendingPathComponent(id.uuidString)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Debounced save (about one second after the last change).
    public func scheduleSave(_ make: @escaping @MainActor () -> (SessionState, [Document])) {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            let (state, docs) = make()
            self.save(state, documents: docs)
        }
    }

    /// Writes one backup file (replaceable in tests to simulate a full disk).
    var writeBackup: (Data, URL) throws -> Void = { data, url in try data.write(to: url, options: .atomic) }

    /// Writes the session and backups for dirty documents; removes stale backups.
    public func save(_ state: SessionState, documents: [Document], hotExit: Bool = true) {
        pending?.cancel()
        let fm = FileManager.default
        var keep = Set<String>()
        var failed = Set<UUID>()
        if hotExit {
            for d in documents where d.isDirty && !d.isMapped {
                if writtenRevisions[d.id] == d.revision { keep.insert(d.id.uuidString); continue }
                let url = backups.appendingPathComponent(d.id.uuidString)
                var data = Data()
                d.editor.buffer.forEachChunk(in: 0..<d.editor.buffer.length) { data.append(contentsOf: $0); return true }
                do {
                    try writeBackup(data, url)
                    writtenRevisions[d.id] = d.revision
                    keep.insert(d.id.uuidString)
                } catch {
                    // The older backup on disk no longer matches the buffer: restoring it next
                    // launch would replace the file's text with stale edits. Drop it (below),
                    // and don't claim a backup in the session.
                    writtenRevisions[d.id] = nil
                    failed.insert(d.id)
                }
            }
        }
        if let items = try? fm.contentsOfDirectory(atPath: backups.path) {
            for name in items where !keep.contains(name) {
                try? fm.removeItem(at: backups.appendingPathComponent(name))
                if let id = UUID(uuidString: name) { writtenRevisions[id] = nil }
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let saved = failed.isEmpty ? state : Self.clearingBackups(failed, in: state)
        if let data = try? enc.encode(saved) { try? data.write(to: sessionFile, options: .atomic) }
    }

    /// `state` with `hasBackup` turned off for the tabs of `ids`.
    static func clearingBackups(_ ids: Set<UUID>, in state: SessionState) -> SessionState {
        var s = state
        for w in s.windows.indices {
            for g in s.windows[w].groups.indices {
                for t in s.windows[w].groups[g].tabs.indices where ids.contains(s.windows[w].groups[g].tabs[t].documentID) {
                    s.windows[w].groups[g].tabs[t].hasBackup = false
                }
            }
        }
        return s
    }

    /// Dirty documents whose unsaved text has no up-to-date backup: memory-mapped (large) files,
    /// which are never backed up, and documents whose backup couldn't be written. Quitting with
    /// hot exit must still ask about these, or their edits are lost.
    public func documentsWithoutBackup(_ documents: [Document]) -> [Document] {
        documents.filter { $0.isDirty && ($0.isMapped || writtenRevisions[$0.id] != $0.revision) }
    }

    /// Captures a workspace's state.
    public static func capture(_ ws: Workspace, hotExit: Bool, frame: String?, sidebarVisible: Bool, panelVisible: Bool) -> SessionState.Window {
        let groups = ws.groups.map { g -> SessionState.Group in
            let tabs = g.tabs.compactMap { d -> SessionState.Tab? in
                let dirty = hotExit && d.isDirty && !d.isMapped
                if d.url == nil && !dirty { return nil }   // empty untitled tabs are dropped
                let sel = d.editor.selections.primary
                return SessionState.Tab(documentID: d.id, path: d.url?.path, untitledName: d.url == nil ? d.untitledName : nil,
                                        hasBackup: dirty, selectionAnchor: sel.anchor, selectionHead: sel.head,
                                        topLine: d.topLine, languageID: d.language.id, folds: ws.foldsToRemember(d),
                                        pinned: g.isPinned(d) ? true : nil)
            }
            let sel = g.selected.flatMap { s in tabs.firstIndex { $0.documentID == s.id } }
            return SessionState.Group(tabs: tabs, selectedIndex: sel)
        }
        return SessionState.Window(id: ws.id, rootPath: ws.rootURL?.path, groups: groups, activeGroup: ws.activeGroupIndex,
                                   splitAxis: ws.splitAxis, layout: SavedSplitNode(ws.layout, ids: ws.groups.map(\.id)), frame: frame, sidebarVisible: sidebarVisible, panelVisible: panelVisible,
                                   extraRootPaths: ws.folders.count > 1 ? ws.folders.dropFirst().map(\.url.path) : nil,
                                   collapsedFolders: ws.collapsedFolderPaths.isEmpty ? nil : ws.collapsedFolderPaths,
                                   foldMemory: ws.foldMemory.isEmpty ? nil : ws.foldMemory,
                                   foldMemoryOrder: ws.foldMemory.isEmpty ? nil : ws.foldMemoryOrder)
    }

    /// Rebuilds a workspace from saved state. Missing files are skipped unless they have a backup.
    public func restore(_ w: SessionState.Window, settingsStore: SettingsStore) -> Workspace {
        let root = w.rootPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let rootExists = root.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let ws = Workspace(id: w.id, rootURL: rootExists ? root : nil, settingsStore: settingsStore)
        for p in w.extraRootPaths ?? [] where FileManager.default.fileExists(atPath: p) {
            ws.addFolder(URL(fileURLWithPath: p, isDirectory: true))
        }
        ws.restoreCollapsedFolders(w.collapsedFolders ?? [])
        ws.groups = []
        ws.splitAxis = w.splitAxis
        ws.restoreFoldMemory(w.foldMemory ?? [:], order: w.foldMemoryOrder)
        for (gi, g) in w.groups.enumerated() {
            ws.groups.append(EditorGroup())
            for (ti, t) in g.tabs.enumerated() {
                if let existing = ws.allDocuments.first(where: { $0.id == t.documentID }) {
                    ws.groups[gi].tabs.append(existing)
                    if t.pinned == true { ws.groups[gi].setPinned(existing, true) }
                    if g.selectedIndex == ti { ws.groups[gi].select(existing) }
                    continue
                }
                let backup = t.hasBackup ? backupText(for: t.documentID) : nil
                var doc: Document?
                if let p = t.path {
                    let url = URL(fileURLWithPath: p)
                    if FileManager.default.fileExists(atPath: p),
                       let loaded = try? TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: Int(settingsStore.settings.largeFileThresholdMB * 1_048_576))) {
                        doc = Document(id: t.documentID, url: url, loaded: loaded, settings: settingsStore.settings)
                    } else if backup != nil {
                        let loaded = LoadedText(buffer: TextBuffer(), encoding: .utf8, lineEnding: .lf, isMapped: false, fileSize: 0, looksBinary: false)
                        doc = Document(id: t.documentID, url: url, loaded: loaded, settings: settingsStore.settings)
                    }
                } else if backup != nil {
                    let loaded = LoadedText(buffer: TextBuffer(), encoding: .utf8, lineEnding: .lf, isMapped: false, fileSize: 0, looksBinary: false)
                    doc = Document(id: t.documentID, url: nil, untitledName: t.untitledName ?? "Untitled", loaded: loaded, settings: settingsStore.settings)
                }
                guard let doc else { continue }
                if let b = backup { doc.restoreContent(b) }
                if let lid = t.languageID, lid != doc.language.id, let lang = LanguageRegistry.language(id: lid) {
                    doc.setLanguage(lang, settings: settingsStore.settings)
                }
                let len = doc.editor.buffer.length
                doc.editor.setSelection(Selection(anchor: min(t.selectionAnchor, len), head: min(t.selectionHead, len)))
                doc.topLine = t.topLine
                if let f = t.folds, f.lineCount == doc.editor.buffer.lineCount, doc.kind == .text, !doc.isMapped {
                    ws.restoreRememberedFolds(doc, f)
                } else {
                    ws.applyInitialFolds(doc)
                }
                ws.adopt(doc, inGroup: gi, select: g.selectedIndex == ti)
                if t.pinned == true { ws.groups[gi].setPinned(doc, true) }
            }
        }
        if let saved = w.layout { ws.storedLayout = saved.node(ids: ws.groups.map(\.id)) }
        ws.groups.removeAll { $0.tabs.isEmpty }
        if ws.groups.isEmpty { ws.groups = [EditorGroup()] }
        ws.activeGroupIndex = max(0, min(w.activeGroup, ws.groups.count - 1))
        return ws
    }
}
