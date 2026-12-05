import Foundation
import Observation
import CoreServices
import FienGit
import FienSearch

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

/// Lazily-loaded project file tree with FSEvents-driven refresh.
@MainActor
@Observable
public final class FileTree {
    public let root: FileNode
    public var excludePatterns: [String] { didSet { rebuildExcludes() } }
    @ObservationIgnored private var excludes: [GlobPattern] = []
    @ObservationIgnored private var ignore: IgnoreMatcher
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored public var onFilesChanged: (([String]) -> Void)?
    public private(set) var generation = 0

    public init(rootURL: URL, excludePatterns: [String]) {
        let r = rootURL.standardizedFileURL
        root = FileNode(url: r, isDirectory: true, relativePath: "", parent: nil)
        self.excludePatterns = excludePatterns
        ignore = IgnoreMatcher(root: r)
        rebuildExcludes()
        root.isExpanded = true
        loadChildren(of: root)
        startWatching()
    }

    isolated deinit {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }

    private func rebuildExcludes() {
        excludes = excludePatterns.compactMap { GlobPattern($0) }
    }

    func isExcluded(_ rel: String, isDirectory: Bool) -> Bool {
        excludes.contains { $0.matches(relativePath: rel, isDirectory: isDirectory) }
    }

    public func loadChildren(of node: FileNode) {
        guard node.isDirectory else { return }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: node.url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []) else {
            node.children = []
            return
        }
        var dirs: [FileNode] = []
        var files: [FileNode] = []
        let existing = Dictionary((node.children ?? []).map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
        for u in items {
            let rv = try? u.resourceValues(forKeys: [.isDirectoryKey])
            var isDir = rv?.isDirectory ?? false
            if !isDir, (try? u.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                var b: ObjCBool = false
                if fm.fileExists(atPath: u.path, isDirectory: &b) { isDir = b.boolValue }
            }
            let rel = node.relativePath.isEmpty ? u.lastPathComponent : node.relativePath + "/" + u.lastPathComponent
            if isExcluded(rel, isDirectory: isDir) { continue }
            let child = existing[u.standardizedFileURL] ?? FileNode(url: u.standardizedFileURL, isDirectory: isDir, relativePath: rel, parent: node)
            child.isIgnored = ignore.isIgnored(relativePath: rel, isDirectory: isDir)
            if isDir {
                if child.isExpanded { loadChildren(of: child) }
                dirs.append(child)
            } else {
                files.append(child)
            }
        }
        let cmp: (FileNode, FileNode) -> Bool = { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        node.children = dirs.sorted(by: cmp) + files.sorted(by: cmp)
        generation += 1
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
        func walk(_ n: FileNode) {
            for c in n.children ?? [] {
                c.gitStatus = status[prefix + c.relativePath]
                if c.isDirectory { walk(c) }
            }
        }
        walk(root)
        generation += 1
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

    public func refreshAll() {
        ignore = IgnoreMatcher(root: root.url)
        func walk(_ n: FileNode) {
            guard n.isDirectory, n.children != nil else { return }
            loadChildren(of: n)
            for c in n.children ?? [] where c.isExpanded { walk(c) }
        }
        walk(root)
    }

    // MARK: FSEvents

    private func startWatching() {
        let paths = [root.url.path] as CFArray
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        guard let s = FSEventStreamCreate(nil, fileTreeEventsCallback, &ctx, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(s)
        stream = s
    }

    fileprivate func handleEvents(_ paths: [String]) {
        let rootPath = root.url.path
        var dirs = Set<String>()
        var relPaths: [String] = []
        for p in paths {
            if p.contains("/.git/") && !p.hasSuffix(".git/HEAD") && !p.hasSuffix(".git/index") { continue }
            dirs.insert((p as NSString).deletingLastPathComponent)
            if p.hasPrefix(rootPath) { relPaths.append(String(p.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
            if p.hasSuffix(".gitignore") { ignore = IgnoreMatcher(root: root.url) }
        }
        for d in dirs {
            if d == rootPath || d + "/" == rootPath { loadChildren(of: root); continue }
            if let node = findLoaded(path: d), node.children != nil { loadChildren(of: node) }
        }
        onFilesChanged?(relPaths)
    }

    private func findLoaded(path: String) -> FileNode? {
        let rootPath = root.url.path
        guard path.hasPrefix(rootPath) else { return nil }
        var node = root
        for comp in String(path.dropFirst(rootPath.count)).split(separator: "/") {
            guard let next = node.children?.first(where: { $0.name == comp }) else { return nil }
            node = next
        }
        return node
    }
}

/// FSEvents delivers on a background queue; this must not be main-actor isolated.
private func fileTreeEventsCallback(_ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
                                    _ pathsPtr: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                                    _ ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let cfPaths = unsafeBitCast(pathsPtr, to: NSArray.self)
    let paths = (0..<count).compactMap { cfPaths[$0] as? String }
    nonisolated(unsafe) let ptr = info
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            let tree = Unmanaged<FileTree>.fromOpaque(ptr).takeUnretainedValue()
            tree.handleEvents(paths)
        }
    }
}
