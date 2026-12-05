import Darwin
import Foundation
import Synchronization

public struct WalkedFile: Sendable, Hashable {
    public let url: URL
    /// `/`-separated path relative to the walk root.
    public let relativePath: String

    public init(url: URL, relativePath: String) {
        self.url = url
        self.relativePath = relativePath
    }
}

/// A cooperative cancellation flag shared between the caller and worker threads.
final class CancelFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isCancelled: Bool { value.load(ordering: .relaxed) }
    func cancel() { value.store(true, ordering: .relaxed) }
}

/// Parallel directory walker. Reads directories with `opendir/readdir` on all cores using a
/// shared work stack, applies gitignore rules (nested `.gitignore` files are loaded as the walk
/// descends) and extra exclude globs, and follows symlinks while skipping loops.
///
/// Results are sorted by `relativePath` (byte order) so output is deterministic.
public struct FileWalker: Sendable {
    public let root: URL
    public let excludeGlobs: [String]
    public let respectGitignore: Bool
    public let includeHidden: Bool
    /// Follow symlinks to files and directories. Symlinked directories that resolve inside the
    /// root (or to an ancestor of it) are skipped, as are repeated targets, so loops cannot occur.
    public var followSymlinks: Bool = true

    public init(root: URL, excludeGlobs: [String] = [], respectGitignore: Bool = true, includeHidden: Bool = true) {
        self.root = root.standardizedFileURL
        self.excludeGlobs = excludeGlobs
        self.respectGitignore = respectGitignore
        self.includeHidden = includeHidden
    }

    public func walk() -> [WalkedFile] {
        walk(cancel: CancelFlag())
    }

    func walk(cancel: CancelFlag) -> [WalkedFile] {
        let raw = walkRaw(cancel: cancel, sorted: true)
        return parallelMap(raw) { $0.makeWalkedFile() }
    }

    /// Raw results (absolute path bytes and offset of the relative path), sorted.
    private func makeState(cancel: CancelFlag) -> WalkState {
        let matcher = IgnoreMatcher(root: root, extraPatterns: excludeGlobs, respectGitignore: respectGitignore)
        let rootPath = root.path(percentEncoded: false).trimmingTrailingSlashes()
        let state = WalkState(
            matcher: matcher, rootPath: rootPath, includeHidden: includeHidden,
            respectGitignore: respectGitignore, followSymlinks: followSymlinks, cancel: cancel)
        var rootBytes = Array(rootPath.utf8)
        if rootBytes == [UInt8(ascii: "/")] { rootBytes = [] }
        state.rootRealPath = realPath(rootPath) ?? rootPath
        let rootTask = DirTask(abs: rootBytes, repoRel: matcher.rootPrefix.dropLastSlash(), groups: matcher.baseGroups)
        state.push([.dir(rootTask)])
        return state
    }

    /// Walks and hands batches of files to `handler` on the walking threads as they are found,
    /// so per-file work (e.g. searching) overlaps with directory traversal.
    func walkStreaming(cancel: CancelFlag, workers: Int, handler: @escaping @Sendable ([RawFile]) -> Void) {
        let state = makeState(cancel: cancel)
        state.fileHandler = handler
        DispatchQueue.concurrentPerform(iterations: max(1, workers)) { _ in
            var unused: [RawFile] = []
            state.work(into: &unused)
        }
    }

    func walkRaw(cancel: CancelFlag, sorted: Bool) -> [RawFile] {
        let state = makeState(cancel: cancel)
        // Directory opens/reads contend in the kernel; on APFS throughput peaks around 4 threads
        // and drops beyond (measured on a 14-core M-series: 4 → 0.36 s, 8 → 0.44 s, 120k files).
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 4))
        let outputs = Mutex<[[RawFile]]>([])
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            var local: [RawFile] = []
            local.reserveCapacity(4096)
            state.work(into: &local)
            outputs.withLock { $0.append(local) }
        }
        let parts = outputs.withLock { $0 }
        if !sorted {
            var all: [RawFile] = []
            all.reserveCapacity(parts.reduce(0) { $0 + $1.count })
            for p in parts { all.append(contentsOf: p) }
            return all
        }
        // Sort each worker's part in parallel, then k-way merge.
        let sortedParts = parallelMap(parts, minCount: 2, chunkCount: parts.count) { p in p.sorted(by: RawFile.precedes) }
        var all: [RawFile] = []
        all.reserveCapacity(sortedParts.reduce(0) { $0 + $1.count })
        var heads = [Int](repeating: 0, count: sortedParts.count)
        while true {
            var best = -1
            for k in 0..<sortedParts.count where heads[k] < sortedParts[k].count {
                if best < 0 || RawFile.precedes(sortedParts[k][heads[k]], sortedParts[best][heads[best]]) { best = k }
            }
            if best < 0 { break }
            all.append(sortedParts[best][heads[best]])
            heads[best] += 1
        }
        return all
    }
}

struct RawFile: Sendable {
    /// Absolute path bytes.
    var path: [UInt8]
    /// Offset in `path` where the root-relative path begins.
    var relStart: Int

    var absolutePath: String { String(decoding: path, as: UTF8.self) }
    var relativePath: String { String(decoding: path[relStart...], as: UTF8.self) }

    /// Byte-order comparison of the root-relative paths.
    static func precedes(_ a: RawFile, _ b: RawFile) -> Bool {
        a.path.withUnsafeBufferPointer { pa in
            b.path.withUnsafeBufferPointer { pb in
                let la = pa.count - a.relStart
                let lb = pb.count - b.relStart
                let c = memcmp(pa.baseAddress! + a.relStart, pb.baseAddress! + b.relStart, min(la, lb))
                return c != 0 ? c < 0 : la < lb
            }
        }
    }

    func makeWalkedFile() -> WalkedFile {
        WalkedFile(url: URL(filePath: absolutePath, directoryHint: .notDirectory), relativePath: relativePath)
    }
}

enum WalkTask {
    case dir(DirTask)
    case files([RawFile])
}

struct DirTask {
    var abs: [UInt8]
    /// Repo-relative path of this directory (no trailing slash; empty for repo root).
    var repoRel: [UInt8]
    var groups: [RuleGroup]
    /// An already-open descriptor for the directory (opened with `openat` from the parent), or -1.
    var fd: Int32 = -1
}

extension Array where Element == UInt8 {
    func dropLastSlash() -> [UInt8] {
        if last == UInt8(ascii: "/") { return Array(dropLast()) }
        return self
    }
}

func realPath(_ p: String) -> String? {
    guard let r = Darwin.realpath(p, nil) else { return nil }
    defer { free(r) }
    return String(cString: r)
}

let direntNameOffset = MemoryLayout<dirent>.offset(of: \dirent.d_name)!

private struct DevIno: Hashable {
    var dev: Int32
    var ino: UInt64
}

/// Shared mutable state of one walk. An NSCondition protects the work stack; everything else is
/// immutable, atomic or individually locked.
final class WalkState: @unchecked Sendable {
    let matcher: IgnoreMatcher
    let rootPath: String
    var rootRealPath: String = ""
    let includeHidden: Bool
    let respectGitignore: Bool
    let followSymlinks: Bool
    let cancel: CancelFlag
    let rootRelOffset: Int

    private let cond = NSCondition()
    private var stack: [WalkTask] = []
    /// When set, files are handed over in batches instead of being collected.
    var fileHandler: (@Sendable ([RawFile]) -> Void)?
    static let fileBatchSize = 32
    private var active = 0
    private let visitedLinks = Mutex<Set<DevIno>>([])
    /// Directory descriptors held open for pending tasks, bounded by `fdBudget`.
    private let openFds = Atomic<Int>(0)
    private let fdBudget: Int

    init(matcher: IgnoreMatcher, rootPath: String, includeHidden: Bool, respectGitignore: Bool,
         followSymlinks: Bool, cancel: CancelFlag) {
        self.matcher = matcher
        self.rootPath = rootPath
        self.includeHidden = includeHidden
        self.respectGitignore = respectGitignore
        self.followSymlinks = followSymlinks
        self.cancel = cancel
        self.rootRelOffset = matcher.rootPrefix.count
        var lim = rlimit()
        getrlimit(RLIMIT_NOFILE, &lim)
        let soft = lim.rlim_cur > 1_000_000 ? 10240 : Int(lim.rlim_cur)
        fdBudget = max(0, min(1024, soft / 4))
    }

    func push(_ tasks: [WalkTask]) {
        cond.lock()
        stack.append(contentsOf: tasks)
        cond.unlock()
    }

    private func release(_ t: DirTask) {
        if t.fd >= 0 {
            close(t.fd)
            openFds.subtract(1, ordering: .relaxed)
        }
    }

    func work(into out: inout [RawFile]) {
        var newDirs: [DirTask] = []
        var newFiles: [RawFile] = []
        var share: [WalkTask] = []
        let handler = fileHandler
        cond.lock()
        while true {
            guard let first = stack.popLast() else {
                if active == 0 {
                    cond.unlock()
                    return
                }
                cond.wait()
                continue
            }
            active += 1
            cond.unlock()
            var current: WalkTask? = first
            while let task = current {
                current = nil
                switch task {
                case .files(let batch):
                    if !cancel.isCancelled { handler?(batch) }
                case .dir(let d):
                    newDirs.removeAll(keepingCapacity: true)
                    newFiles.removeAll(keepingCapacity: true)
                    process(d, files: &newFiles, dirs: &newDirs)
                    // Keep one subdirectory for this thread (depth-first); share the rest.
                    let mine = newDirs.popLast()
                    share.removeAll(keepingCapacity: true)
                    for nd in newDirs { share.append(.dir(nd)) }
                    var localBatch: [RawFile] = []
                    if let handler, !newFiles.isEmpty {
                        _ = handler
                        var i = 0
                        let bs = WalkState.fileBatchSize
                        while i < newFiles.count {
                            let batch = Array(newFiles[i..<min(newFiles.count, i + bs)])
                            if i == 0 { localBatch = batch } else { share.append(.files(batch)) }
                            i += bs
                        }
                    } else {
                        out.append(contentsOf: newFiles)
                    }
                    if !share.isEmpty {
                        cond.lock()
                        stack.append(contentsOf: share)
                        if share.count == 1 { cond.signal() } else { cond.broadcast() }
                        cond.unlock()
                    }
                    if !localBatch.isEmpty, !cancel.isCancelled { handler?(localBatch) }
                    if let mine { current = .dir(mine) }
                }
            }
            cond.lock()
            active -= 1
            if stack.isEmpty && active == 0 { cond.broadcast() }
        }
    }

    private struct Entry {
        var name: [UInt8]
        var isDir: Bool
        /// Followed symlink to a directory: open by path rather than `openat`.
        var viaLink: Bool
    }

    private func openPath(_ abs: [UInt8]) -> Int32 {
        var pathC = abs
        if pathC.isEmpty { pathC = [UInt8(ascii: "/")] }
        pathC.append(0)
        return pathC.withUnsafeBufferPointer {
            open(UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
    }

    func process(_ task: DirTask, files: inout [RawFile], dirs: inout [DirTask]) {
        if cancel.isCancelled {
            release(task)
            return
        }
        var fd = task.fd
        let heldBudget = fd >= 0
        if fd < 0 {
            fd = openPath(task.abs)
            if fd < 0 { return }
        }
        guard let dir = fdopendir(fd) else {
            close(fd)
            if heldBudget { openFds.subtract(1, ordering: .relaxed) }
            return
        }
        defer {
            closedir(dir)  // closes fd
            if heldBudget { openFds.subtract(1, ordering: .relaxed) }
        }

        var entries: [Entry] = []
        var hasGitignore = false
        while let ent = readdir(dir) {
            let nameLen = Int(ent.pointee.d_namlen)
            let type = ent.pointee.d_type
            // d_name lives in the dirent buffer owned by `dir`, valid until the next readdir.
            let namePtr = (UnsafeRawPointer(ent) + direntNameOffset).assumingMemoryBound(to: UInt8.self)
            let nameBuf = UnsafeBufferPointer(start: namePtr, count: nameLen)
            if nameLen == 0 { continue }
            if nameBuf[0] == UInt8(ascii: ".") {
                if nameLen == 1 || (nameLen == 2 && nameBuf[1] == UInt8(ascii: ".")) { continue }
                if nameLen == 4 && nameBuf.elementsEqual(gitName) { continue }
                if nameLen == 10 && nameBuf.elementsEqual(gitignoreName) { hasGitignore = true }
                if !includeHidden { continue }
            }
            var isDir: Bool
            var viaLink = false
            switch Int32(type) {
            case DT_DIR: isDir = true
            case DT_REG: isDir = false
            case DT_LNK:
                guard followSymlinks, let d = resolveLink(fd, task.abs, nameBuf) else { continue }
                isDir = d
                viaLink = true
            case DT_UNKNOWN:
                var st = stat()
                let name = Array(nameBuf) + [0]
                let r = name.withUnsafeBufferPointer {
                    fstatat(fd, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), &st, AT_SYMLINK_NOFOLLOW)
                }
                if r != 0 { continue }
                let fmt = st.st_mode & S_IFMT
                if fmt == S_IFDIR { isDir = true }
                else if fmt == S_IFREG { isDir = false }
                else if fmt == S_IFLNK, followSymlinks, let d = resolveLink(fd, task.abs, nameBuf) { isDir = d; viaLink = true }
                else { continue }
            default:
                continue  // sockets, fifos, devices
            }
            entries.append(Entry(name: Array(nameBuf), isDir: isDir, viaLink: viaLink))
        }

        var groups = task.groups
        if hasGitignore, respectGitignore, task.repoRel.count > matcher.rootPrefix.dropLastSlash().count {
            // (The root's own .gitignore is already part of the base groups.)
            let base = task.repoRel + [UInt8(ascii: "/")]
            let file = String(decoding: task.abs + Array("/.gitignore".utf8), as: UTF8.self)
            if let g = RuleGroup.load(file: file, base: base) { groups.append(g) }
        }

        var rel = task.repoRel
        if !rel.isEmpty { rel.append(UInt8(ascii: "/")) }
        let relBase = rel.count
        let checkIgnore = !groups.isEmpty || matcher.extras != nil
        for e in entries {
            rel.removeSubrange(relBase...)
            rel.append(contentsOf: e.name)
            if checkIgnore {
                let ignored = rel.withUnsafeBufferPointer { buf in
                    matcher.decide(groups, repoRelative: buf, basenameStart: relBase, isDirectory: e.isDir)
                }
                if ignored { continue }
            }
            var abs = task.abs
            abs.append(UInt8(ascii: "/"))
            abs.append(contentsOf: e.name)
            if e.isDir {
                var child = DirTask(abs: abs, repoRel: rel, groups: groups)
                if !e.viaLink, openFds.load(ordering: .relaxed) < fdBudget {
                    let name = e.name + [0]
                    let cfd = name.withUnsafeBufferPointer {
                        openat(fd, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self),
                               O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    }
                    if cfd >= 0 {
                        openFds.add(1, ordering: .relaxed)
                        child.fd = cfd
                    }
                }
                dirs.append(child)
            } else {
                // relStart: offset of the root-relative path within abs.
                let rootRelLen = rel.count - rootRelOffset
                files.append(RawFile(path: abs, relStart: abs.count - rootRelLen))
            }
        }
    }

    private let gitName: [UInt8] = Array(".git".utf8)
    private let gitignoreName: [UInt8] = Array(".gitignore".utf8)

    /// Resolves a symlink. Returns true for a directory to descend into, false for a regular
    /// file to list, nil to skip. Links whose target is inside the root are skipped (the target
    /// is listed under its real path, so following would only duplicate it); links to ancestors
    /// of the root and repeated targets are skipped to prevent loops.
    private func resolveLink(_ dirFd: Int32, _ dir: [UInt8], _ name: UnsafeBufferPointer<UInt8>) -> Bool? {
        let nameC = Array(name) + [0]
        // Cheap check first: a relative target without `..` stays inside this directory.
        var target = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let tlen = nameC.withUnsafeBufferPointer { n in
            target.withUnsafeMutableBufferPointer { t in
                readlinkat(dirFd, UnsafeRawPointer(n.baseAddress!).assumingMemoryBound(to: CChar.self),
                           UnsafeMutableRawPointer(t.baseAddress!).assumingMemoryBound(to: CChar.self), Int(PATH_MAX))
            }
        }
        if tlen <= 0 { return nil }
        let t = target[0..<tlen]
        if t.first != UInt8(ascii: "/") {
            let comps = t.split(separator: UInt8(ascii: "/"))
            if !comps.contains(where: { $0.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")]) }) {
                return nil
            }
        }
        var st = stat()
        let r = nameC.withUnsafeBufferPointer {
            fstatat(dirFd, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), &st, 0)
        }
        if r != 0 { return nil }
        let fmt = st.st_mode & S_IFMT
        guard fmt == S_IFREG || fmt == S_IFDIR else { return nil }
        let path = String(decoding: dir + [UInt8(ascii: "/")] + Array(name), as: UTF8.self)
        guard let real = realPath(path) else { return nil }
        let rootReal = rootRealPath
        if real == rootReal || real.hasPrefix(rootReal + "/") { return nil }  // inside: duplicate
        if fmt == S_IFREG { return false }
        if rootReal.hasPrefix(real + "/") || real == "/" { return nil }  // ancestor: loop
        let key = DevIno(dev: st.st_dev, ino: st.st_ino)
        let inserted = visitedLinks.withLock { $0.insert(key).inserted }
        return inserted ? true : nil
    }
}

/// Maps in parallel chunks, preserving order.
func parallelMap<T: Sendable, U: Sendable>(
    _ input: [T], minCount: Int = 2048, chunkCount: Int? = nil, _ transform: @Sendable (T) -> U
) -> [U] {
    let n = input.count
    if n < minCount { return input.map(transform) }
    let chunks = chunkCount ?? min(64, max(1, ProcessInfo.processInfo.activeProcessorCount * 4))
    let size = (n + chunks - 1) / chunks
    let results = Mutex<[Int: [U]]>([:])
    DispatchQueue.concurrentPerform(iterations: chunks) { c in
        let lo = c * size
        let hi = min(n, lo + size)
        guard lo < hi else { return }
        var part: [U] = []
        part.reserveCapacity(hi - lo)
        for i in lo..<hi { part.append(transform(input[i])) }
        results.withLock { $0[c] = part }
    }
    let dict = results.withLock { $0 }
    var out: [U] = []
    out.reserveCapacity(n)
    for c in 0..<chunks { if let p = dict[c] { out.append(contentsOf: p) } }
    return out
}
