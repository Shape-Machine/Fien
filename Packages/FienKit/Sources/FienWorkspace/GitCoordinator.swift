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
    @ObservationIgnored private var refreshInFlight: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var pendingChanged: Set<String> = []
    /// HEAD oid at the last refresh (`.some(nil)` = unborn); nil before the first refresh.
    @ObservationIgnored private var knownHead: String??
    /// Number of `git show HEAD:…` loads and status refreshes performed (for tests).
    @ObservationIgnored private(set) var headLoadCount = 0
    @ObservationIgnored private(set) var refreshCount = 0
    @ObservationIgnored private var headEpoch = 0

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

    /// Schedules a (debounced) status refresh. `changedFiles` are absolute standardized paths
    /// that changed on disk (their gutters are recomputed even when HEAD did not move);
    /// nil means "unknown" (only HEAD movement triggers gutter recomputation).
    public func scheduleRefresh(changedFiles: Set<String>? = nil) {
        if let changedFiles { pendingChanged.formUnion(changedFiles) }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.refreshNow()
        }
    }

    /// Refreshes status now. Overlapping calls are coalesced: while one refresh runs, further
    /// requests collapse into a single follow-up run.
    public func refreshNow() {
        guard let repo else { branch = nil; changedCount = 0; return }
        if refreshInFlight != nil { refreshAgain = true; return }
        let changed = pendingChanged
        pendingChanged = []
        refreshCount += 1
        refreshInFlight = Task { [weak self] in
            async let statusResult = try? repo.statusIncludingParents()
            async let headResult = repo.headState()
            let status = (await statusResult) ?? [:]
            let head = await headResult
            guard let self else { return }
            self.applyRefresh(status: status, head: head, repo: repo, changed: changed)
            self.refreshInFlight = nil
            if self.refreshAgain {
                self.refreshAgain = false
                self.refreshNow()
            }
        }
    }

    private func applyRefresh(status: [String: GitFileStatus], head: GitRepository.HeadState, repo: GitRepository, changed: Set<String>) {
        if branch != head.branch { branch = head.branch }
        if changedCount != status.count { changedCount = status.count }
        tree?.applyGitStatus(status, repoRoot: repo.root)
        if Self.headMoved(previous: knownHead, current: head.oid) {
            // HEAD moved (commit, checkout, reset): drop cached blobs and recompute every gutter.
            knownHead = .some(head.oid)
            headCache.removeAll()
            headEpoch += 1
            for w in docs.values { if let d = w.doc { documentChanged(d) } }
        } else if !changed.isEmpty {
            for w in docs.values {
                guard let d = w.doc, let p = d.url?.standardizedFileURL.path, changed.contains(p) else { continue }
                documentChanged(d)
            }
        }
    }

    /// Whether cached HEAD blobs must be dropped. `previous` is nil before the first refresh.
    nonisolated static func headMoved(previous: String??, current: String?) -> Bool {
        guard let previous else { return true }
        return previous != current
    }

    /// Waits until no refresh or gutter computation is pending (for tests).
    func waitUntilIdle() async {
        while true {
            if let t = refreshInFlight { await t.value; continue }
            if let t = refreshTask, !t.isCancelled { await t.value }
            let pending = Array(diffTasks.values)
            for t in pending { await t.value }
            if refreshInFlight == nil { return }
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
                self.headLoadCount += 1
                let epoch = self.headEpoch
                head = (try? await r.headContent(relativePath: rel)) ?? nil
                // Don't cache a blob fetched before HEAD moved.
                if epoch == self.headEpoch { self.headCache[key] = .some(head) }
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
