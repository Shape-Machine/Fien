import Foundation
import Testing
import FienBuffer
import FienEditorView
import FienGit
import FienSettings
@testable import FienWorkspace

@discardableResult
private func sh(_ args: [String], in dir: URL, input: String? = nil) throws -> String {
    let p = Process()
    p.executableURL = URL(filePath: "/usr/bin/git")
    p.arguments = args
    p.currentDirectoryURL = dir
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    let inPipe = input.map { _ in Pipe() }
    p.standardInput = inPipe ?? FileHandle.nullDevice
    try p.run()
    if let inPipe, let input {
        try inPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try inPipe.fileHandleForWriting.close()
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0, "git \(args)")
    return String(decoding: data, as: UTF8.self)
}

private func tempDir(_ prefix: String) throws -> URL {
    let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath().standardizedFileURL
}

private func initRepo(_ root: URL, files: [String: String]) throws {
    try sh(["init", "-q", "-b", "main"], in: root)
    try sh(["config", "user.name", "T"], in: root)
    try sh(["config", "user.email", "t@example.invalid"], in: root)
    try sh(["config", "commit.gpgsign", "false"], in: root)
    for (name, text) in files {
        let url = root.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    try sh(["add", "."], in: root)
    try sh(["commit", "-q", "-m", "initial"], in: root)
}

@MainActor
private func waitFor(seconds: Double = 15, _ cond: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !cond() && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
}

@MainActor
@Suite struct DocumentReloadTests {
    /// A reload that switches between an in-memory (normalized) and a memory-mapped (raw) buffer
    /// must take over `isMapped`, or the next save doubles or drops the CRs.
    @Test func crlfSurvivesReloadAcrossTheMappingThreshold() throws {
        let dir = try tempDir("fienreload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a.txt")
        var settings = Settings()
        settings.largeFileThresholdMB = 0.001   // ~1 KB
        let small = String(repeating: "ab\r\n", count: 10)
        let big = String(repeating: "cd\r\n", count: 1000)
        try Data(small.utf8).write(to: file)

        let doc = try Document.open(url: file, settings: settings)
        #expect(!doc.isMapped && doc.lineEnding == .crlf)

        // Small → big: the fresh buffer is mapped (raw CRLF bytes).
        try Data(big.utf8).write(to: file)
        try doc.reloadFromDisk(settings: settings)
        #expect(doc.isMapped && doc.isLargeFile)
        try doc.save()
        #expect(try Data(contentsOf: file) == Data(big.utf8))

        // Big → small: the fresh buffer is normalized to "\n" again.
        try Data(small.utf8).write(to: file)
        try doc.reloadFromDisk(settings: settings)
        #expect(!doc.isMapped && !doc.isLargeFile)
        try doc.save()
        #expect(try Data(contentsOf: file) == Data(small.utf8))
    }

    @Test func crlfSurvivesPlainReloadAndReopen() throws {
        let dir = try tempDir("fienreload")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a.txt")
        let text = "one\r\ntwo\r\n"
        try Data(text.utf8).write(to: file)
        let doc = try Document.open(url: file, settings: Settings())
        try Data("one\r\nTWO\r\n".utf8).write(to: file)
        try doc.reloadFromDisk(settings: Settings())
        try doc.save()
        #expect(try Data(contentsOf: file) == Data("one\r\nTWO\r\n".utf8))
        try doc.reopen(with: .utf8, settings: Settings())
        try doc.save()
        #expect(try Data(contentsOf: file) == Data("one\r\nTWO\r\n".utf8))
    }
}

@MainActor
@Suite struct HotExitBackupFailureTests {
    struct DiskFull: Error {}

    @Test func failedBackupDropsTheStaleOneAndTheSessionClaim() throws {
        let dir = try tempDir("fienhotfail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let doc = Document.untitled(name: "Untitled", settings: Settings(), text: "")
        doc.editor.insertText("first draft")
        doc.refreshDirtyState()
        let store = SessionStore(directory: dir.appending(path: "session"))
        func state() -> SessionState {
            var s = SessionState()
            let tab = SessionState.Tab(documentID: doc.id, path: nil, untitledName: "Untitled", hasBackup: true,
                                       selectionAnchor: 0, selectionHead: 0, topLine: 0, languageID: nil, folds: nil)
            s.windows = [SessionState.Window(id: UUID(), rootPath: nil, groups: [SessionState.Group(tabs: [tab], selectedIndex: 0)],
                                             activeGroup: 0, splitAxis: .horizontal, layout: nil, frame: nil,
                                             sidebarVisible: nil, panelVisible: nil, extraRootPaths: nil,
                                             collapsedFolders: nil, foldMemory: nil, foldMemoryOrder: nil)]
            return s
        }
        store.save(state(), documents: [doc])
        #expect(store.backupText(for: doc.id) == "first draft")
        #expect(store.load()?.windows.first?.groups.first?.tabs.first?.hasBackup == true)

        // The next write fails: the older backup must not survive to be restored next launch.
        doc.editor.insertText(" and more")
        doc.refreshDirtyState()
        store.writeBackup = { _, _ in throw DiskFull() }
        store.save(state(), documents: [doc])
        #expect(store.backupText(for: doc.id) == nil)
        #expect(store.load()?.windows.first?.groups.first?.tabs.first?.hasBackup == false)
        #expect(store.documentsWithoutBackup([doc]).map(\.id) == [doc.id])

        // Once writing works again the backup comes back.
        store.writeBackup = { data, url in try data.write(to: url, options: .atomic) }
        store.save(state(), documents: [doc])
        #expect(store.backupText(for: doc.id) == "first draft and more")
        #expect(store.load()?.windows.first?.groups.first?.tabs.first?.hasBackup == true)
    }
}

@MainActor
@Suite struct GitGutterRobustnessTests {
    @Test func gutterTextIsDecodedLikeTheWorkingFile() {
        // eol=crlf: HEAD's checked-out text has CRLF, the editor holds "\n" text.
        #expect(GitCoordinator.gutterMarks(head: .data(Data("one\r\ntwo\r\n".utf8)), current: "one\ntwo\n").isEmpty)
        #expect(!GitCoordinator.gutterMarks(head: .data(Data("one\r\ntwo\r\n".utf8)), current: "one\nTWO\n").isEmpty)
        // An unsmudged LFS pointer against real content: no marks instead of "everything changed".
        let pointer = Data("version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 3\n".utf8)
        #expect(GitCoordinator.gutterMarks(head: .lfsPointer(pointer), current: "real\ncontent\n").isEmpty)
        #expect(GitCoordinator.gutterMarks(head: .missing, current: "a\nb\n") == [GutterMark(lines: 0..<3, kind: .added)])
    }

    /// HEAD moving in a secondary folder's repository must refresh the gutters the workspace
    /// coordinator computes for documents in that folder.
    @Test func secondaryFolderHeadMoveRefreshesGutters() async throws {
        let a = try tempDir("fiensecA"), b = try tempDir("fiensecB")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        try initRepo(a, files: ["x.txt": "x\n"])
        try initRepo(b, files: ["f.txt": "one\ntwo\n"])
        let ws = Workspace(rootURL: a, settingsStore: SettingsStore(fileURL: a.appending(path: "settings.json")))
        defer { ws.close() }
        ws.addFolder(b)
        let doc = try ws.open(b.appending(path: "f.txt"))
        let secondary = try #require(ws.folders.last?.git)
        try await waitFor { secondary.repoRoot != nil && ws.git.headLoadCount >= 1 }
        await secondary.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(400))
        await ws.git.waitUntilIdle()
        #expect(doc.gutterMarks.isEmpty)

        // Commit new content for f.txt without touching the working tree (plumbing).
        let oid = try sh(["hash-object", "-w", "--stdin"], in: b, input: "one\nTWO\n").trimmingCharacters(in: .whitespacesAndNewlines)
        try sh(["update-index", "--cacheinfo", "100644,\(oid),f.txt"], in: b)
        try sh(["commit", "-q", "-m", "2"], in: b)
        secondary.refreshNow()
        try await waitFor { !doc.gutterMarks.isEmpty }
        #expect(!doc.gutterMarks.isEmpty)
    }

    @Test func gitDirectoriesOutsideTheFolder() {
        let folder = URL(filePath: "/r/sub")
        let dirs = [URL(filePath: "/r/.git"), URL(filePath: "/r/sub/.git"), URL(filePath: "/r/subx/.git")]
        #expect(GitCoordinator.directoriesOutside(folder: folder, dirs).map(\.path) == ["/r/.git", "/r/subx/.git"])
        let watched = ["/r/.git", "/r/.git/worktrees/w"]
        #expect(GitMetadataWatcher.isRelevant("/r/.git/HEAD", in: watched))
        #expect(GitMetadataWatcher.isRelevant("/r/.git/worktrees/w/index", in: watched))
        #expect(GitMetadataWatcher.isRelevant("/r/.git/refs/heads/main", in: watched))
        #expect(!GitMetadataWatcher.isRelevant("/r/.git/index.lock", in: watched))
        #expect(!GitMetadataWatcher.isRelevant("/r/.git/objects/ab/cdef", in: watched))
    }

    /// Opening a subfolder of a repository: `.git` isn't under the folder, so it is watched on its own.
    @Test func subfolderOfARepoSeesHeadChanges() async throws {
        let root = try tempDir("fiensub")
        defer { try? FileManager.default.removeItem(at: root) }
        try initRepo(root, files: ["sub/a.txt": "a\n"])
        let sub = root.appending(path: "sub")
        let tree = FileTree(rootURL: sub, excludePatterns: [])
        defer { tree.stopWatching() }
        let git = GitCoordinator()
        defer { git.stopWatching() }
        git.attach(root: sub, tree: tree)
        try await waitFor { git.branch == "main" && git.watchesExternalMetadata }
        #expect(git.watchesExternalMetadata)
        try await Task.sleep(for: .milliseconds(300))   // let the FSEvents stream start
        try sh(["switch", "-q", "-c", "other"], in: root)
        try await waitFor { git.branch == "other" }
        #expect(git.branch == "other")
    }
}
