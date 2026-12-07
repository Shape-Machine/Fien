import Foundation
import Observation
import FienBuffer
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

    // Source control (the Changes view and diff tabs).
    /// Staged/unstaged status, kept only while something tracks changes (`tracksChanges`).
    public private(set) var snapshot: GitStatusSnapshot?
    /// Bumped after every status refresh, so diff tabs know to reload.
    public private(set) var statusRevision = 0
    /// The long-running action under way ("Pushing…"), if any.
    public private(set) var busy: String?
    /// The last action's failure, as git said it.
    public var lastError: String?
    /// Why the last status refresh failed (git's message), or nil when it succeeded. While set,
    /// the sidebar badges, branch and Changes list keep showing the last good status.
    public private(set) var statusError: String?
    public var commitMessage = ""
    /// Amend the last commit instead of making a new one. Turning it on with an empty message
    /// fills in the last commit's message.
    public var amend = false { didSet { if amend != oldValue { amendChanged() } } }
    @ObservationIgnored private var amendPrefill: String?
    /// Set while the Changes view (or a diff tab) shows this repository's status.
    public var tracksChanges = false { didSet { if tracksChanges && !oldValue { refreshNow() } } }
    public var repository: GitRepository? { repo }
    @ObservationIgnored private weak var tree: FileTree?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var headCache: [String: GitRepository.HeadBlob] = [:]   // "root|relative path" → HEAD blob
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
    /// Watches the git directory when it lies outside the folder (see `GitMetadataWatcher`).
    @ObservationIgnored private var metadataWatcher: GitMetadataWatcher?
    /// Called with this coordinator's repository root when its HEAD moves. The workspace uses it
    /// so the coordinator that owns document gutters (the primary one) drops stale HEAD blobs
    /// of a secondary folder's repository.
    @ObservationIgnored public var onHeadMoved: ((URL) -> Void)?
    @ObservationIgnored private var stopped = false
    /// The source control action under way (`perform`), so it can be cancelled.
    @ObservationIgnored private var actionTask: Task<Void, Error>?

    final class WeakRef { weak var doc: Document?; init(_ d: Document) { doc = d } }

    public init() {}

    public func attach(root: URL, tree: FileTree) {
        self.tree = tree
        metadataWatcher?.stop()
        metadataWatcher = nil
        Task { [weak self] in
            let r = await GitRepository.discover(at: root)
            guard let self else { return }
            self.repo = r
            self.repoRoot = r?.root
            self.refreshNow()
            for w in self.docs.values { if let d = w.doc { self.documentOpened(d) } }
            if let r { await self.watchMetadata(of: r, folder: root) }
        }
    }

    /// Starts watching the repository's git directories that the folder's own file watcher
    /// can't see (they aren't inside `folder`).
    private func watchMetadata(of r: GitRepository, folder: URL) async {
        let dirs = await r.metadataDirectories()
        let outside = Self.directoriesOutside(folder: folder, dirs)
        guard !stopped, !outside.isEmpty else { return }
        metadataWatcher = GitMetadataWatcher(directories: outside) { [weak self] in
            Task { @MainActor in self?.scheduleRefresh() }
        }
    }

    /// The directories of `dirs` not inside `folder` (comparing symlink-resolved paths).
    nonisolated static func directoriesOutside(folder: URL, _ dirs: [URL]) -> [URL] {
        let spellings = Set([folder.standardizedFileURL.path, folder.resolvingSymlinksInPath().path,
                             GitMetadataWatcher.realPath(folder.path)].map { $0.hasSuffix("/") ? $0 : $0 + "/" })
        return dirs.filter { d in
            let candidates = [d.standardizedFileURL.path, d.resolvingSymlinksInPath().path, GitMetadataWatcher.realPath(d.path)]
            return !candidates.contains { c in spellings.contains { (c + "/").hasPrefix($0) } }
        }
    }

    /// Whether git metadata outside the folder is being watched (for tests).
    var watchesExternalMetadata: Bool { metadataWatcher != nil }

    /// Stops watching git metadata (the window closed).
    public func stopWatching() {
        stopped = true
        metadataWatcher?.stop()
        metadataWatcher = nil
    }

    /// Another coordinator saw HEAD move in the repository at `root`: drop its cached HEAD blobs
    /// and recompute the gutters of documents in it.
    public func repositoryHeadMoved(root: URL) {
        let path = root.standardizedFileURL.path
        let prefix = path + "|"
        headCache = headCache.filter { !$0.key.hasPrefix(prefix) }
        headEpoch += 1
        for (id, w) in docs {
            guard let d = w.doc, let r = repoForDoc[id], r.root.standardizedFileURL.path == path else { continue }
            documentChanged(d)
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
            // One `git status --porcelain=v2 --branch` serves the sidebar badges, the branch
            // and the Changes view.
            let result: Result<GitStatusSnapshot, Error>
            do { result = .success(try await repo.snapshot()) } catch { result = .failure(error) }
            guard let self else { return }
            switch result {
            case .success(let snap):
                if self.statusError != nil { self.statusError = nil }
                self.applyRefresh(status: snap.fileStatusesIncludingParents, fileCount: Set(snap.changes.map(\.path)).count, head: snap.headState, repo: repo, changed: changed)
                if self.tracksChanges, snap != self.snapshot { self.snapshot = snap }
                self.statusRevision += 1
            case .failure(let error):
                // Keep the last good state: a transient failure (index.lock, a timeout) must
                // not clear every badge. Files that changed are rechecked next time.
                self.pendingChanged.formUnion(changed)
                let message = (error as? GitCommandError)?.message ?? String(describing: error)
                if self.statusError != message { self.statusError = message }
            }
            self.refreshInFlight = nil
            if self.refreshAgain {
                self.refreshAgain = false
                self.refreshNow()
            }
        }
    }

    /// `status` also has entries for the parent folders of changed files (for sidebar badges), so
    /// the changed-file count comes separately.
    private func applyRefresh(status: [String: GitFileStatus], fileCount: Int, head: GitRepository.HeadState, repo: GitRepository, changed: Set<String>) {
        if branch != head.branch { branch = head.branch }
        if changedCount != fileCount { changedCount = fileCount }
        tree?.applyGitStatus(status, repoRoot: repo.root)
        if Self.headMoved(previous: knownHead, current: head.oid) {
            // HEAD moved (commit, checkout, reset): drop cached blobs and recompute every gutter.
            knownHead = .some(head.oid)
            headCache.removeAll()
            headEpoch += 1
            for w in docs.values { if let d = w.doc { documentChanged(d) } }
            onHeadMoved?(repo.root)
        } else if !changed.isEmpty {
            for w in docs.values {
                guard let d = w.doc, let p = d.url?.standardizedFileURL.path, changed.contains(p) else { continue }
                documentChanged(d)
            }
        }
    }

    // MARK: Source control actions

    /// Runs a git action, then refreshes status. A failure is kept in `lastError` (and returned
    /// as false). `label` marks a long action as `busy` while it runs.
    /// Actions that run hooks (commit, push, pull) have no time limit; `cancelAction()` stops
    /// the one under way.
    @discardableResult
    public func perform(_ label: String? = nil, _ op: @escaping @Sendable (GitRepository) async throws -> Void) async -> Bool {
        guard let repo else { return false }
        if let label { busy = label }
        defer { if label != nil { busy = nil } }
        let task = Task { try await op(repo) }
        actionTask = task
        defer { if actionTask == task { actionTask = nil } }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            lastError = nil
            refreshNow()
            return true
        } catch is CancellationError {
            lastError = "Cancelled."
            refreshNow()
            return false
        } catch {
            lastError = (error as? GitCommandError)?.message ?? error.localizedDescription
            refreshNow()
            return false
        }
    }

    /// Whether a source control action is running (and can be cancelled).
    public var canCancelAction: Bool { busy != nil }

    /// Cancels the running source control action (a commit waiting on a slow hook, a push...):
    /// git is terminated and the action fails with "Cancelled.".
    public func cancelAction() {
        actionTask?.cancel()
    }

    /// Commits the staged changes with `commitMessage` (amending when `amend` is on).
    @discardableResult
    public func commit() async -> Bool {
        let message = commitMessage, amend = self.amend
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastError = "Write a commit message first."
            return false
        }
        let ok = await perform("Committing…") { try await $0.commit(message: message, amend: amend) }
        if ok {
            commitMessage = ""
            amendPrefill = nil
            self.amend = false
        }
        return ok
    }

    private func amendChanged() {
        if amend {
            guard commitMessage.isEmpty, let repo else { return }
            Task { [weak self] in
                let last = await repo.lastCommitMessage()
                guard let self, self.amend, self.commitMessage.isEmpty, let last else { return }
                self.amendPrefill = last
                self.commitMessage = last
            }
        } else if let p = amendPrefill {
            if commitMessage == p { commitMessage = "" }
            amendPrefill = nil
        }
    }

    /// Waits for the refresh under way (if any) to finish.
    public func waitForRefresh() async {
        while let t = refreshInFlight { await t.value }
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
            let key = r.root.standardizedFileURL.path + "|" + rel
            let head: GitRepository.HeadBlob
            if let cached = self.headCache[key] { head = cached } else {
                self.headLoadCount += 1
                let epoch = self.headEpoch
                // git couldn't run: show nothing rather than the whole file as added.
                guard let loaded = try? await r.headBlob(relativePath: rel) else { return }
                head = loaded
                // Don't cache a blob fetched before HEAD moved.
                if epoch == self.headEpoch { self.headCache[key] = head }
            }
            guard !Task.isCancelled else { return }
            // A persistent snapshot (O(1)); the text is materialized off the main thread.
            let buffer = doc.editor.buffer
            let marks: [GutterMark] = await Task.detached(priority: .utility) {
                Self.gutterMarks(head: head, current: buffer.string)
            }.value
            guard !Task.isCancelled else { return }
            if doc.gutterMarks != marks { doc.gutterMarks = marks }
        }
    }

    /// Gutter marks for `current` (the editor's text) against the HEAD version.
    nonisolated static func gutterMarks(head: GitRepository.HeadBlob, current: String) -> [GutterMark] {
        let old: String
        switch head {
        case .missing:
            let n = current.split(separator: "\n", omittingEmptySubsequences: false).count
            return [GutterMark(lines: 0..<n, kind: .added)]
        case .data(let d):
            // Decoded like the working file (encoding, BOM, line endings → "\n"), so a CRLF or
            // UTF-16 file isn't shown as changed on every line.
            old = TextBuffer.decode(data: d).buffer.string
        case .lfsPointer(let d):
            // git-lfs couldn't smudge HEAD's version: unless the working file is still a
            // pointer too, there is nothing meaningful to compare against.
            guard GitRepository.isLFSPointer(Data(current.utf8.prefix(1024))) else { return [] }
            old = TextBuffer.decode(data: d).buffer.string
        }
        return LineDiff.diff(old: old, new: current).map { c in
            let k: GutterMark.Kind = switch c.kind { case .added: .added; case .modified: .modified; case .deleted: .deleted }
            return GutterMark(lines: c.lines, kind: k)
        }
    }
}
