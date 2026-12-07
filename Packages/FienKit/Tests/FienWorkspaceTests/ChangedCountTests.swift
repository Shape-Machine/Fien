import Foundation
import Testing
@testable import FienWorkspace

@MainActor
@Suite struct ChangedCountTests {
    private func git(_ args: [String], in dir: URL) throws {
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

    /// The badge counts changed files: not the parent folders that carry sidebar badges, and a
    /// partly staged file (listed as staged and unstaged) once.
    @Test func countsFilesNotFoldersOrAreas() async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: "fien-cc-\(UUID().uuidString)")
        let dir = root.appending(path: "Sources/Ledger")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(["init", "-q", "-b", "main"], in: root)
        try git(["config", "user.name", "T"], in: root)
        try git(["config", "user.email", "t@example.invalid"], in: root)
        try git(["config", "commit.gpgsign", "false"], in: root)
        let file = dir.appending(path: "Ledger.swift")
        try Data("a\nb\n".utf8).write(to: file)
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "1"], in: root)
        try Data("a2\nb\n".utf8).write(to: file)
        try git(["add", "."], in: root)                 // staged: line 1
        try Data("a2\nb2\n".utf8).write(to: file)       // unstaged: line 2

        let tree = FileTree(rootURL: root, excludePatterns: [".git"])
        let coordinator = GitCoordinator()
        coordinator.tracksChanges = true
        coordinator.attach(root: root, tree: tree)
        for _ in 0..<300 where coordinator.changedCount == 0 { try await Task.sleep(for: .milliseconds(50)) }
        await coordinator.waitUntilIdle()
        #expect(coordinator.snapshot?.changes.count == 2)
        #expect(coordinator.changedCount == 1)
    }
}
