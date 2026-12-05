import Foundation
import Observation
import FienEditorView
import FienGit

/// Git status for the sidebar and status bar, plus per-document gutter marks against HEAD.
@MainActor
@Observable
public final class GitCoordinator {
    public private(set) var branch: String?
    public private(set) var changedCount = 0
    public private(set) var repoRoot: URL?
    @ObservationIgnored private var repo: GitRepository?
    @ObservationIgnored private weak var tree: FileTree?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var headCache: [String: String?] = [:]   // relative path → HEAD content
    @ObservationIgnored private var diffTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var docs: [UUID: WeakRef] = [:]
    @ObservationIgnored private var repoForDoc: [UUID: GitRepository] = [:]

    final class WeakRef { weak var doc: Document?; init(_ d: Document) { doc = d } }

    public init() {}

    public func attach(root: URL, tree: FileTree) {
        self.tree = tree
        Task { [weak self] in
            let r = await GitRepository.discover(at: root)
            guard let self else { return }
            self.repo = r
            self.repoRoot = r?.root
            self.refreshNow()
            for w in self.docs.values { if let d = w.doc { self.documentOpened(d) } }
        }
    }

    public func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.refreshNow()
        }
    }

    public func refreshNow() {
        guard let repo else { branch = nil; changedCount = 0; return }
        Task { [weak self] in
            let status = (try? await repo.statusIncludingParents()) ?? [:]
            let b = await repo.currentBranch()
            guard let self else { return }
            self.branch = b
            self.changedCount = status.count
            self.tree?.applyGitStatus(status, repoRoot: repo.root)
            // HEAD may have moved (commit, checkout): drop cached blobs and recompute marks.
            self.headCache.removeAll()
            for w in self.docs.values { if let d = w.doc { self.documentChanged(d) } }
        }
    }

    public func documentOpened(_ doc: Document) {
        docs[doc.id] = WeakRef(doc)
        guard let url = doc.url, !doc.isLargeFile else { return }
        Task { [weak self, weak doc] in
            let r: GitRepository?
            if let own = self?.repo, url.resolvingSymlinksInPath().path.hasPrefix(own.root.path + "/") { r = own }
            else { r = await GitRepository.discover(at: url.deletingLastPathComponent()) }
            guard let self, let doc, let r else { return }
            self.repoForDoc[doc.id] = r
            self.documentChanged(doc)
        }
    }

    public func documentClosed(_ doc: Document) {
        docs[doc.id] = nil
        repoForDoc[doc.id] = nil
        diffTasks[doc.id]?.cancel()
        diffTasks[doc.id] = nil
    }

    /// Recomputes gutter marks (debounced).
    public func documentChanged(_ doc: Document) {
        guard let r = repoForDoc[doc.id], let url = doc.url, !doc.isLargeFile else { return }
        diffTasks[doc.id]?.cancel()
        diffTasks[doc.id] = Task { [weak self, weak doc] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, let doc else { return }
            let rel = r.relativePath(for: url)
            guard let rel else { doc.gutterMarks = []; return }
            let key = r.root.path + "|" + rel
            let head: String?
            if let cached = self.headCache[key] { head = cached } else {
                head = (try? await r.headContent(relativePath: rel)) ?? nil
                self.headCache[key] = .some(head)
            }
            let current = doc.editor.buffer.string
            let marks: [GutterMark] = await Task.detached(priority: .utility) {
                guard let head else {
                    let n = current.split(separator: "\n", omittingEmptySubsequences: false).count
                    return [GutterMark(lines: 0..<n, kind: .added)]
                }
                return LineDiff.diff(old: head, new: current).map { c in
                    let k: GutterMark.Kind = switch c.kind { case .added: .added; case .modified: .modified; case .deleted: .deleted }
                    return GutterMark(lines: c.lines, kind: k)
                }
            }.value
            guard !Task.isCancelled else { return }
            if doc.gutterMarks != marks { doc.gutterMarks = marks }
        }
    }
}
