import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

private func sh(_ args: [String], in dir: URL) throws {
    let p = Process()
    p.executableURL = URL(filePath: "/usr/bin/git")
    p.arguments = args
    p.currentDirectoryURL = dir
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0, "git \(args)")
}

@MainActor
@Suite struct GitCoordinatorTests {
    @Test func headMovedDecision() {
        #expect(GitCoordinator.headMoved(previous: nil, current: "a"))
        #expect(GitCoordinator.headMoved(previous: nil, current: nil))
        #expect(!GitCoordinator.headMoved(previous: .some("a"), current: "a"))
        #expect(!GitCoordinator.headMoved(previous: .some(nil), current: nil))
        #expect(GitCoordinator.headMoved(previous: .some(nil), current: "a"))
        #expect(GitCoordinator.headMoved(previous: .some("a"), current: "b"))
    }

    private func waitFor(_ cond: () -> Bool) async throws {
        for _ in 0..<300 where !cond() { try await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func refreshDoesNotReloadHeadBlobsUnlessHeadMoves() async throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fiengc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let root = dir.standardizedFileURL
        try sh(["init", "-q", "-b", "main"], in: root)
        try sh(["config", "user.name", "T"], in: root)
        try sh(["config", "user.email", "t@example.invalid"], in: root)
        try sh(["config", "commit.gpgsign", "false"], in: root)
        try Data("one\ntwo\n".utf8).write(to: root.appending(path: "a.txt"))
        try sh(["add", "."], in: root)
        try sh(["commit", "-q", "-m", "1"], in: root)

        let tree = FileTree(rootURL: root, excludePatterns: [".git"])
        let git = GitCoordinator()
        let doc = try Document.open(url: root.appending(path: "a.txt"), settings: Settings())
        git.documentOpened(doc)
        git.attach(root: root, tree: tree)
        try await waitFor { git.headLoadCount >= 1 && git.branch != nil }
        await git.waitUntilIdle()
        let loads = git.headLoadCount
        #expect(loads >= 1)
        #expect(git.branch == "main")

        // Status refreshes with an unchanged HEAD must not spawn `git show` again.
        git.refreshNow()
        git.refreshNow()   // coalesced with the running one
        await git.waitUntilIdle()
        git.refreshNow()
        await git.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(400))
        await git.waitUntilIdle()
        #expect(git.headLoadCount == loads)
        #expect(git.refreshCount <= 4)

        // A commit moves HEAD: the cache is dropped and gutters recomputed.
        try Data("one\ntwo\nthree\n".utf8).write(to: root.appending(path: "a.txt"))
        try sh(["commit", "-q", "-am", "2"], in: root)
        git.refreshNow()
        try await waitFor { git.headLoadCount > loads }
        #expect(git.headLoadCount > loads)
    }
}
