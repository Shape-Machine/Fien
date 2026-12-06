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

extension GitRepository {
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
    public func stage(_ selection: LineSelection, in path: String) async throws {
        let index = try await content(of: path, at: nil)
        let work = try workingText(of: path) ?? ""
        let result = PartialStaging.apply(old: index ?? "", new: work, selection: selection)
        var mode = try await indexMode(of: path)
        if mode == nil {
            let perms = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path))?[.posixPermissions] as? NSNumber
            mode = (perms?.intValue ?? 0) & 0o111 != 0 ? "100755" : "100644"
        }
        try await writeIndex(result, for: path, mode: mode)
    }

    /// Unstages the selected lines of the staged changes (HEAD → index diff), keeping the rest staged.
    public func unstage(_ selection: LineSelection, in path: String) async throws {
        let head = try await content(of: path, at: "HEAD")
        let index = try await content(of: path, at: nil) ?? ""
        let result = PartialStaging.apply(old: head ?? "", new: index, selection: selection, invert: true)
        if head == nil && result.isEmpty {
            // Nothing of a new file is left staged: take it out of the index.
            try await unstage([path])
        } else {
            try await writeIndex(result, for: path)
        }
    }

    /// Reverts the selected lines of the working tree changes back to their staged version.
    /// Returns the new file text. The file is rewritten in place (same inode and permissions).
    @discardableResult
    public func revert(_ selection: LineSelection, in path: String) async throws -> String {
        let index = try await content(of: path, at: nil) ?? ""
        let work = try workingText(of: path) ?? ""
        let result = PartialStaging.apply(old: index, new: work, selection: selection, invert: true)
        let url = root.appendingPathComponent(path)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: Data(result.utf8))
        try h.synchronize()
        return result
    }
}
