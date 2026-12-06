import Foundation

/// Working-tree status of a single path, as shown in the sidebar.
public enum GitFileStatus: String, Sendable {
    case modified, added, deleted, renamed, untracked, conflicted, ignored
}

/// A git working tree. All git work happens off the caller's thread.
public actor GitRepository {
    /// Absolute, symlink-resolved working tree root (`git rev-parse --show-toplevel`).
    public nonisolated let root: URL

    init(root: URL) {
        self.root = root
    }

    /// Finds the enclosing repo for a file or folder; nil if not in a repo (or git is unavailable).
    public static func discover(at url: URL) async -> GitRepository? {
        let fm = FileManager.default
        var dir = url.standardizedFileURL
        var isDir: ObjCBool = false
        // Walk up until we hit an existing directory (the file may be new / deleted).
        while !(fm.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue) {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        guard let out = try? await GitRunner.run(["rev-parse", "--show-toplevel"], in: dir),
              out.status == 0 else { return nil }
        let path = out.stdoutString.trimmingCharacters(in: .newlines)
        guard !path.isEmpty else { return nil }
        return GitRepository(root: URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath())
    }

    /// Status of changed paths. Keys are paths relative to `root` using `/` separators.
    /// Renamed entries are keyed by their new path. Ignored files are not listed.
    public func status() async throws -> [String: GitFileStatus] {
        let out = try await GitRunner.runChecked(
            ["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: root)
        return Self.parsePorcelainZ(out.stdout)
    }

    /// `status()` plus entries for every ancestor directory of a changed path, aggregated with
    /// precedence conflicted > modified > added > untracked (deleted/renamed count as modified).
    public func statusIncludingParents() async throws -> [String: GitFileStatus] {
        let base = try await status()
        return Self.addingParents(base)
    }

    /// Current branch name, the short SHA when HEAD is detached, or nil (not a repo / git failure).
    public func currentBranch() async -> String? {
        if let out = try? await GitRunner.run(["symbolic-ref", "--short", "-q", "HEAD"], in: root),
           out.status == 0 {
            let name = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        if let out = try? await GitRunner.run(["rev-parse", "--short", "HEAD"], in: root),
           out.status == 0 {
            let sha = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sha.isEmpty { return sha }
        }
        return nil
    }

    /// HEAD commit and branch. Read straight from `.git` files (no process) when possible;
    /// falls back to git for unusual layouts (e.g. reftable).
    public struct HeadState: Sendable, Equatable {
        /// Full commit id at HEAD; nil for an unborn branch (no commits yet).
        public var oid: String?
        /// Branch name, or the short SHA when detached.
        public var branch: String?
        public init(oid: String?, branch: String?) { self.oid = oid; self.branch = branch }
    }

    public func headState() async -> HeadState {
        if let s = Self.readHeadFromFiles(root: root) { return s }
        let branch = await currentBranch()
        var oid: String?
        if let out = try? await GitRunner.run(["rev-parse", "-q", "--verify", "HEAD"], in: root), out.status == 0 {
            let v = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { oid = v }
        }
        return HeadState(oid: oid, branch: branch)
    }

    /// Parses `.git/HEAD` and the ref it points to (loose ref or packed-refs). nil when the
    /// layout isn't understood.
    static func readHeadFromFiles(root: URL) -> HeadState? {
        func read(_ path: String) -> String? {
            (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let rootPath = root.path
        let dotGit = rootPath + "/.git"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) else { return nil }
        var gitDir = dotGit
        if !isDir.boolValue {
            guard let txt = read(dotGit), txt.hasPrefix("gitdir:") else { return nil }
            let p = txt.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = p.hasPrefix("/") ? p : rootPath + "/" + p
        }
        var commonDir = gitDir
        if let c = read(gitDir + "/commondir"), !c.isEmpty {
            commonDir = c.hasPrefix("/") ? c : gitDir + "/" + c
        }
        guard let head = read(gitDir + "/HEAD"), !head.isEmpty else { return nil }
        guard head.hasPrefix("ref:") else {
            guard head.count >= 40, head.allSatisfy(\.isHexDigit) else { return nil }
            return HeadState(oid: head, branch: String(head.prefix(7)))
        }
        let ref = head.dropFirst(4).trimmingCharacters(in: .whitespaces)
        if FileManager.default.fileExists(atPath: commonDir + "/reftable") { return nil }
        let branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
        for dir in [gitDir, commonDir] {
            if let oid = read(dir + "/" + ref), !oid.isEmpty, oid.allSatisfy(\.isHexDigit) {
                return HeadState(oid: oid, branch: branch)
            }
        }
        if let packed = read(commonDir + "/packed-refs") {
            for line in packed.split(separator: "\n") where !line.hasPrefix("#") && !line.hasPrefix("^") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2, parts[1] == ref { return HeadState(oid: String(parts[0]), branch: branch) }
            }
        }
        return HeadState(oid: nil, branch: branch)   // unborn branch
    }

    /// Content of `relativePath` at HEAD (UTF-8, lossy). nil if the path is not in HEAD
    /// (new file, or no commits yet). Throws only if git can't be run.
    public func headContent(relativePath: String) async throws -> String? {
        var path = relativePath
        while path.hasPrefix("/") { path.removeFirst() }
        let out = try await GitRunner.run(["show", "--no-textconv", "HEAD:\(path)"], in: root)
        guard out.status == 0 else { return nil }
        return String(decoding: out.stdout, as: UTF8.self)
    }

    /// Path of `url` relative to `root`, or nil if outside the working tree.
    public nonisolated func relativePath(for url: URL) -> String? {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let full = url.standardizedFileURL.resolvingSymlinksInPath().path
        if full + "/" == rootPath { return "" }
        guard full.hasPrefix(rootPath) else { return nil }
        return String(full.dropFirst(rootPath.count))
    }

    // MARK: - Parsing (internal for tests)

    static func parsePorcelainZ(_ data: Data) -> [String: GitFileStatus] {
        var result: [String: GitFileStatus] = [:]
        let fields = data.split(separator: 0, omittingEmptySubsequences: true)
        var i = 0
        while i < fields.count {
            let field = fields[i]
            i += 1
            guard field.count >= 4 else { continue }
            let bytes = Array(field)
            let x = Character(UnicodeScalar(bytes[0]))
            let y = Character(UnicodeScalar(bytes[1]))
            let path = String(decoding: bytes[3...], as: UTF8.self)
            // Renames/copies carry the original path in the following field.
            if x == "R" || x == "C" || y == "R" || y == "C" {
                i += 1
            }
            if let st = classify(x: x, y: y) {
                result[path] = st
            }
        }
        return result
    }

    static func classify(x: Character, y: Character) -> GitFileStatus? {
        switch (x, y) {
        case ("?", "?"): return .untracked
        case ("!", "!"): return .ignored
        case ("D", "D"), ("A", "U"), ("U", "D"), ("U", "A"), ("D", "U"), ("A", "A"), ("U", "U"):
            return .conflicted
        default: break
        }
        if x == "R" || y == "R" { return .renamed }
        if x == "C" || y == "C" { return .added }
        if y == "D" || x == "D" { return .deleted }
        if x == "A" { return .added }
        if x == " " && y == "A" { return .added } // intent-to-add
        if x == " " && y == " " { return nil }
        return .modified
    }

    private static func rank(_ s: GitFileStatus) -> Int {
        switch s {
        case .conflicted: return 4
        case .modified, .deleted, .renamed: return 3
        case .added: return 2
        case .untracked: return 1
        case .ignored: return 0
        }
    }

    private static func parentStatus(_ s: GitFileStatus) -> GitFileStatus? {
        switch s {
        case .conflicted: return .conflicted
        case .modified, .deleted, .renamed: return .modified
        case .added: return .added
        case .untracked: return .untracked
        case .ignored: return nil
        }
    }

    static func addingParents(_ base: [String: GitFileStatus]) -> [String: GitFileStatus] {
        var result = base
        var dirs: [String: GitFileStatus] = [:]
        for (path, st) in base {
            guard let ps = parentStatus(st) else { continue }
            var p = Substring(path)
            if p.hasSuffix("/") { p = p.dropLast() }
            while let slash = p.lastIndex(of: "/") {
                p = p[..<slash]
                let key = String(p)
                if let existing = dirs[key], rank(existing) >= rank(ps) { continue }
                dirs[key] = ps
            }
        }
        for (k, v) in dirs where result[k] == nil { result[k] = v }
        return result
    }
}
