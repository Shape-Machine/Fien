import AppKit
import Foundation
import Observation
import FienBuffer
import FienEditor
import FienEditorView
import FienSearch
import FienSettings
import FienSyntax

/// A pane holding tabs. Groups sit side by side in the workspace window.
@MainActor
@Observable
public final class EditorGroup: Identifiable {
    public let id = UUID()
    public var tabs: [Document] = []
    public var selectedID: UUID?
    /// Tabs in most-recently-used order (for Ctrl+Tab and closing).
    @ObservationIgnored var mru: [UUID] = []

    public init() {}

    public var selected: Document? {
        guard let id = selectedID else { return tabs.first }
        return tabs.first { $0.id == id }
    }

    public func select(_ doc: Document) {
        selectedID = doc.id
        mru.removeAll { $0 == doc.id }
        mru.append(doc.id)
    }

    // MARK: Pinning

    /// Pinned tabs. They sit at the front of `tabs`, and the app won't close them.
    public internal(set) var pinnedIDs: Set<UUID> = []

    public func isPinned(_ doc: Document) -> Bool { pinnedIDs.contains(doc.id) }

    /// How many tabs are pinned; they are `tabs[..<pinnedCount]`.
    public var pinnedCount: Int { tabs.lazy.filter { self.pinnedIDs.contains($0.id) }.count }

    /// Pins or unpins a tab. A pinned tab moves to the end of the pinned tabs; an unpinned one to
    /// the start of the others.
    public func setPinned(_ doc: Document, _ pinned: Bool) {
        guard let i = tabs.firstIndex(where: { $0.id == doc.id }), isPinned(doc) != pinned else { return }
        tabs.remove(at: i)
        if pinned { pinnedIDs.insert(doc.id) } else { pinnedIDs.remove(doc.id) }
        tabs.insert(doc, at: pinnedCount)
    }

    /// Where a tab can go when asked for `index`: pinned tabs stay among the pinned, others after them.
    func allowedIndex(_ index: Int, pinned: Bool) -> Int {
        let pc = pinnedCount
        return pinned ? min(max(index, 0), pc) : min(max(index, pc), tabs.count)
    }

    func remove(_ doc: Document) {
        guard let i = tabs.firstIndex(where: { $0.id == doc.id }) else { return }
        tabs.remove(at: i)
        pinnedIDs.remove(doc.id)
        mru.removeAll { $0 == doc.id }
        if selectedID == doc.id {
            if let last = mru.last { selectedID = last } else if !tabs.isEmpty { selectedID = tabs[min(i, tabs.count - 1)].id } else { selectedID = nil }
        }
    }
}

public enum SplitAxis: String, Codable, Sendable { case horizontal, vertical }

/// Pending reveal for an editor view (consumed by the view layer).
public struct RevealRequest: Equatable {
    public var documentID: UUID
    public var range: Range<Int>
    public var serial: Int
}

/// One top-level folder of a project, with its own file tree and git status.
@MainActor
@Observable
public final class ProjectFolder: Identifiable {
    public let id = UUID()
    public let url: URL
    public let tree: FileTree
    public let git: GitCoordinator
    /// The folder's tree is hidden under its sidebar header (only when the project has several
    /// folders; see `Workspace.showsTree(of:)`).
    public var isCollapsed = false

    init(url: URL, tree: FileTree, git: GitCoordinator) {
        self.url = url
        self.tree = tree
        self.git = git
    }

    public var name: String { url.lastPathComponent }

    func contains(_ fileURL: URL) -> Bool {
        let p = fileURL.standardizedFileURL.path
        return p == url.path || p.hasPrefix(url.path.hasSuffix("/") ? url.path : url.path + "/")
    }
}

/// One window's state: project folders, editor groups, panels, and the services attached to them.
@MainActor
@Observable
public final class Workspace: Identifiable {
    public let id: UUID
    /// Top-level project folders, in sidebar order. The first is the primary folder (title, terminal cwd, LSP root).
    public private(set) var folders: [ProjectFolder] = []
    /// The primary project folder.
    public var rootURL: URL? { folders.first?.url }
    /// The primary folder's file tree.
    public var fileTree: FileTree? { folders.first?.tree }
    public var folderURLs: [URL] { folders.map(\.url) }
    public var groups: [EditorGroup] = [EditorGroup()]
    public var activeGroupIndex = 0
    /// Direction for groups added without an explicit split (moving a tab to a new group).
    public var splitAxis: SplitAxis = .horizontal
    /// The split tree as last set; `layout` reconciles it with `groups`.
    var storedLayout: SplitNode?
    /// How `groups` are arranged on screen. Always contains exactly the groups in `groups`.
    public var layout: SplitNode {
        let ids = groups.map(\.id)
        return (storedLayout ?? .split(splitAxis, ids.map { .group($0) })).reconciled(with: ids, axis: splitAxis)
    }
    public let settingsStore: SettingsStore
    /// Relative paths of project files, for Go to file.
    public private(set) var fileIndex: [WalkedFile] = []
    public private(set) var isIndexing = false
    public var revealRequest: RevealRequest?
    public var statusMessage: String?
    @ObservationIgnored private var untitledCounter = 0
    /// Folds of closed files, by standardized path (see `FoldMemory.swift`). Saved with the session.
    @ObservationIgnored public var foldMemory: [String: RememberedFolds] = [:]
    @ObservationIgnored var foldMemoryOrder: [String] = []
    @ObservationIgnored private var revealSerial = 0
    @ObservationIgnored private var indexTask: Task<Void, Never>?
    @ObservationIgnored private var externalCheckPending = false
    @ObservationIgnored private var externalCheckAll = false
    @ObservationIgnored private var externalCheckPaths: Set<String> = []

    public let lsp: LSPCoordinator
    public let git: GitCoordinator
    /// Called when a document becomes dirty/clean or content changes (hot exit scheduling).
    @ObservationIgnored public var onContentChanged: (() -> Void)?
    /// Asks the UI what to do about a file changed on disk while dirty. Return true to reload.
    @ObservationIgnored public var confirmReloadDirty: ((Document) -> Bool)?

    public init(id: UUID = UUID(), rootURL: URL?, settingsStore: SettingsStore) {
        self.id = id
        self.settingsStore = settingsStore
        self.lsp = LSPCoordinator(settingsStore: settingsStore)
        self.git = GitCoordinator()
        lsp.workspace = self
        if let rootURL { setRoot(rootURL) }
    }

    public var settings: Settings { settingsStore.settings }

    /// "Fien" for one folder, "Fien +2" when more folders are added.
    public var projectName: String? {
        guard let first = folders.first else { return nil }
        return folders.count > 1 ? "\(first.name) +\(folders.count - 1)" : first.name
    }

    public var title: String {
        if let n = projectName { return n }
        return activeDocument?.displayName ?? "Fien"
    }

    // MARK: Project root

    /// Replaces all project folders with `url`.
    public func setRoot(_ url: URL) {
        folders = []
        addFolder(url)
    }

    /// Adds a top-level folder to the project. Returns false if it is already part of the project.
    @discardableResult
    public func addFolder(_ url: URL) -> Bool {
        let r = url.standardizedFileURL
        guard !folders.contains(where: { $0.url.path == r.path }) else { return false }
        let tree = FileTree(rootURL: r, excludePatterns: settings.fileExcludePatterns)
        // The primary folder shares the workspace git coordinator (which also drives document gutters).
        let g = folders.isEmpty ? git : GitCoordinator()
        tree.setIndexFilter(excludePatterns: settings.fileExcludePatterns + settings.searchExcludePatterns,
                            respectGitignore: settings.respectGitignore)
        tree.onFilesChanged = { [weak self, weak g] changes in self?.filesChanged(changes, root: r, git: g) }
        if g !== git {
            // Document gutters live in the workspace coordinator: tell it when this folder's HEAD moves.
            g.onHeadMoved = { [weak self] repoRoot in self?.git.repositoryHeadMoved(root: repoRoot) }
        }
        folders.append(ProjectFolder(url: r, tree: tree, git: g))
        g.attach(root: r, tree: tree)
        syncLSPFolders()
        rebuildFileIndex()
        return true
    }

    /// Removes a top-level folder. Removing the primary folder promotes the next one.
    public func removeFolder(_ folder: ProjectFolder) {
        guard let i = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders.remove(at: i)
        if i == 0, let next = folders.first {
            // Re-create the new primary so it shares the workspace git coordinator.
            folders.removeFirst()
            let url = next.url
            let rest = folders
            folders = []
            addFolder(url)
            folders.first?.isCollapsed = next.isCollapsed
            folders.append(contentsOf: rest)
        }
        syncLSPFolders()
        rebuildFileIndex()
    }

    /// Folder headers can collapse only when there is more than one folder: collapsing the only
    /// folder would leave an empty sidebar.
    public var foldersAreCollapsible: Bool { folders.count > 1 }

    /// Whether the sidebar shows `folder`'s tree under its header.
    public func showsTree(of folder: ProjectFolder) -> Bool {
        !(foldersAreCollapsible && folder.isCollapsed)
    }

    /// Collapses or expands a folder's tree under its header (no-op with a single folder).
    public func setFolder(_ folder: ProjectFolder, collapsed: Bool) {
        guard foldersAreCollapsible || !collapsed else { return }
        folder.isCollapsed = collapsed
    }

    /// Paths of collapsed folders (saved with the session).
    public var collapsedFolderPaths: [String] { folders.filter(\.isCollapsed).map(\.url.path) }

    public func restoreCollapsedFolders(_ paths: [String]) {
        let set = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        for f in folders { f.isCollapsed = set.contains(f.url.standardizedFileURL.path) }
    }

    /// The project folder that contains `url`, if any (the most specific one when folders nest).
    public func folder(containing url: URL) -> ProjectFolder? {
        folders.filter { $0.contains(url) }.max { $0.url.path.count < $1.url.path.count }
    }

    /// Path shown for `url` in lists: relative to its project folder, prefixed with the folder name
    /// when the project has more than one folder.
    public func displayPath(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        guard let f = folder(containing: url) else { return (path as NSString).abbreviatingWithTildeInPath }
        let rel = path == f.url.path ? "" : String(path.dropFirst(f.url.path.count).drop { $0 == "/" })
        return folders.count > 1 ? (rel.isEmpty ? f.name : f.name + "/" + rel) : rel
    }

    private func syncLSPFolders() {
        lsp.rootURL = rootURL
        lsp.workspaceFolders = folderURLs
    }

    public func rebuildFileIndex() {
        let roots = folders.map { ($0.url, $0.name) }
        guard !roots.isEmpty else { fileIndex = []; isIndexing = false; return }
        indexTask?.cancel()
        isIndexing = true
        let excludes = settings.fileExcludePatterns + settings.searchExcludePatterns
        let gitignore = settings.respectGitignore
        let prefixNames = roots.count > 1
        indexTask = Task { [weak self] in
            let files = await Task.detached(priority: .utility) { () -> [WalkedFile] in
                var out: [WalkedFile] = []
                var seen = Set<String>()   // a folder nested inside another is listed once
                for (root, name) in roots {
                    let walked = FileWalker(root: root, excludeGlobs: excludes, respectGitignore: gitignore, includeHidden: true).walk()
                    for f in walked where seen.insert(f.url.standardizedFileURL.path).inserted {
                        out.append(prefixNames ? WalkedFile(url: f.url, relativePath: name + "/" + f.relativePath) : f)
                    }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            self?.fileIndex = files
            self?.isIndexing = false
        }
    }

    private func filesChanged(_ changes: FileEventChanges, root: URL, git g: GitCoordinator?) {
        let base = root.standardizedFileURL.path
        let absChanged = Set(changes.changedFiles.map { base + "/" + $0 })
        if changes.fullRescan || changes.ignoreRulesChanged {
            scheduleIndexRebuild()
        } else if !changes.indexPaths.isEmpty {
            scheduleIndexUpdate(root: root, paths: changes.indexPaths)
        }
        if changes.gitRelevant || changes.fullRescan { g?.scheduleRefresh(changedFiles: absChanged) }
        if changes.fullRescan {
            checkExternalChanges()
        } else if !absChanged.isEmpty {
            checkExternalChanges(paths: absChanged)
        }
    }

    @ObservationIgnored private var indexDebounce: Task<Void, Never>?
    @ObservationIgnored private var pendingIndexPaths: [URL: Set<String>] = [:]
    @ObservationIgnored private var pendingFullIndex = false

    private func scheduleIndexRebuild() {
        pendingFullIndex = true
        scheduleIndexFlush(after: .seconds(1))
    }

    /// Queues root-relative paths whose existence changed for an incremental index update.
    private func scheduleIndexUpdate(root: URL, paths: Set<String>) {
        pendingIndexPaths[root.standardizedFileURL, default: []].formUnion(paths)
        scheduleIndexFlush(after: .milliseconds(300))
    }

    private func scheduleIndexFlush(after delay: Duration) {
        indexDebounce?.cancel()
        indexDebounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flushIndexChanges()
        }
    }

    private func flushIndexChanges() {
        let pending = pendingIndexPaths
        let full = pendingFullIndex
        pendingIndexPaths = [:]
        pendingFullIndex = false
        // Nested folders share files (deduplicated by the full walk); keep that path simple.
        let urls = folders.map(\.url.path)
        let nested = urls.contains { a in urls.contains { b in a != b && a.hasPrefix(b.hasSuffix("/") ? b : b + "/") } }
        if full || nested || isIndexing {
            if full || nested || !pending.isEmpty { rebuildFileIndex() }
            return
        }
        guard !pending.isEmpty else { return }
        let excludes = settings.fileExcludePatterns + settings.searchExcludePatterns
        let gitignore = settings.respectGitignore
        let prefixNames = folders.count > 1
        let updaters: [(FileIndexUpdater, Set<String>)] = pending.compactMap { root, paths in
            guard let f = folders.first(where: { $0.url.path == root.path }) else { return nil }
            return (FileIndexUpdater(root: f.url, displayPrefix: prefixNames ? f.name + "/" : "",
                                     excludePatterns: excludes, respectGitignore: gitignore), paths)
        }
        let previous = indexTask
        indexTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            let base = self.fileIndex
            let result = await Task.detached(priority: .utility) { () -> [WalkedFile]? in
                var index = base
                for (u, paths) in updaters {
                    guard let next = u.apply(paths, to: index) else { return nil }
                    index = next
                }
                return index
            }.value
            guard !Task.isCancelled else { return }
            if let result {
                if result != self.fileIndex { self.fileIndex = result }
            } else {
                self.rebuildFileIndex()
            }
        }
    }

    /// Waits for pending index work (for tests).
    func waitForIndex() async {
        while true {
            if let d = indexDebounce { await d.value }
            let t = indexTask
            await t?.value
            if indexTask == t { return }
        }
    }

    // MARK: Documents

    public var allDocuments: [Document] {
        var seen = Set<UUID>()
        var out: [Document] = []
        for g in groups { for d in g.tabs where seen.insert(d.id).inserted { out.append(d) } }
        return out
    }

    public var activeGroup: EditorGroup {
        groups[max(0, min(activeGroupIndex, groups.count - 1))]
    }

    public var activeDocument: Document? { activeGroup.selected }

    public var dirtyDocuments: [Document] { allDocuments.filter(\.isDirty) }

    public func document(for url: URL) -> Document? {
        let p = url.standardizedFileURL.path
        return allDocuments.first { $0.url?.standardizedFileURL.path == p }
    }

    /// Opens (or focuses) a file; optionally jumps to a 1-based line/column.
    @discardableResult
    public func open(_ url: URL, line: Int? = nil, column: Int? = nil, inGroup index: Int? = nil, activate: Bool = true) throws -> Document {
        let gi = index ?? activeGroupIndex
        let group = groups[max(0, min(gi, groups.count - 1))]
        let doc: Document
        if let existing = group.tabs.first(where: { $0.url?.standardizedFileURL.path == url.standardizedFileURL.path }) {
            doc = existing
        } else if let other = document(for: url) {
            doc = other
            group.tabs.append(doc)
        } else {
            doc = try Document.open(url: url, settings: settings)
            attach(doc)
            applyInitialFolds(doc)
            // Replace a pristine untitled tab, like most editors. Add the file first: closing the
            // group's only tab would remove the group itself (and the file would land nowhere).
            let pristine = group.tabs.count == 1 ? group.tabs.first.flatMap { $0.url == nil && !$0.isDirty && $0.editor.buffer.length == 0 && !group.isPinned($0) ? $0 : nil } : nil
            let insertAt = group.selected.flatMap { s in group.tabs.firstIndex { $0.id == s.id } }.map { $0 + 1 } ?? group.tabs.count
            group.tabs.insert(doc, at: group.allowedIndex(insertAt, pinned: false))
            if let pristine { close(pristine, in: group, force: true) }
        }
        group.select(doc)
        if activate, let gi2 = groups.firstIndex(where: { $0.id == group.id }) { activeGroupIndex = gi2 }
        if let line {
            let l = max(0, min(line - 1, doc.editor.buffer.lineCount - 1))
            let lineBytes = doc.editor.buffer.lineBytes(l)
            let col = column.map { TextUnicode.byteOffset(ofUTF16: max(0, $0 - 1), in: lineBytes) } ?? 0
            let off = doc.editor.buffer.lineStart(l) + min(col, lineBytes.count)
            doc.editor.setSelection(Selection(caret: off))
            doc.editor.revealCarets()   // never leave the target line inside a fold
            reveal(doc, range: off..<off)
        }
        return doc
    }

    public func newUntitled(text: String = "", inGroup index: Int? = nil) -> Document {
        untitledCounter += 1
        let name = untitledCounter == 1 ? "Untitled" : "Untitled \(untitledCounter)"
        let doc = Document.untitled(name: name, settings: settings, text: text)
        attach(doc)
        let group = groups[max(0, min(index ?? activeGroupIndex, groups.count - 1))]
        group.tabs.append(doc)
        group.select(doc)
        return doc
    }

    /// Shows the Settings page as a tab in the active group (reusing an open one).
    @discardableResult
    public func openSettingsTab() -> Document {
        for g in groups {
            if let d = g.tabs.first(where: { $0.kind == .settings }) {
                g.select(d)
                if let i = groups.firstIndex(where: { $0.id == g.id }) { activeGroupIndex = i }
                return d
            }
        }
        let doc = Document.untitled(name: "Settings", settings: settings, text: "")
        doc.kind = .settings
        activeGroup.tabs.append(doc)
        activeGroup.select(doc)
        return doc
    }

    /// Shows a diff tab. An open diff of the same file is reused (its comparison switched),
    /// so clicking through the Changes list doesn't pile up tabs.
    @discardableResult
    public func openDiffTab(_ spec: DiffSpec) -> Document {
        for g in groups {
            if let d = g.tabs.first(where: { $0.kind == .diff && $0.diff?.sameFile(as: spec) == true }) {
                if d.diff != spec { d.diff = spec; d.untitledName = spec.title }
                g.select(d)
                if let i = groups.firstIndex(where: { $0.id == g.id }) { activeGroupIndex = i }
                return d
            }
        }
        let doc = Document.untitled(name: spec.title, settings: settings, text: "")
        doc.kind = .diff
        doc.diff = spec
        let g = activeGroup
        if let sel = g.selected, let i = g.tabs.firstIndex(where: { $0.id == sel.id }) { g.tabs.insert(doc, at: g.allowedIndex(i + 1, pinned: false)) } else { g.tabs.append(doc) }
        g.select(doc)
        return doc
    }

    /// The project folder whose repository has this root.
    public func gitFolder(repoRoot: URL) -> ProjectFolder? {
        folders.first { $0.git.repoRoot?.path == repoRoot.path }
    }

    /// Opens a new terminal tab ("Terminal", "Terminal 2", …) next to the selected tab of the active group.
    /// The shell itself is owned by the window controller; this is only the tab.
    public func openTerminalTab() -> Document {
        let used = Set(groups.flatMap(\.tabs).filter { $0.kind == .terminal }.map(\.untitledName))
        var n = 1
        while used.contains(n == 1 ? "Terminal" : "Terminal \(n)") { n += 1 }
        let doc = Document.untitled(name: n == 1 ? "Terminal" : "Terminal \(n)", settings: settings, text: "")
        doc.kind = .terminal
        let g = activeGroup
        if let sel = g.selected, let i = g.tabs.firstIndex(where: { $0.id == sel.id }) { g.tabs.insert(doc, at: g.allowedIndex(i + 1, pinned: false)) } else { g.tabs.append(doc) }
        g.select(doc)
        return doc
    }

    /// Renames a terminal tab. Surrounding whitespace is trimmed; an empty name keeps the current one.
    /// Returns whether the name changed.
    @discardableResult
    public func renameTerminal(_ doc: Document, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard doc.kind == .terminal, !name.isEmpty, name != doc.untitledName else { return false }
        doc.untitledName = name
        return true
    }

    /// Adds an already constructed document (session restore).
    public func adopt(_ doc: Document, inGroup index: Int, select: Bool) {
        while groups.count <= index { groups.append(EditorGroup()) }
        attach(doc)
        groups[index].tabs.append(doc)
        if select { groups[index].select(doc) }
        if doc.url == nil {
            let n = Int(doc.untitledName.split(separator: " ").last ?? "") ?? 1
            untitledCounter = max(untitledCounter, n)
        }
    }

    private func attach(_ doc: Document) {
        doc.onChange = { [weak self, weak doc] change in
            guard let self, let doc else { return }
            self.lsp.documentChanged(doc, change: change)
            self.git.documentChanged(doc)
            self.onContentChanged?()
        }
        lsp.documentOpened(doc)
        git.documentOpened(doc)
    }

    /// Removes a tab. Returns false if the document is dirty and `force` is false.
    @discardableResult
    public func close(_ doc: Document, in group: EditorGroup? = nil, force: Bool = false) -> Bool {
        let g = group ?? groups.first { $0.tabs.contains { $0.id == doc.id } } ?? activeGroup
        let openElsewhere = groups.contains { $0.id != g.id && $0.tabs.contains { $0.id == doc.id } }
        if !force && doc.isDirty && !openElsewhere { return false }
        g.remove(doc)
        if !openElsewhere {
            rememberFolds(of: doc)
            lsp.documentClosed(doc)
            git.documentClosed(doc)
            if let o = doc.observer { doc.editor.removeObserver(o) }
        }
        if g.tabs.isEmpty && groups.count > 1, let i = groups.firstIndex(where: { $0.id == g.id }) {
            groups.remove(at: i)
            activeGroupIndex = min(activeGroupIndex, groups.count - 1)
        }
        onContentChanged?()
        return true
    }

    public func select(_ doc: Document, in group: EditorGroup) {
        group.select(doc)
        if let i = groups.firstIndex(where: { $0.id == group.id }) { activeGroupIndex = i }
    }

    public func moveTab(_ doc: Document, from: EditorGroup, to: EditorGroup, at index: Int? = nil) {
        guard from.id != to.id || index != nil else { return }
        let pinned = from.isPinned(doc)
        if from.id == to.id, let i = from.tabs.firstIndex(where: { $0.id == doc.id }) {
            from.tabs.remove(at: i)
            from.tabs.insert(doc, at: from.allowedIndex(index ?? from.tabs.count, pinned: pinned))
            return
        }
        from.remove(doc)
        if !to.tabs.contains(where: { $0.id == doc.id }) {
            if pinned { to.pinnedIDs.insert(doc.id) }
            to.tabs.insert(doc, at: to.allowedIndex(index ?? to.tabs.count, pinned: pinned))
        }
        to.select(doc)
        if from.tabs.isEmpty, groups.count > 1, let i = groups.firstIndex(where: { $0.id == from.id }) { groups.remove(at: i) }
        if let i = groups.firstIndex(where: { $0.id == to.id }) { activeGroupIndex = i }
    }

    // MARK: Splits

    /// Splits the active group: a new group showing the active document opens to its right
    /// (`.horizontal`) or below it (`.vertical`). Other groups keep their arrangement.
    public func splitActive(axis: SplitAxis? = nil) {
        let axis = axis ?? splitAxis
        let current = layout
        let active = activeGroup
        let g = EditorGroup()
        if let d = activeDocument {
            g.tabs.append(d)
            g.select(d)
        }
        storedLayout = current.inserting(g.id, after: active.id, axis: axis)
        let i = groups.firstIndex { $0.id == active.id } ?? activeGroupIndex
        groups.insert(g, at: i + 1)
        activeGroupIndex = i + 1
    }

    /// Arranges the groups in `columns` equal panes along `axis`, merging extra groups' tabs
    /// into the last one.
    public func setLayout(columns: Int, axis: SplitAxis) {
        splitAxis = axis
        setLayout(columns: columns)
        storedLayout = .split(axis, groups.map { .group($0.id) })
    }

    public func setLayout(columns: Int) {
        let n = max(1, min(4, columns))
        while groups.count < n { groups.append(EditorGroup()) }
        while groups.count > n {
            let last = groups.removeLast()
            let target = groups[groups.count - 1]
            for d in last.tabs where !target.tabs.contains(where: { $0.id == d.id }) { target.tabs.append(d) }
        }
        activeGroupIndex = min(activeGroupIndex, groups.count - 1)
    }

    public func focusGroup(_ i: Int) {
        guard i >= 0 && i < groups.count else { return }
        activeGroupIndex = i
    }

    public func moveActiveTab(toGroup i: Int) {
        guard let d = activeDocument else { return }
        while groups.count <= i { groups.append(EditorGroup()) }
        moveTab(d, from: activeGroup, to: groups[i])
    }

    // MARK: Navigation

    public func reveal(_ doc: Document, range: Range<Int>) {
        revealSerial += 1
        revealRequest = RevealRequest(documentID: doc.id, range: range, serial: revealSerial)
    }

    public func nextTab(_ delta: Int) {
        let g = activeGroup
        guard !g.tabs.isEmpty, let cur = g.selected, let i = g.tabs.firstIndex(where: { $0.id == cur.id }) else { return }
        let n = g.tabs.count
        g.select(g.tabs[((i + delta) % n + n) % n])
    }

    // MARK: Saving & external changes

    public func save(_ doc: Document, to url: URL? = nil) throws {
        let wasUntitled = doc.url == nil
        let oldURL = doc.url
        try doc.save(to: url)
        if wasUntitled || oldURL != doc.url {
            if let old = oldURL { lsp.documentClosed(doc, url: old) }
            lsp.documentOpened(doc)
            git.documentOpened(doc)
        } else {
            lsp.documentSaved(doc)
        }
        git.documentChanged(doc)
        if let u = doc.url, let f = folder(containing: u) { f.git.scheduleRefresh() } else { git.scheduleRefresh() }
        onContentChanged?()
    }

    /// Checks open documents for on-disk modifications and reloads clean ones. With `paths`
    /// (absolute, standardized), only documents at those paths are examined.
    public func checkExternalChanges(paths: Set<String>? = nil) {
        guard !isClosed else { return }
        if let paths {
            if !externalCheckAll { externalCheckPaths.formUnion(paths) }
        } else {
            externalCheckAll = true
            externalCheckPaths = []
        }
        guard !externalCheckPending else { return }
        externalCheckPending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.externalCheckPending = false
                let all = self.externalCheckAll
                let only = self.externalCheckPaths
                self.externalCheckAll = false
                self.externalCheckPaths = []
                for doc in self.allDocuments {
                    if !all {
                        guard let p = doc.url?.standardizedFileURL.path, only.contains(p) else { continue }
                    }
                    // A mapped file truncated on disk would SIGBUS on the next read: zero the lost pages first.
                    if doc.isMapped { _ = doc.editor.buffer.guardMappedStorageAgainstTruncation() }
                    guard doc.diskChangedExternally() else { continue }
                    guard doc.existsOnDisk else { continue }
                    if doc.isDirty {
                        if self.confirmReloadDirty?(doc) == true { try? doc.reloadFromDisk(settings: self.settings) }
                        else { doc.recordDiskState() }
                    } else {
                        try? doc.reloadFromDisk(settings: self.settings)
                    }
                }
            }
        }
    }

    public func applySettings() {
        let s = settings
        for f in folders {
            f.tree.excludePatterns = s.fileExcludePatterns
            f.tree.setIndexFilter(excludePatterns: s.fileExcludePatterns + s.searchExcludePatterns, respectGitignore: s.respectGitignore)
        }
        for d in allDocuments { d.apply(settings: s) }
    }

    /// Editor visual style from settings for a document's language.
    public func editorStyle(for doc: Document?) -> EditorStyle {
        let s = doc.map { settingsStore.settings(forLanguage: $0.language.id) } ?? settings
        var st = EditorStyle()
        st.fontFamily = s.fontFamily
        st.fontSize = CGFloat(s.fontSize)
        st.lineHeightMultiple = CGFloat(s.lineHeight)
        st.ligatures = s.fontLigatures
        st.showLineNumbers = s.showLineNumbers
        st.highlightCurrentLine = s.highlightCurrentLine
        st.whitespace = switch s.renderWhitespace { case .none: .none; case .selection: .selection; case .all: .all }
        st.indentGuides = s.showIndentGuides
        st.rulers = s.rulers
        st.wordWrap = s.wordWrap == .on
        st.scrollPastEnd = s.scrollPastEnd
        st.cursorBlink = s.cursorBlink
        st.showGitGutter = s.gitGutter
        // Takes effect only for Markdown documents (the view checks the language).
        st.markdownLivePreview = s.markdownLivePreview
        st.documentDirectory = doc?.url?.deletingLastPathComponent()
        return st
    }

    /// Unsaved editor contents keyed by URL (so project search sees in-memory edits).
    public var searchOverrides: [URL: String] {
        var out: [URL: String] = [:]
        for d in allDocuments where d.isDirty && !d.isLargeFile { if let u = d.url { out[u.standardizedFileURL] = d.editor.buffer.string } }
        return out
    }

    /// True once the window closed: nothing reacts to disk changes any more.
    public private(set) var isClosed = false

    /// Stops watching files and asking questions; called when the window closes.
    public func close() {
        isClosed = true
        confirmReloadDirty = nil
        for f in folders { f.tree.stopWatching(); f.git.stopWatching() }
    }

    public func shutdown() async {
        await lsp.shutdownAll()
    }
}

/// Applies existence changes under one project folder to the Go to file index without
/// re-walking the whole folder: removed paths (and everything below them) are dropped,
/// created files are added, and created directories are walked on their own.
struct FileIndexUpdater: Sendable {
    let root: URL
    /// Prepended to index relative paths ("Name/" when the project has several folders).
    let displayPrefix: String
    let excludePatterns: [String]
    let respectGitignore: Bool

    init(root: URL, displayPrefix: String, excludePatterns: [String], respectGitignore: Bool) {
        self.root = root.standardizedFileURL
        self.displayPrefix = displayPrefix
        self.excludePatterns = excludePatterns
        self.respectGitignore = respectGitignore
    }

    /// Returns the updated index, or nil when a full walk is required (e.g. a symlinked folder).
    func apply(_ rawPaths: Set<String>, to index: [WalkedFile]) -> [WalkedFile]? {
        if rawPaths.contains("") { return nil }
        // Keep only the outermost paths: a changed directory covers everything below it.
        let sorted = rawPaths.sorted()
        var paths: [String] = []
        for p in sorted where !paths.contains(where: { p.hasPrefix($0 + "/") }) { paths.append(p) }

        let rootPath = root.path.count > 1 && root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        let shown = paths.map { displayPrefix + $0 }
        var out = index.filter { f in
            let r = f.relativePath
            return !shown.contains { r == $0 || (r.hasPrefix($0) && r.utf8.count > $0.utf8.count && r.utf8[r.utf8.index(r.utf8.startIndex, offsetBy: $0.utf8.count)] == UInt8(ascii: "/")) }
        }

        let matcher = respectGitignore ? IgnoreMatcher(root: root, extraPatterns: excludePatterns) : nil
        let globs = excludePatterns.compactMap { GlobPattern($0) }
        func excluded(_ rel: String, isDirectory: Bool) -> Bool {
            if let matcher { return matcher.isIgnored(relativePath: rel, isDirectory: isDirectory) }
            if rel.split(separator: "/").contains(".git") { return true }
            return globs.contains { $0.matchesPathOrAncestor(relativePath: rel, isDirectory: isDirectory) }
        }
        // Basename-only patterns mean the same thing relative to any subdirectory, so they can
        // prune a sub-walk; anchored ones are applied afterwards.
        let hasNegation = excludePatterns.contains { $0.hasPrefix("!") }
        let subWalkExcludes = hasNegation ? [] : excludePatterns.filter { p in
            var t = Substring(p)
            while t.hasSuffix("/") { t = t.dropLast() }
            if t.hasPrefix("**/") { t = t.dropFirst(3) }
            return !t.isEmpty && !t.contains("/")
        }

        var added: [WalkedFile] = []
        let fm = FileManager.default
        for rel in paths {
            let abs = rootPath + "/" + rel
            guard let attrs = try? fm.attributesOfItem(atPath: abs), let type = attrs[.type] as? FileAttributeType else { continue }
            var isDir = type == .typeDirectory
            if type == .typeSymbolicLink {
                var b: ObjCBool = false
                guard fm.fileExists(atPath: abs, isDirectory: &b) else { continue }
                if b.boolValue { return nil }   // walker-specific symlink rules: do a full walk
                isDir = false
            }
            if excluded(rel, isDirectory: isDir) { continue }
            if isDir {
                let walked = FileWalker(root: URL(filePath: abs, directoryHint: .isDirectory), excludeGlobs: subWalkExcludes,
                                        respectGitignore: respectGitignore, includeHidden: true).walk()
                for f in walked {
                    let full = rel + "/" + f.relativePath
                    if excluded(full, isDirectory: false) { continue }
                    added.append(WalkedFile(url: URL(filePath: rootPath + "/" + full, directoryHint: .notDirectory),
                                            relativePath: displayPrefix + full))
                }
            } else {
                added.append(WalkedFile(url: URL(filePath: abs, directoryHint: .notDirectory), relativePath: displayPrefix + rel))
            }
        }
        if !added.isEmpty {
            out.append(contentsOf: added)
            out.sort { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        }
        return out
    }
}
