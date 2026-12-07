import AppKit
import FienGit
import FienWorkspace

/// Source control actions shared by the Changes view, diff tabs, commands and the status bar.
extension WorkspaceWindowController {
    /// Repositories of the project's folders, one entry per repository (folders inside the same
    /// repository share it), in sidebar order.
    var gitFolders: [ProjectFolder] {
        var seen = Set<String>()
        return workspace.folders.filter { f in
            guard let root = f.git.repoRoot?.path else { return false }
            return seen.insert(root).inserted
        }
    }

    /// The repository of the active tab (its file, or the file a diff tab compares), else the first one.
    var activeGit: GitCoordinator? {
        if let d = workspace.activeDocument {
            if let spec = d.diff, let f = workspace.gitFolder(repoRoot: spec.repoRoot) { return f.git }
            if let u = d.url, let f = workspace.folder(containing: u), f.git.repoRoot != nil { return f.git }
        }
        return gitFolders.first?.git
    }

    /// False once the window has closed: async work that finishes later must not show UI for it.
    var isWindowOpen: Bool { app.windows.contains { $0 === self } }

    func showChanges() {
        ui.sidebarVisible = true
        ui.sidebarMode = .changes
    }

    // MARK: Diffs

    func openDiff(_ change: GitChange, in git: GitCoordinator) {
        guard let root = git.repoRoot else { return }
        if change.area == .conflicted {
            _ = openFile(root.appendingPathComponent(change.path))
            return
        }
        workspace.openDiffTab(DiffSpec(repoRoot: root, path: change.path, mode: change.area == .staged ? .staged : .unstaged))
        activeEditorChanged()
    }

    /// Opens the changes of the active file: its unstaged diff, else its staged one.
    func openChangesForActiveFile() {
        guard let url = workspace.activeDocument?.url, let f = workspace.folder(containing: url),
              let root = f.git.repoRoot, let repo = f.git.repository, let rel = repo.relativePath(for: url) else { NSSound.beep(); return }
        Task { [weak self] in
            let snap = try? await repo.snapshot()
            guard let self, self.isWindowOpen else { return }
            let stagedOnly = snap.map { s in s.staged.contains { $0.path == rel } && !s.unstaged.contains { $0.path == rel } } ?? false
            self.workspace.openDiffTab(DiffSpec(repoRoot: root, path: rel, mode: stagedOnly ? .staged : .unstaged))
            self.activeEditorChanged()
        }
    }

    // MARK: Changes

    /// Asks, then discards the working tree changes of `changes` for good.
    func confirmDiscard(_ changes: [GitChange], in git: GitCoordinator) {
        let changes = changes.filter { $0.area == .unstaged || $0.area == .untracked }
        guard !changes.isEmpty else { return }
        let a = NSAlert()
        let untracked = changes.filter { $0.area == .untracked }
        if changes.count == 1, let c = changes.first {
            a.messageText = c.area == .untracked ? "Delete \(c.fileName)?" : "Discard changes to \(c.fileName)?"
            a.informativeText = c.area == .untracked
                ? "Git doesn’t track this file, so it’s deleted permanently. This can’t be undone."
                : "Your changes to this file will be lost. This can’t be undone."
        } else {
            a.messageText = "Discard changes to \(changes.count) files?"
            a.informativeText = untracked.isEmpty
                ? "Your changes will be lost. This can’t be undone."
                : "\(untracked.count) untracked \(untracked.count == 1 ? "file" : "files") will be deleted permanently. This can’t be undone."
        }
        a.alertStyle = .warning
        let b = a.addButton(withTitle: untracked.count == changes.count ? "Delete" : "Discard")
        b.hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let tracked = changes.filter { $0.area == .unstaged }.map(\.path)
        let untrackedPaths = untracked.map(\.path)
        let done: String
        if changes.count == 1, let c = changes.first {
            done = c.area == .untracked ? "Deleted \(c.fileName)" : "Discarded changes to \(c.fileName)"
        } else {
            done = "Discarded changes to \(changes.count) files"
        }
        Task { [weak self] in
            if await git.perform(nil, { try await $0.discard(tracked: tracked, untracked: untrackedPaths) }) { self?.announce(done) }
        }
    }

    /// "app.swift" for one change, "3 files" for several.
    static func describe(_ changes: [GitChange]) -> String {
        changes.count == 1 ? changes[0].fileName : "\(changes.count) files"
    }

    /// Shows a success status if the window is still open.
    func announce(_ message: String) {
        if isWindowOpen { showStatus(message) }
    }

    func stage(_ changes: [GitChange], in git: GitCoordinator) {
        let paths = changes.map(\.path)
        guard !paths.isEmpty else { return }
        let done = "Staged \(Self.describe(changes))"
        Task { [weak self] in
            if await git.perform(nil, { try await $0.stage(paths) }) { self?.announce(done) }
        }
    }

    func unstage(_ changes: [GitChange], in git: GitCoordinator) {
        // A staged rename unstages both of its paths.
        let paths = changes.flatMap { [$0.path] + ($0.originalPath.map { [$0] } ?? []) }
        guard !paths.isEmpty else { return }
        let done = "Unstaged \(Self.describe(changes))"
        Task { [weak self] in
            if await git.perform(nil, { try await $0.unstage(paths) }) { self?.announce(done) }
        }
    }

    // MARK: Branches

    func showBranchPicker(_ git: GitCoordinator? = nil) {
        guard let git = git ?? activeGit, let repo = git.repository else {
            workspace.statusMessage = "No Git repository"
            return
        }
        Task { [weak self] in
            let branches: [GitBranch]
            do { branches = try await repo.branches() } catch {
                guard let self, self.isWindowOpen else { return }
                self.app.alert("Can’t list branches", Self.reason(error))
                return
            }
            guard let self, self.isWindowOpen else { return }
            let current = branches.first { $0.isCurrent }?.name ?? git.branch ?? "detached HEAD"
            var items = [PaletteItem(title: "Create branch…", subtitle: "from \(current)") { [weak self] in
                self?.promptCreateBranch(git)
            }]
            let locals = Set(branches.filter { !$0.isRemote }.map(\.name))
            for b in branches {
                let sub = b.isCurrent ? "current" : b.isRemote ? "remote" : (b.upstream ?? "")
                let detail = b.committerDate.map { Self.relativeDate($0) } ?? ""
                items.append(PaletteItem(title: b.name, subtitle: sub, detail: detail) { [weak self] in
                    guard !b.isCurrent else { return }
                    // A remote branch that already has a local branch switches to the local one.
                    let target = b.isRemote && locals.contains(b.localName)
                        ? GitBranch(name: b.localName, isRemote: false, isCurrent: false) : b
                    self?.switchBranch(target, in: git)
                })
            }
            self.showPalette(.list(title: "Switch branch (on \(current))", items: items))
        }
    }

    /// Switches branches; when local changes are in the way, offers to stash them first.
    func switchBranch(_ b: GitBranch, in git: GitCoordinator) {
        Task { [weak self] in
            if await git.perform("Switching…", { try await $0.switchTo(b) }) {
                self?.announce("Switched to \(b.localName)")
                return
            }
            guard let self, self.isWindowOpen else { return }
            guard let msg = git.lastError, GitCommandError(msg).blocksCheckout else { return }
            let a = NSAlert()
            a.messageText = "Stash changes and switch to \(b.localName)?"
            a.informativeText = "Switching would overwrite local changes. Stashed changes come back with git stash pop."
            a.addButton(withTitle: "Stash and switch")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
            let from = git.branch ?? "detached HEAD"
            let switched = await git.perform("Switching…") { repo in
                try await repo.stash(message: "Fien: changes on \(from) before switching to \(b.localName)")
                try await repo.switchTo(b)
            }
            if switched { self.announce("Stashed changes and switched to \(b.localName)") }
        }
    }

    func promptCreateBranch(_ git: GitCoordinator? = nil) {
        guard let git = git ?? activeGit, let repo = git.repository else { return }
        let a = NSAlert()
        a.messageText = "Create branch"
        a.informativeText = "Creates a branch from \(git.branch ?? "the current commit") and switches to it."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        f.placeholderString = "Branch name"
        a.accessoryView = f
        a.addButton(withTitle: "Create")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = f.stringValue.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-")
        guard !name.isEmpty else { return }
        Task { [weak self] in
            guard await repo.isValidBranchName(name) else {
                guard let self, self.isWindowOpen else { return }
                self.app.alert("Can’t create branch \(name)", "The name isn’t valid. Branch names can’t contain spaces, “..”, “~”, “^” or “:”, or end with “.lock”.")
                return
            }
            if await git.perform(nil, { try await $0.createBranch(name) }) { self?.announce("Created branch \(name)") }
        }
    }

    // MARK: Sync

    enum SyncAction { case fetch, pull, push }

    func sync(_ action: SyncAction, _ git: GitCoordinator? = nil) {
        guard let git = git ?? activeGit else { workspace.statusMessage = "No Git repository"; return }
        Task { [weak self] in
            let ok: Bool
            switch action {
            case .fetch: ok = await git.perform("Fetching…") { try await $0.fetch() }
            case .pull: ok = await git.perform("Pulling…") { try await $0.pull() }
            case .push: ok = await git.perform("Pushing…") { try await $0.push() }
            }
            let done = switch action { case .fetch: "Fetched"; case .pull: "Pulled"; case .push: "Pushed" }
            if ok { self?.announce(done) }
        }
    }

    // MARK: History

    /// Lists the commits that touched `url` (the active file by default); picking one opens its diff.
    func showFileHistory(_ url: URL? = nil) {
        guard let url = url ?? workspace.activeDocument?.url ?? workspace.activeDocument?.diff?.fileURL else { NSSound.beep(); return }
        let known = workspace.folder(containing: url)?.git.repository
        Task { [weak self] in
            let repo: GitRepository?
            if let known, known.relativePath(for: url) != nil { repo = known } else { repo = await GitRepository.discover(at: url.deletingLastPathComponent()) }
            guard let repo, let rel = repo.relativePath(for: url) else {
                if let self, self.isWindowOpen { self.workspace.statusMessage = "Not in a Git repository" }
                return
            }
            let commits: [GitFileCommit]
            do { commits = try await repo.history(of: rel) } catch {
                guard let self, self.isWindowOpen else { return }
                self.app.alert("Can’t read the history of \(url.lastPathComponent)", Self.reason(error))
                return
            }
            guard let self, self.isWindowOpen else { return }
            guard !commits.isEmpty else { self.workspace.statusMessage = "\(url.lastPathComponent) has no commits yet"; return }
            let items = commits.map { c in
                PaletteItem(title: c.subject, subtitle: "\(c.shortOID) · \(c.author)\(c.previousPath.map { " · renamed from \($0)" } ?? "")",
                            detail: Self.relativeDate(c.date)) { [weak self] in
                    guard let self else { return }
                    self.workspace.openDiffTab(DiffSpec(repoRoot: repo.root, path: c.path,
                                                        mode: .commit(oid: c.oid, shortOID: c.shortOID, subject: c.subject, previousPath: c.previousPath)))
                    self.activeEditorChanged()
                }
            }
            self.showPalette(.list(title: "History of \(url.lastPathComponent) (\(commits.count) commits)", items: items))
        }
    }

    static func relativeDate(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: d, relativeTo: Date())
    }
}
