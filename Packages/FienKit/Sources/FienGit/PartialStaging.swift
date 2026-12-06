import Foundation

/// A block of changed lines between two versions of a file: `old` lines were replaced by `new`
/// lines (either range may be empty, for a pure insertion or deletion).
public struct DiffHunk: Sendable, Hashable {
    public let old: Range<Int>
    public let new: Range<Int>
    public init(old: Range<Int>, new: Range<Int>) { self.old = old; self.new = new }
}

/// Changed lines picked for an action: deleted lines by their index in the old text, added lines
/// by their index in the new text.
public struct LineSelection: Sendable, Hashable {
    public var old: Set<Int>
    public var new: Set<Int>
    public init(old: Set<Int> = [], new: Set<Int> = []) { self.old = old; self.new = new }

    /// Every changed line of `hunk`.
    public static func hunk(_ h: DiffHunk) -> LineSelection { LineSelection(old: Set(h.old), new: Set(h.new)) }

    public var isEmpty: Bool { old.isEmpty && new.isEmpty }
}

/// Builds file contents that apply only some of the changes between two versions. This is how
/// hunks and lines are staged, unstaged or reverted: the result is written to the index (with
/// `GitRepository.writeIndex`) or to the working tree, so no patch text is ever parsed by git.
public enum PartialStaging {
    /// Lines of `text`, each keeping its line terminator (the last may have none).
    public static func lines(_ text: String) -> [Substring] {
        var out: [Substring] = []
        var start = text.startIndex
        var i: String.Index
        let u = text.utf8
        var ui = u.startIndex
        while ui != u.endIndex {
            let next = u.index(after: ui)
            if u[ui] == 0x0A {
                i = next
                out.append(text[start..<i])
                start = i
            }
            ui = next
        }
        if start < text.endIndex { out.append(text[start...]) }
        return out
    }

    /// The changed blocks between two texts (line terminators count, so a missing final newline
    /// is a change).
    public static func hunks(old: String, new: String) -> [DiffHunk] {
        hunks(old: lines(old), new: lines(new))
    }

    public static func hunks(old: [Substring], new: [Substring]) -> [DiffHunk] {
        LineDiff.computeHunks(old: old, new: new).map { DiffHunk(old: $0.old, new: $0.new) }
    }

    /// `old` with the selected changes towards `new` applied (or, with `invert`, every change
    /// except the selected ones). A deleted line is dropped when its deletion applies; an added
    /// line is inserted when its addition applies. Within a hunk, kept old lines come first.
    public static func apply(old: String, new: String, selection: LineSelection, invert: Bool = false) -> String {
        let o = lines(old), n = lines(new)
        return apply(old: o, new: n, hunks: hunks(old: o, new: n), selection: selection, invert: invert)
    }

    public static func apply(old o: [Substring], new n: [Substring], hunks: [DiffHunk],
                             selection: LineSelection, invert: Bool = false) -> String {
        var out = ""
        func append(_ line: Substring) {
            // A kept last line without a newline followed by more lines needs one.
            if !out.isEmpty, !out.hasSuffix("\n") { out.append("\n") }
            out.append(contentsOf: line)
        }
        var oi = 0
        for h in hunks {
            while oi < h.old.lowerBound { append(o[oi]); oi += 1 }
            for i in h.old where selection.old.contains(i) == invert { append(o[i]) }   // deletion not applied
            for j in h.new where selection.new.contains(j) != invert { append(n[j]) }  // addition applied
            oi = h.old.upperBound
        }
        while oi < o.count { append(o[oi]); oi += 1 }
        return out
    }
}

/// The two texts a line selection was made against. Partial staging refuses to run when the
/// file no longer has these contents, because the selection's line numbers would then point at
/// other lines.
public struct DiffSides: Sendable, Hashable {
    public var old: String
    public var new: String
    public init(old: String, new: String) { self.old = old; self.new = new }
}

extension GitRepository {
    static let staleMessage = "The file changed since this diff was shown. Look at the updated diff and try again."

    func checkSides(_ expected: DiffSides?, old: String, new: String) throws {
        guard let e = expected else { return }
        if e.old != old || e.new != new { throw GitCommandError(Self.staleMessage) }
    }

    static func symlinkMessage(_ path: String) -> String {
        "\((path as NSString).lastPathComponent) is a symbolic link: stage or revert it as a whole file."
    }

    /// Hunk and line operations work on file text. A symlink's "text" is its target path: reading
    /// or writing the working file would go through the link and change the target instead.
    func refuseSymlink(_ path: String) async throws {
        let url = root.appendingPathComponent(path)
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw GitCommandError(Self.symlinkMessage(path))
        }
        if try await indexMode(of: path) == "120000" { throw GitCommandError(Self.symlinkMessage(path)) }
    }

    /// The working tree file as text; throws for files that aren't UTF-8 (stage those whole).
    public nonisolated func workingText(of path: String) throws -> String? {
        let url = root.appendingPathComponent(path)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        guard let s = String(data: data, encoding: .utf8) else {
            throw GitCommandError("\((path as NSString).lastPathComponent) isn't UTF-8 text: stage or revert it as a whole file.")
        }
        return s
    }

    /// Stages the selected lines of the working tree changes (index → working tree diff).
    /// When the working file was deleted, staging every hunk stages the deletion; staging some
    /// of them stages the remaining lines (keeping the index entry's mode).
    public func stage(_ selection: LineSelection, in path: String, expecting sides: DiffSides? = nil) async throws {
        try await serialized { try await self.stageNow(selection, in: path, expecting: sides) }
    }

    private func stageNow(_ selection: LineSelection, in path: String, expecting sides: DiffSides?) async throws {
        try await refuseSymlink(path)
        let index = try await content(of: path, at: nil)
        let workText = try workingText(of: path)
        let work = workText ?? ""
        try checkSides(sides, old: index ?? "", new: work)
        let result = PartialStaging.apply(old: index ?? "", new: work, selection: selection)
        var mode = try await indexMode(of: path)
        if workText == nil {
            // The working file is gone: there is no file mode to read from it.
            guard mode != nil else {
                throw GitCommandError("\((path as NSString).lastPathComponent) no longer exists and isn't staged: there is nothing to stage.")
            }
            if result.isEmpty {
                // Every line's deletion is staged: that is the file's deletion, not an empty file.
                try await git(["rm", "--cached", "-q", "--"] + [path])
                return
            }
        }
        if mode == nil {
            mode = Self.workingMode(at: root.appendingPathComponent(path))
        }
        try await writeIndex(result, for: path, mode: mode)
    }

    /// The git file mode for a working file's permissions.
    nonisolated static func workingMode(at url: URL) -> String {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return "100644" }
        return st.st_mode & 0o111 != 0 ? "100755" : "100644"
    }

    /// The file's mode in HEAD (`100644`, `100755`, `120000`), or nil when not in HEAD.
    func headMode(of path: String) async throws -> String? {
        let out = try await GitRunner.run(["ls-tree", "HEAD", "--", path], in: root)
        guard out.status == 0, let first = out.stdoutString.split(separator: "\n").first else { return nil }
        return first.split(separator: " ").first.map(String.init)
    }

    /// Unstages the selected lines of the staged changes (HEAD → index diff), keeping the rest staged.
    public func unstage(_ selection: LineSelection, in path: String, expecting sides: DiffSides? = nil) async throws {
        try await serialized { try await self.unstageNow(selection, in: path, expecting: sides) }
    }

    private func unstageNow(_ selection: LineSelection, in path: String, expecting sides: DiffSides?) async throws {
        try await refuseSymlink(path)
        let head = try await content(of: path, at: "HEAD")
        let indexText = try await content(of: path, at: nil)
        let index = indexText ?? ""
        try checkSides(sides, old: head ?? "", new: index)
        let result = PartialStaging.apply(old: head ?? "", new: index, selection: selection, invert: true)
        if head == nil && result.isEmpty {
            // Nothing of a new file is left staged: take it out of the index.
            try await unstageNow([path])
        } else if let head, result == head {
            // Back to HEAD's version: restore HEAD's index entry exactly (content and mode).
            try await unstageNow([path])
        } else if indexText == nil && result.isEmpty {
            // A staged deletion with nothing selected: it stays staged.
            return
        } else {
            // Keep the index entry's mode; a staged deletion has none, so use HEAD's.
            var mode = try await indexMode(of: path)
            if mode == nil { mode = try await headMode(of: path) }
            if mode == nil { mode = Self.workingMode(at: root.appendingPathComponent(path)) }
            try await writeIndex(result, for: path, mode: mode)
        }
    }

    /// Reverts the selected lines of the working tree changes back to their staged version.
    /// Returns the new file text. The new text is written to a temporary file next to the
    /// original, which then replaces it (so a failed write never leaves a truncated file); the
    /// file keeps its permissions. A deleted working file is recreated with the index mode.
    @discardableResult
    public func revert(_ selection: LineSelection, in path: String, expecting sides: DiffSides? = nil) async throws -> String {
        try await serialized { try await self.revertNow(selection, in: path, expecting: sides) }
    }

    private func revertNow(_ selection: LineSelection, in path: String, expecting sides: DiffSides?) async throws -> String {
        try await refuseSymlink(path)
        let indexText = try await content(of: path, at: nil)
        let index = indexText ?? ""
        let workText = try workingText(of: path)
        let work = workText ?? ""
        try checkSides(sides, old: index, new: work)
        let result = PartialStaging.apply(old: index, new: work, selection: selection, invert: true)
        if workText == nil && indexText == nil {
            throw GitCommandError("\((path as NSString).lastPathComponent) no longer exists: there is nothing to revert.")
        }
        let url = root.appendingPathComponent(path)
        var permissions: mode_t
        var st = stat()
        if lstat(url.path, &st) == 0 {
            permissions = st.st_mode & 0o7777
        } else {
            permissions = try await indexMode(of: path) == "100755" ? 0o755 : 0o644
        }
        try Self.replaceAtomically(url, with: Data(result.utf8), permissions: permissions)
        return result
    }

    /// Writes `data` to a new temporary file in `url`'s folder and renames it over `url`.
    /// Refuses when `url` is (or became) a symbolic link: the link itself must not be replaced
    /// by a regular file behind the user's back.
    nonisolated static func replaceAtomically(_ url: URL, with data: Data, permissions: mode_t) throws {
        let name = url.lastPathComponent
        func fail(_ what: String) -> GitCommandError {
            GitCommandError("Couldn't write \(name): \(what)")
        }
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(name).fien-\(UUID().uuidString.prefix(8))")
        // O_EXCL | O_NOFOLLOW: never write through a link planted at the temporary name.
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fail(String(cString: strerror(errno))) }
        var renamed = false
        defer { if !renamed { unlink(tmp.path) } }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try h.write(contentsOf: data)
            try h.synchronize()
        } catch {
            try? h.close()
            throw fail(error.localizedDescription)
        }
        // fchmod is not subject to the umask, so the file keeps exactly its old permissions.
        _ = fchmod(fd, permissions)
        try? h.close()
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw GitCommandError(symlinkMessage(name))
        }
        guard rename(tmp.path, url.path) == 0 else { throw fail(String(cString: strerror(errno))) }
        renamed = true
    }
}
