import Foundation

/// What a diff tab compares: one file of one repository, in one of three ways.
public struct DiffSpec: Sendable, Hashable {
    public enum Mode: Sendable, Hashable {
        /// Index → working tree (the change isn't staged yet).
        case unstaged
        /// HEAD → index (staged, not committed).
        case staged
        /// A commit against its first parent. `previousPath` is the file's path in the parent
        /// when the commit renamed it.
        case commit(oid: String, shortOID: String, subject: String, previousPath: String?)
    }

    public var repoRoot: URL
    /// Path relative to `repoRoot`.
    public var path: String
    public var mode: Mode

    public init(repoRoot: URL, path: String, mode: Mode) {
        self.repoRoot = repoRoot
        self.path = path
        self.mode = mode
    }

    public var fileName: String { (path as NSString).lastPathComponent }
    public var fileURL: URL { repoRoot.appendingPathComponent(path) }

    /// The tab title: "name.swift (Working Tree)", "(Staged)" or "(abc1234)".
    public var title: String {
        switch mode {
        case .unstaged: "\(fileName) (Working Tree)"
        case .staged: "\(fileName) (Staged)"
        case .commit(_, let short, _, _): "\(fileName) (\(short))"
        }
    }

    /// Unstaged and staged diffs of a file share one tab; each commit gets its own.
    public func sameFile(as other: DiffSpec) -> Bool {
        guard repoRoot.path == other.repoRoot.path, path == other.path else { return false }
        switch (mode, other.mode) {
        case (.commit(let a, _, _, _), .commit(let b, _, _, _)): return a == b
        case (.commit, _), (_, .commit): return false
        default: return true
        }
    }

    public var isCommit: Bool { if case .commit = mode { true } else { false } }
}
