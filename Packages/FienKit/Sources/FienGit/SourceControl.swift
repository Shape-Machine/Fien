import Foundation

// Everyday source control on top of the git CLI: status with staged/unstaged split, staging,
// commits, branches, fetch/pull/push and file history.

/// One changed path in one area of the repository.
public struct GitChange: Sendable, Hashable, Identifiable {
    public enum Area: String, Sendable, Hashable {
        /// Differs between HEAD and the index.
        case staged
        /// Differs between the index and the working tree.
        case unstaged
        /// Not tracked by git.
        case untracked
        /// Unmerged (a merge, rebase or cherry-pick stopped on it).
        case conflicted
    }

    /// Path relative to the repository root, `/`-separated.
    public var path: String
    /// The path before a rename (staged renames only).
    public var originalPath: String?
    public var area: Area
    /// Status letter for the area: M, A, D, R, C, T (type change), U (conflict) or ? (untracked).
    public var code: Character

    public init(path: String, originalPath: String? = nil, area: Area, code: Character) {
        self.path = path
        self.originalPath = originalPath
        self.area = area
        self.code = code
    }

    public var id: String { "\(area.rawValue)|\(path)" }
    public var fileName: String { (path as NSString).lastPathComponent }
    /// The folder part of the path ("" at the root).
    public var directory: String {
        let d = (path as NSString).deletingLastPathComponent
        return d
    }
}

/// Everything the Changes view shows for one repository.
public struct GitStatusSnapshot: Sendable, Equatable {
    /// Branch name; nil when HEAD is detached.
    public var branch: String?
    /// Full commit id at HEAD; nil before the first commit.
    public var oid: String?
    /// The upstream branch (e.g. `origin/main`), if one is configured.
    public var upstream: String?
    /// Commits on HEAD not on the upstream / on the upstream not on HEAD.
    public var ahead = 0
    public var behind = 0
    public var changes: [GitChange] = []

    public init() {}

    public var staged: [GitChange] { changes.filter { $0.area == .staged } }
    /// Unstaged, untracked and conflicted changes (the "Changes" list).
    public var unstaged: [GitChange] { changes.filter { $0.area != .staged } }
    /// What the status bar shows: the branch, or the short commit when detached.
    public var headLabel: String {
        if let branch { return branch }
        if let oid { return String(oid.prefix(7)) }
        return "No commits"
    }

    /// The branch name, or the short commit when detached (nil before the first commit on a
    /// detached HEAD): what `GitRepository.headState()` reports.
    public var headState: GitRepository.HeadState {
        GitRepository.HeadState(oid: oid, branch: branch ?? oid.map { String($0.prefix(7)) })
    }

    /// Sidebar status per changed path (as `GitRepository.status()` reports it), derived from
    /// the staged/unstaged split so one `git status` run serves both.
    public var fileStatuses: [String: GitFileStatus] {
        var xy: [String: (x: Character, y: Character)] = [:]
        var result: [String: GitFileStatus] = [:]
        for c in changes {
            switch c.area {
            case .staged: xy[c.path, default: (" ", " ")].x = c.code
            case .unstaged: xy[c.path, default: (" ", " ")].y = c.code
            case .untracked: result[c.path] = .untracked
            case .conflicted: result[c.path] = .conflicted
            }
        }
        for (path, v) in xy where result[path] == nil {
            if let st = GitRepository.classify(x: v.x, y: v.y) { result[path] = st }
        }
        return result
    }

    /// `fileStatuses` plus aggregated entries for every ancestor directory
    /// (as `GitRepository.statusIncludingParents()`).
    public var fileStatusesIncludingParents: [String: GitFileStatus] {
        GitRepository.addingParents(fileStatuses)
    }
}

/// A local or remote-tracking branch.
public struct GitBranch: Sendable, Hashable, Identifiable {
    /// Short name: `main`, or `origin/main` for a remote branch.
    public var name: String
    public var isRemote: Bool
    public var isCurrent: Bool
    /// Upstream of a local branch (`origin/main`), if any.
    public var upstream: String?
    public var committerDate: Date?

    public init(name: String, isRemote: Bool, isCurrent: Bool, upstream: String? = nil, committerDate: Date? = nil) {
        self.name = name
        self.isRemote = isRemote
        self.isCurrent = isCurrent
        self.upstream = upstream
        self.committerDate = committerDate
    }

    public var id: String { (isRemote ? "remote/" : "local/") + name }
    /// For a remote branch, the local name it would track (`origin/feature/x` → `feature/x`).
    public var localName: String {
        guard isRemote, let slash = name.firstIndex(of: "/") else { return name }
        return String(name[name.index(after: slash)...])
    }
}

/// A commit that touched a file.
public struct GitFileCommit: Sendable, Hashable, Identifiable {
    public var oid: String
    public var shortOID: String
    public var author: String
    public var date: Date
    public var subject: String
    /// The file's path in this commit (it may have been renamed later).
    public var path: String
    /// The file's path in the parent commit, when this commit renamed it.
    public var previousPath: String?
    public var id: String { oid }
}

/// A git command failed: the message is git's own (stderr, or stdout when stderr is empty).
public struct GitCommandError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }

    /// Local changes would be overwritten by a checkout.
    public var blocksCheckout: Bool {
        message.contains("would be overwritten by checkout") || message.contains("Please commit your changes or stash them")
    }
}

extension GitRepository {
    /// Network operations without hooks (fetch) may legitimately take a while.
    public static let networkTimeout: TimeInterval = 180
    /// Commands that run hooks (commit, push, pull/merge, checkout) have no time limit: a
    /// pre-commit hook running a test suite can take minutes. They stop when the calling task
    /// is cancelled (see `GitCoordinator.cancelAction()`).
    public static let hookTimeout: TimeInterval? = nil

    // MARK: Status

    /// Branch, upstream, ahead/behind and every change, split into staged and unstaged areas.
    public func snapshot() async throws -> GitStatusSnapshot {
        let out = try await GitRunner.runChecked(
            ["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all"], in: root)
        return Self.parsePorcelainV2(out.stdout)
    }

    static func parsePorcelainV2(_ data: Data) -> GitStatusSnapshot {
        var snap = GitStatusSnapshot()
        let fields = data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        var i = 0
        func xy(_ s: Substring) -> (Character, Character) {
            let a = Array(s)
            return (a.count > 0 ? a[0] : ".", a.count > 1 ? a[1] : ".")
        }
        while i < fields.count {
            let line = fields[i]
            i += 1
            if line.hasPrefix("# ") {
                let parts = line.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                switch parts[0] {
                case "branch.oid": snap.oid = parts[1] == "(initial)" ? nil : parts[1]
                case "branch.head": snap.branch = parts[1] == "(detached)" ? nil : parts[1]
                case "branch.upstream": snap.upstream = parts[1]
                case "branch.ab":
                    for v in parts[1].split(separator: " ") {
                        if v.hasPrefix("+") { snap.ahead = Int(v.dropFirst()) ?? 0 }
                        if v.hasPrefix("-") { snap.behind = Int(v.dropFirst()) ?? 0 }
                    }
                default: break
                }
                continue
            }
            let kind = line.first
            switch kind {
            case "1", "2":
                // 1 XY sub mH mI mW hH hI path  |  2 XY sub mH mI mW hH hI Xscore path, then origPath
                let count = kind == "1" ? 9 : 10
                let parts = line.split(separator: " ", maxSplits: count - 1, omittingEmptySubsequences: false)
                guard parts.count == count else { continue }
                let path = String(parts[count - 1])
                var orig: String?
                if kind == "2", i < fields.count { orig = fields[i]; i += 1 }
                let (x, y) = xy(parts[1])
                if x != "." { snap.changes.append(GitChange(path: path, originalPath: orig, area: .staged, code: x)) }
                if y != "." { snap.changes.append(GitChange(path: path, area: .unstaged, code: y)) }
            case "u":
                let parts = line.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard parts.count == 11 else { continue }
                snap.changes.append(GitChange(path: String(parts[10]), area: .conflicted, code: "U"))
            case "?":
                snap.changes.append(GitChange(path: String(line.dropFirst(2)), area: .untracked, code: "?"))
            default:
                break
            }
        }
        snap.changes = Self.sortedChanges(snap.changes)
        return snap
    }

    static func sortedChanges(_ c: [GitChange]) -> [GitChange] {
        c.sorted { a, b in
            if a.area != b.area { return a.area.rawValue < b.area.rawValue }
            return a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
    }

    // MARK: Staging

    /// Stages whole paths (new, modified and deleted files alike).
    public func stage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await serialized { try await self.git(["add", "-A", "--"] + paths) }
    }

    /// Unstages whole paths, keeping working tree changes.
    public func unstage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await serialized { try await self.unstageNow(paths) }
    }

    /// `unstage(_:)` without queueing (for use inside a serialized operation).
    func unstageNow(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        if await hasHead() {
            try await git(["restore", "--staged", "--"] + paths)
        } else {
            // Before the first commit there is nothing to restore from: drop them from the index.
            try await git(["rm", "--cached", "-r", "-q", "--"] + paths)
        }
    }

    /// Throws away working tree changes: tracked paths go back to their staged (index) version,
    /// untracked files are deleted. This cannot be undone.
    public func discard(tracked: [String], untracked: [String]) async throws {
        guard !tracked.isEmpty || !untracked.isEmpty else { return }
        try await serialized {
            if !tracked.isEmpty { try await self.git(["restore", "--worktree", "--"] + tracked) }
            if !untracked.isEmpty { try await self.git(["clean", "-f", "-q", "--"] + untracked) }
        }
    }

    // MARK: Contents

    /// A file's content at a revision: `HEAD`, a commit id, or nil for the staged (index) version.
    /// Returns nil when the file doesn't exist there.
    public func content(of path: String, at revision: String?) async throws -> String? {
        guard let data = try await contentData(of: path, at: revision) else { return nil }
        guard let s = String(data: data, encoding: .utf8) else {
            throw GitCommandError("\((path as NSString).lastPathComponent) isn't UTF-8 text: stage or revert it as a whole file.")
        }
        return s
    }

    /// The raw bytes of `path` at `revision` (nil = the index), or nil when it isn't there.
    public func contentData(of path: String, at revision: String?) async throws -> Data? {
        let spec = (revision ?? "") + ":" + path
        // cat-file prints the raw blob (`git show` can run textconv filters).
        let out = try await GitRunner.run(["cat-file", "blob", spec], in: root)
        guard out.status == 0 else { return nil }
        return out.stdout
    }

    /// The file's mode in the index (`100644`, `100755`, `120000`), or nil when not staged.
    public func indexMode(of path: String) async throws -> String? {
        let out = try await GitRunner.runChecked(["ls-files", "-s", "--", path], in: root)
        guard let first = out.stdoutString.split(separator: "\n").first else { return nil }
        return first.split(separator: " ").first.map(String.init)
    }

    /// Replaces the staged content of `path` without touching the working tree.
    public func writeIndex(_ text: String, for path: String, mode: String? = nil) async throws {
        let hash = try await GitRunner.runChecked(["hash-object", "-w", "--stdin", "--path=\(path)"], in: root,
                                                  input: Data(text.utf8))
        let oid = hash.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oid.isEmpty else { throw GitCommandError("git hash-object returned no object id") }
        let m: String
        if let mode { m = mode } else { m = try await indexMode(of: path) ?? "100644" }
        try await git(["update-index", "--add", "--cacheinfo", "\(m),\(oid),\(path)"])
    }

    // MARK: Commits

    /// Commits the staged changes. `amend` replaces the last commit (message and content).
    /// The message is kept as written apart from surrounding blank lines and trailing spaces:
    /// lines starting with `#` (`#123 Fix crash`) are not comments here, since the message
    /// never comes from git's editor template.
    @discardableResult
    public func commit(message: String, amend: Bool = false) async throws -> String {
        var args = ["commit", "--cleanup=whitespace", "-F", "-"]
        if amend { args.append("--amend") }
        let commitArgs = args
        try await serialized { try await self.git(commitArgs, input: Data(message.utf8), timeout: Self.hookTimeout) }
        let out = try await GitRunner.runChecked(["rev-parse", "HEAD"], in: root)
        return out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The last commit's full message (for Amend), or nil before the first commit.
    public func lastCommitMessage() async -> String? {
        guard let out = try? await GitRunner.run(["log", "-1", "--format=%B"], in: root), out.status == 0 else { return nil }
        let m = out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? nil : m
    }

    func hasHead() async -> Bool {
        guard let out = try? await GitRunner.run(["rev-parse", "-q", "--verify", "HEAD"], in: root) else { return false }
        return out.status == 0
    }

    // MARK: Branches

    /// Local branches (most recently committed first), then remote-tracking branches.
    public func branches() async throws -> [GitBranch] {
        let format = "%(refname)%00%(refname:short)%00%(upstream:short)%00%(committerdate:unix)%00%(HEAD)"
        let out = try await GitRunner.runChecked(
            ["for-each-ref", "--sort=-committerdate", "--format=\(format)", "refs/heads", "refs/remotes"], in: root)
        return Self.parseBranches(out.stdoutString)
    }

    static func parseBranches(_ text: String) -> [GitBranch] {
        var local: [GitBranch] = [], remote: [GitBranch] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5 else { continue }
            let isRemote = f[0].hasPrefix("refs/remotes/")
            if isRemote && f[0].hasSuffix("/HEAD") { continue }   // origin/HEAD is an alias
            let date = Double(f[3]).map { Date(timeIntervalSince1970: $0) }
            let b = GitBranch(name: f[1], isRemote: isRemote, isCurrent: f[4] == "*",
                              upstream: f[2].isEmpty ? nil : f[2], committerDate: date)
            if isRemote { remote.append(b) } else { local.append(b) }
        }
        return local + remote
    }

    /// Switches to a branch. A remote branch is checked out as a new local branch tracking it
    /// (or the existing local branch of that name).
    public func switchTo(_ branch: GitBranch) async throws {
        try await serialized { try await self.switchToNow(branch) }
    }

    private func switchToNow(_ branch: GitBranch) async throws {
        if branch.isRemote {
            let local = branch.localName
            let exists = (try? await GitRunner.run(["rev-parse", "-q", "--verify", "refs/heads/\(local)"], in: root))?.status == 0
            if exists { try await git(["switch", local], timeout: Self.hookTimeout) }
            else { try await git(["switch", "--track", branch.name], timeout: Self.hookTimeout) }
        } else {
            try await git(["switch", branch.name], timeout: Self.hookTimeout)
        }
    }

    /// Creates a branch from HEAD (or `start`) and switches to it.
    public func createBranch(_ name: String, from start: String? = nil) async throws {
        var args = ["switch", "-c", name]
        if let start { args.append(start) }
        let switchArgs = args
        try await serialized { try await self.git(switchArgs, timeout: Self.hookTimeout) }
    }

    /// Whether `name` is a valid new branch name.
    public func isValidBranchName(_ name: String) async -> Bool {
        guard !name.isEmpty else { return false }
        return (try? await GitRunner.run(["check-ref-format", "--branch", name], in: root))?.status == 0
    }

    /// Stashes all local changes (including untracked files).
    public func stash(message: String) async throws {
        try await serialized { try await self.git(["stash", "push", "--include-untracked", "-m", message]) }
    }

    // MARK: Sync

    public func fetch() async throws {
        try await git(["fetch", "--prune"], timeout: Self.networkTimeout)
    }

    public func pull() async throws {
        try await serialized { try await self.git(["pull"], timeout: Self.hookTimeout) }
    }

    /// Pushes the current branch, setting its upstream on the first push.
    public func push() async throws {
        let snap = try await snapshot()
        if snap.upstream == nil {
            guard snap.branch != nil else { throw GitCommandError("HEAD is detached: switch to a branch before pushing.") }
            let remotes = try await GitRunner.runChecked(["remote"], in: root).stdoutString.split(separator: "\n").map(String.init)
            guard let remote = remotes.contains("origin") ? "origin" : remotes.first else {
                throw GitCommandError("This repository has no remote to push to.")
            }
            try await git(["push", "--set-upstream", remote, "HEAD"], timeout: Self.hookTimeout)
        } else {
            try await git(["push"], timeout: Self.hookTimeout)
        }
    }

    // MARK: History

    /// Commits that touched `path`, newest first, following renames.
    public func history(of path: String, limit: Int = 500) async throws -> [GitFileCommit] {
        // -z: paths come back raw (not C-quoted), so `café.txt` stays `café.txt`.
        let out = try await GitRunner.runChecked(
            ["log", "-z", "--follow", "-M", "--name-status", "-n", String(limit),
             "--format=%x1e%H%x1f%h%x1f%an%x1f%at%x1f%s", "--", path], in: root)
        return Self.parseHistory(out.stdout, fallbackPath: path)
    }

    /// Parses `log -z --name-status` output: each record is `RS header NUL`, then
    /// `\nSTATUS NUL path NUL` (renames and copies: `STATUS NUL old NUL new NUL`).
    static func parseHistory(_ data: Data, fallbackPath: String) -> [GitFileCommit] {
        var result: [GitFileCommit] = []
        for record in data.split(separator: 0x1e) {
            var fields = record.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard !fields.isEmpty else { continue }
            let f = fields.removeFirst().split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 5 else { continue }
            var path = fallbackPath
            var previous: String?
            var i = 0
            while i < fields.count {
                let status = fields[i].trimmingCharacters(in: .newlines)
                i += 1
                guard let kind = status.first, kind.isLetter else { continue }
                if kind == "R" || kind == "C" {
                    guard i + 1 < fields.count else { break }
                    previous = fields[i]; path = fields[i + 1]
                    i += 2
                } else {
                    guard i < fields.count else { break }
                    path = fields[i]
                    i += 1
                }
            }
            result.append(GitFileCommit(oid: f[0], shortOID: f[1], author: f[2],
                                        date: Date(timeIntervalSince1970: Double(f[3]) ?? 0),
                                        subject: f[4].trimmingCharacters(in: .newlines), path: path, previousPath: previous))
        }
        return result
    }

    // MARK: Helpers

    @discardableResult
    func git(_ args: [String], input: Data? = nil, timeout: TimeInterval? = GitRunner.timeout) async throws -> GitOutput {
        let out = try await GitRunner.run(args, in: root, input: input, timeout: timeout)
        guard out.status == 0 else {
            let err = out.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = err.isEmpty ? out.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) : err
            throw GitCommandError(msg.isEmpty ? "git \(args.first ?? "") exited with status \(out.status)" : msg)
        }
        return out
    }
}
