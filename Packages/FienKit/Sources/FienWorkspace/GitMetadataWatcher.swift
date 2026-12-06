import CoreServices
import Foundation

/// Watches a repository's git directories when they lie outside the opened folder (a subfolder
/// of a repository was opened, or the folder is a linked worktree whose `.git` is a file
/// pointing elsewhere). The folder's own `FileTree` stream only sees `.git/...` inside the
/// folder, so commits, checkouts and staging would otherwise never refresh status or gutters.
final class GitMetadataWatcher: @unchecked Sendable {   // `stream` is guarded by `lock`
    /// Watched directories (absolute, without trailing slash).
    let directories: [String]
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    init?(directories: [URL], onChange: @escaping @Sendable () -> Void) {
        let dirs = directories.map { $0.standardizedFileURL.path.trimmingTrailingSlash }
        guard !dirs.isEmpty else { return nil }
        // FSEvents reports real paths (`/private/var/...`), while Foundation's symlink
        // resolution keeps `/var/...`: match both spellings.
        var spellings: [String] = []
        for d in dirs {
            for p in [d, Self.realPath(d)] where !spellings.contains(p) { spellings.append(p) }
        }
        self.directories = spellings
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        guard let s = FSEventStreamCreate(nil, gitMetadataEventsCallback, &ctx, dirs as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { return nil }
        FSEventStreamSetDispatchQueue(s, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(s)
        lock.lock(); stream = s; lock.unlock()
    }

    deinit { stop() }

    static func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r).trimmingTrailingSlash
    }

    func stop() {
        lock.lock(); let s = stream; stream = nil; lock.unlock()
        guard let s else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
    }

    /// Whether `path` (an event path) can change status or HEAD: HEAD, index, refs, packed-refs
    /// or MERGE_HEAD directly in one of the watched git directories (lock files are transient).
    static func isRelevant(_ path: String, in directories: [String]) -> Bool {
        if path.hasSuffix(".lock") { return false }
        for d in directories where path.hasPrefix(d + "/") {
            let rel = String(path.dropFirst(d.count + 1))
            if rel == "HEAD" || rel == "index" || rel == "packed-refs" || rel == "MERGE_HEAD" || rel.hasPrefix("refs/") {
                return true
            }
        }
        return false
    }

    fileprivate func handle(_ paths: [String], rescan: Bool) {
        if rescan || paths.contains(where: { Self.isRelevant($0, in: directories) }) { onChange() }
    }
}

private func gitMetadataEventsCallback(_ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
                                       _ pathsPtr: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
                                       _ ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let watcher = Unmanaged<GitMetadataWatcher>.fromOpaque(info).takeUnretainedValue()
    let cfPaths = unsafeBitCast(pathsPtr, to: NSArray.self)
    var paths: [String] = []
    var rescan = false
    for i in 0..<count {
        if flags[i] & FileEventClassifier.rescanFlags != 0 { rescan = true }
        if let p = cfPaths[i] as? String { paths.append(p) }
    }
    watcher.handle(paths, rescan: rescan)
}
