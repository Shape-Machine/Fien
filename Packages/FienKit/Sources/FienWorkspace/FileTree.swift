import Foundation
import Observation
import CoreServices
import FienGit
import FienSearch
import Synchronization

/// A node in the project sidebar. Children load lazily when expanded.
@MainActor
@Observable
public final class FileNode: Identifiable, Hashable {
    public nonisolated let id: URL
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let relativePath: String
    public var children: [FileNode]?
    public var isExpanded = false
    public var isIgnored = false
    public var gitStatus: GitFileStatus?
    @ObservationIgnored public private(set) weak var parent: FileNode?

    init(url: URL, isDirectory: Bool, relativePath: String, parent: FileNode?) {
        self.id = url
        self.url = url
        self.name = url.lastPathComponent
        self.isDirectory = isDirectory
        self.relativePath = relativePath
        self.parent = parent
    }

    public nonisolated static func == (a: FileNode, b: FileNode) -> Bool { a.id == b.id }
    public nonisolated func hash(into h: inout Hasher) { h.combine(id) }
}

/// What a batch of FSEvents means for the sidebar, the Goto Anything index, git and open documents.
/// Produced off the main thread by `FileEventClassifier`.
public struct FileEventChanges: Sendable, Equatable {
    /// Events were dropped / coalesced by the kernel: rescan everything.
    public var fullRescan = false
    /// Root-relative paths that may have appeared or disappeared (files or directories).
    public var indexPaths: Set<String> = []
    /// Root-relative directories whose listing changed ("" is the root). Only loaded ones.
    public var dirsToRelist: Set<String> = []
    /// Root-relative paths of files touched in any way (for open-document checks).
    public var changedFiles: Set<String> = []
    /// Something that can change `git status` / HEAD happened.
    public var gitRelevant = false
    /// A `.gitignore` changed: ignore flags and the index must be recomputed.
    public var ignoreRulesChanged = false

    public init() {}

    public var isEmpty: Bool {
        !fullRescan && indexPaths.isEmpty && dirsToRelist.isEmpty && changedFiles.isEmpty && !gitRelevant && !ignoreRulesChanged
    }
}

/// Pure FSEvents classification: (path, flags) pairs → `FileEventChanges`. Runs on the
/// FSEvents queue so irrelevant events (.git internals, excluded/ignored trees, content-only
/// modifications) never reach the main thread.
struct FileEventClassifier: Sendable {
    /// Root path spellings (standardized and symlink-resolved), without trailing slash.
    var rootPaths: [String]
    /// Sidebar excludes (`fileExcludePatterns`): events below them are dropped entirely.
    var treeExcludes: [GlobPattern] = []
    /// Index excludes (file + search patterns).
    var indexExcludes: [GlobPattern] = []
    var respectGitignore = true
    /// Plain gitignore rules of the root (no extra patterns).
    var gitignore: IgnoreMatcher?
    /// Root-relative directories whose children are loaded in the sidebar; nil = all.
    var loadedDirs: Set<String>?

    init(root: URL) {
        let std = root.standardizedFileURL.path.trimmingTrailingSlash
        let res = root.resolvingSymlinksInPath().path.trimmingTrailingSlash
        rootPaths = std == res ? [std] : [std, res]
    }

    static let rescanFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged)
    static let structuralFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
    static let isDirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
    static let historyDone = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)

    func relativePath(of path: String) -> String? {
        for r in rootPaths {
            if path == r { return "" }
            if path.hasPrefix(r), path.utf8.count > r.utf8.count, path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: r.utf8.count)] == UInt8(ascii: "/") {
                return String(path.dropFirst(r.count + 1)).trimmingTrailingSlash
            }
        }
        return nil
    }

    /// `.git` internals that can change status or HEAD (lock files are transient).
    static func isGitMetadataRelevant(_ rel: String) -> Bool {
        if rel.hasSuffix(".lock") { return false }
        return rel == ".git/HEAD" || rel == ".git/index" || rel == ".git/packed-refs"
            || rel == ".git/MERGE_HEAD" || rel.hasPrefix(".git/refs/")
    }

    func classify(_ events: [(path: String, flags: FSEventStreamEventFlags)]) -> FileEventChanges {
        var out = FileEventChanges()
        for (path, f) in events {
            if f & Self.rescanFlags != 0 { out.fullRescan = true; out.gitRelevant = true; continue }
            if f == Self.historyDone { continue }
            guard let rel = relativePath(of: path) else { continue }
            let isDir = f & Self.isDirFlag != 0
            // flags == 0: legacy "something in this directory changed".
            let dirLevel = f == 0
            if rel.isEmpty {
                if dirLevel { out.dirsToRelist.insert(""); out.indexPaths.insert(""); out.gitRelevant = true }
                continue
            }
            let comps = rel.split(separator: "/")
            if comps.contains(".git") {
                if comps.first == ".git", Self.isGitMetadataRelevant(rel) { out.gitRelevant = true }
                continue
            }
            if treeExcludes.contains(where: { $0.matchesPathOrAncestor(relativePath: rel, isDirectory: isDir || dirLevel) }) { continue }
            if !isDir && !dirLevel && comps.last == ".gitignore" { out.ignoreRulesChanged = true }
            let gitIgnored = gitignore?.isIgnored(relativePath: rel, isDirectory: isDir || dirLevel) ?? false
            if !gitIgnored { out.gitRelevant = true }
            if !isDir && !dirLevel { out.changedFiles.insert(rel) }
            guard dirLevel || f & Self.structuralFlags != 0 else { continue }   // content-only change
            let parent = dirLevel ? rel : rel.parentPath
            if loadedDirs?.contains(parent) ?? true { out.dirsToRelist.insert(parent) }
            let indexIgnored = (respectGitignore && gitIgnored)
                || indexExcludes.contains { $0.matchesPathOrAncestor(relativePath: rel, isDirectory: isDir || dirLevel) }
            if !indexIgnored { out.indexPaths.insert(rel) }
        }
        return out
    }
}

/// One directory entry as listed off the main thread.
struct DirEntry: Sendable, Equatable {
    var url: URL
    var isDirectory: Bool
    var relativePath: String
    var isIgnored: Bool
}

/// Thread-safe state shared with the FSEvents callback.
final class FileEventSink: Sendable {
    let classifier: Mutex<FileEventClassifier>
    nonisolated(unsafe) weak var tree: FileTree?
    init(root: URL) { classifier = Mutex(FileEventClassifier(root: root)) }
}

extension String {
    var trimmingTrailingSlash: String {
        var s = self
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s
    }
    /// Root-relative parent ("" for top-level entries).
    var parentPath: String {
        guard let i = lastIndex(of: "/") else { return "" }
        return String(self[..<i])
    }
}

/// Lazily-loaded project file tree with FSEvents-driven refresh.
@MainActor
@Observable
public final class FileTree {
    public let root: FileNode
    public var excludePatterns: [String] { didSet { rebuildExcludes() } }
    @ObservationIgnored private var excludes: [GlobPattern] = []
    @ObservationIgnored private var ignore: IgnoreMatcher
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private let sink: FileEventSink
    @ObservationIgnored public var onFilesChanged: ((FileEventChanges) -> Void)?
    @ObservationIgnored private var pendingRelist: Set<String> = []
    /// The in-flight background relist (exposed for tests).
    @ObservationIgnored private(set) var relistTask: Task<Void, Never>?
    public private(set) var generation = 0

    public init(rootURL: URL, excludePatterns: [String]) {
        let r = rootURL.standardizedFileURL
        root = FileNode(url: r, isDirectory: true, relativePath: "", parent: nil)
        self.excludePatterns = excludePatterns
        ignore = IgnoreMatcher(root: r)
        sink = FileEventSink(root: r)
        sink.tree = self
        rebuildExcludes()
        let ig = ignore
        sink.classifier.withLock { $0.gitignore = ig; $0.loadedDirs = [] }
        root.isExpanded = true
        loadChildren(of: root)
        startWatching()
    }

    isolated deinit {
        stopWatching()
    }

    /// Stops file-system events for this tree (its window closed).
    public func stopWatching() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
    }

    private func rebuildExcludes() {
        excludes = excludePatterns.compactMap { GlobPattern($0) }
        let ex = excludes
        sink.classifier.withLock { $0.treeExcludes = ex }
    }

    /// Patterns that keep paths out of the Goto Anything index; events below them don't
    /// produce index changes.
    public func setIndexFilter(excludePatterns: [String], respectGitignore: Bool) {
        let globs = excludePatterns.compactMap { GlobPattern($0) }
        sink.classifier.withLock { $0.indexExcludes = globs; $0.respectGitignore = respectGitignore }
    }

    func isExcluded(_ rel: String, isDirectory: Bool) -> Bool {
        excludes.contains { $0.matches(relativePath: rel, isDirectory: isDirectory) }
    }

    /// Lists a directory (sorted, folders first). Safe to call off the main thread.
    nonisolated static func listDirectory(_ url: URL, relativePath: String, excludes: [GlobPattern], ignore: IgnoreMatcher) -> [DirEntry]? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
            return nil
        }
        var dirs: [DirEntry] = []
        var files: [DirEntry] = []
        for u in items {
            let rv = try? u.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isDir = rv?.isDirectory ?? false
            if !isDir, rv?.isSymbolicLink == true {
                var b: ObjCBool = false
                if fm.fileExists(atPath: u.path, isDirectory: &b) { isDir = b.boolValue }
            }
            let rel = relativePath.isEmpty ? u.lastPathComponent : relativePath + "/" + u.lastPathComponent
            if excludes.contains(where: { $0.matches(relativePath: rel, isDirectory: isDir) }) { continue }
            let e = DirEntry(url: u.standardizedFileURL, isDirectory: isDir, relativePath: rel,
                             isIgnored: ignore.isIgnored(relativePath: rel, isDirectory: isDir))
            if isDir { dirs.append(e) } else { files.append(e) }
        }
        let cmp: (DirEntry, DirEntry) -> Bool = {
            $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        return dirs.sorted(by: cmp) + files.sorted(by: cmp)
    }

    /// Applies a listing to `node`, reusing existing child nodes and only touching observed
    /// properties that actually change.
    private func apply(_ entries: [DirEntry]?, to node: FileNode) {
        let old = node.children
        let existing = Dictionary((old ?? []).map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = old == nil
        let children: [FileNode] = (entries ?? []).map { e in
            let child: FileNode
            if let c = existing[e.url], c.isDirectory == e.isDirectory { child = c } else {
                child = FileNode(url: e.url, isDirectory: e.isDirectory, relativePath: e.relativePath, parent: node)
            }
            if child.isIgnored != e.isIgnored { child.isIgnored = e.isIgnored; changed = true }
            return child
        }
        if old.map({ $0.map(\.id) != children.map(\.id) || zip($0, children).contains { $0 !== $1 } }) ?? true {
            node.children = children
            changed = true
        }
        let rel = node.relativePath
        sink.classifier.withLock { _ = $0.loadedDirs?.insert(rel) }
        if changed { generation += 1 }
    }

    public func loadChildren(of node: FileNode) {
        guard node.isDirectory else { return }
        apply(Self.listDirectory(node.url, relativePath: node.relativePath, excludes: excludes, ignore: ignore), to: node)
    }

    public func toggle(_ node: FileNode) {
        guard node.isDirectory else { return }
        node.isExpanded.toggle()
        if node.isExpanded && node.children == nil { loadChildren(of: node) }
        generation += 1
    }

    /// Collapses every expanded folder below the root.
    public func collapseAll() {
        func walk(_ n: FileNode) { for c in n.children ?? [] where c.isDirectory { c.isExpanded = false; walk(c) } }
        walk(root)
        generation += 1
    }

    public func expand(_ node: FileNode) {
        guard node.isDirectory, !node.isExpanded else { return }
        node.isExpanded = true
        if node.children == nil { loadChildren(of: node) }
        generation += 1
    }

    /// Expands ancestors so `url` is visible; returns its node.
    @discardableResult
    public func reveal(_ url: URL) -> FileNode? {
        let target = url.standardizedFileURL.path
        let rootPath = root.url.path
        guard target.hasPrefix(rootPath) else { return nil }
        var node = root
        let rel = String(target.dropFirst(rootPath.count)).split(separator: "/").map(String.init)
        for (i, comp) in rel.enumerated() {
            if node.children == nil { loadChildren(of: node) }
            guard let next = node.children?.first(where: { $0.name == comp }) else { return nil }
            if i < rel.count - 1 { node.isExpanded = true; node = next } else { generation += 1; return next }
        }
        return node
    }

    /// Flattened visible rows (for the outline list).
    public func visibleRows() -> [(node: FileNode, depth: Int)] {
        var out: [(FileNode, Int)] = []
        func walk(_ n: FileNode, _ d: Int) {
            for c in n.children ?? [] {
                out.append((c, d))
                if c.isDirectory && c.isExpanded { walk(c, d + 1) }
            }
        }
        walk(root, 0)
        return out
    }

    public func applyGitStatus(_ status: [String: GitFileStatus], repoRoot: URL) {
        let prefix: String
        let rootPath = root.url.resolvingSymlinksInPath().path
        let repoPath = repoRoot.resolvingSymlinksInPath().path
        if rootPath == repoPath { prefix = "" } else if rootPath.hasPrefix(repoPath + "/") {
            prefix = String(rootPath.dropFirst(repoPath.count + 1)) + "/"
        } else { prefix = "" }
        var changed = false
        func walk(_ n: FileNode) {
            for c in n.children ?? [] {
                let s = status[prefix + c.relativePath]
                if c.gitStatus != s { c.gitStatus = s; changed = true }
                if c.isDirectory { walk(c) }
            }
        }
        walk(root)
        if changed { generation += 1 }
    }

    // MARK: File operations

    public func createFile(named name: String, in dir: FileNode) throws -> URL {
        let url = dir.url.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        refresh(dir)
        return url
    }

    public func createFolder(named name: String, in dir: FileNode) throws -> URL {
        let url = dir.url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        refresh(dir)
        return url
    }

    public func rename(_ node: FileNode, to name: String) throws -> URL {
        let dest = node.url.deletingLastPathComponent().appendingPathComponent(name)
        try FileManager.default.moveItem(at: node.url, to: dest)
        if let p = node.parent { refresh(p) }
        return dest
    }

    /// Moves to the Trash (recoverable).
    public func trash(_ node: FileNode) throws {
        try FileManager.default.trashItem(at: node.url, resultingItemURL: nil)
        if let p = node.parent { refresh(p) }
    }

    public func refresh(_ node: FileNode) {
        loadChildren(of: node)
    }

    /// Reloads ignore rules and re-lists every loaded folder (in the background).
    public func refreshAll() {
        reloadIgnoreRules()
        scheduleRelist(allLoadedDirs())
    }

    private func reloadIgnoreRules() {
        ignore = IgnoreMatcher(root: root.url)
        let ig = ignore
        sink.classifier.withLock { $0.gitignore = ig }
    }

    private func allLoadedDirs() -> Set<String> {
        var out = Set<String>()
        func walk(_ n: FileNode) {
            guard n.isDirectory, let kids = n.children else { return }
            out.insert(n.relativePath)
            for c in kids { walk(c) }
        }
        walk(root)
        return out
    }

    /// Node for a root-relative path, if loaded.
    func node(atRelativePath rel: String) -> FileNode? {
        var node = root
        for comp in rel.split(separator: "/") {
            guard let next = node.children?.first(where: { $0.name == comp }) else { return nil }
            node = next
        }
        return node
    }

    /// Re-lists the given loaded directories: listing, ignore matching and sorting run off the
    /// main thread; results are applied on main. Requests made while one runs are batched.
    func scheduleRelist(_ rels: Set<String>) {
        pendingRelist.formUnion(rels)
        guard relistTask == nil, !pendingRelist.isEmpty else { return }
        let jobs: [(String, URL)] = pendingRelist.compactMap { rel in
            guard let n = node(atRelativePath: rel), n.isDirectory, n.children != nil else { return nil }
            return (rel, n.url)
        }
        pendingRelist = []
        guard !jobs.isEmpty else { return }
        let ex = excludes, ig = ignore
        relistTask = Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                jobs.map { ($0.0, FileTree.listDirectory($0.1, relativePath: $0.0, excludes: ex, ignore: ig)) }
            }.value
            guard let self else { return }
            for (rel, entries) in results {
                if let n = self.node(atRelativePath: rel), n.isDirectory, n.children != nil { self.apply(entries, to: n) }
            }
            self.relistTask = nil
            if !self.pendingRelist.isEmpty { self.scheduleRelist([]) }
        }
    }

    /// Waits for pending background relists (for tests).
    func waitForRelists() async {
        while let t = relistTask { await t.value }
    }

    // MARK: FSEvents

    private func startWatching() {
        let paths = [root.url.path] as CFArray
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        guard let s = FSEventStreamCreate(nil, fileTreeEventsCallback, &ctx, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(s)
        stream = s
    }

    /// Applies classified changes: re-lists affected folders and notifies the workspace.
    func handle(_ changes: FileEventChanges) {
        if changes.ignoreRulesChanged {
            reloadIgnoreRules()
            scheduleRelist(allLoadedDirs())
        } else if changes.fullRescan {
            scheduleRelist(allLoadedDirs())
        } else if !changes.dirsToRelist.isEmpty {
            scheduleRelist(changes.dirsToRelist)
        }
        onFilesChanged?(changes)
    }
}

/// FSEvents delivers on a background queue; this must not be main-actor isolated. Events are
/// classified here and only meaningful batches hop to the main thread.
private func fileTreeEventsCallback(_ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
                                    _ pathsPtr: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                                    _ ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let sink = Unmanaged<FileEventSink>.fromOpaque(info).takeUnretainedValue()
    let cfPaths = unsafeBitCast(pathsPtr, to: NSArray.self)
    var events: [(path: String, flags: FSEventStreamEventFlags)] = []
    events.reserveCapacity(count)
    for i in 0..<count {
        if let p = cfPaths[i] as? String { events.append((p, flags[i])) }
    }
    let changes = sink.classifier.withLock { $0 }.classify(events)
    guard !changes.isEmpty else { return }
    DispatchQueue.main.async {
        MainActor.assumeIsolated { sink.tree?.handle(changes) }
    }
}
