import Foundation
import Testing
import FienGit
import FienSettings
@testable import FienWorkspace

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

private func tempDir(_ prefix: String) throws -> URL {
    let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "\(prefix)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath().standardizedFileURL
}

private func setMTime(_ url: URL, _ date: Date) throws {
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
}

// MARK: #37 Disk change detection

@MainActor
@Suite struct DiskChangeDetectionTests {
    @Test func anOlderModificationTimeIsAChange() throws {
        let dir = try tempDir("fien-dc")
        let url = dir.appending(path: "a.txt")
        try Data("one\n".utf8).write(to: url)
        try setMTime(url, Date(timeIntervalSince1970: 2_000_000_000))
        let doc = try Document.open(url: url, settings: Settings())
        #expect(!doc.diskChangedExternally())
        // `cp -p` / `rsync -a`: same size, older time, written in place.
        try Data("two\n".utf8).write(to: url, options: [])
        try setMTime(url, Date(timeIntervalSince1970: 1_000_000_000))
        #expect(doc.diskChangedExternally())
        doc.recordDiskState()
        #expect(!doc.diskChangedExternally())
    }

    @Test func aReplacementWithTheSameTimeAndSizeIsAChange() throws {
        let dir = try tempDir("fien-dc")
        let url = dir.appending(path: "a.txt")
        let when = Date(timeIntervalSince1970: 1_500_000_000)
        try Data("one\n".utf8).write(to: url)
        try setMTime(url, when)
        let doc = try Document.open(url: url, settings: Settings())
        // rsync's temp-file-and-rename: a different inode, identical size and time.
        let tmp = dir.appending(path: ".a.txt.tmp")
        try Data("two\n".utf8).write(to: tmp)
        try setMTime(tmp, when)
        #expect(rename(tmp.path, url.path) == 0)
        #expect(doc.diskChangedExternally())
    }

    @Test func aSizeChangeWithTheSameTimeIsAChange() throws {
        let dir = try tempDir("fien-dc")
        let url = dir.appending(path: "a.txt")
        let when = Date(timeIntervalSince1970: 1_500_000_000)
        try Data("one\n".utf8).write(to: url)
        try setMTime(url, when)
        let doc = try Document.open(url: url, settings: Settings())
        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd(); try h.write(contentsOf: Data("more\n".utf8)); try h.close()
        try setMTime(url, when)
        #expect(doc.diskChangedExternally())
    }

    @Test func savingIsNotAnExternalChange() throws {
        let dir = try tempDir("fien-dc")
        let url = dir.appending(path: "a.txt")
        try Data("one\n".utf8).write(to: url)
        let doc = try Document.open(url: url, settings: Settings())
        doc.editor.replaceAll(with: "changed\n")
        try doc.save()
        #expect(!doc.diskChangedExternally())
    }
}

// MARK: #38 One status pass, failures keep the last good state

@MainActor
@Suite struct GitStatusFailureTests {
    @Test func aFailedRefreshKeepsBadgesAndBranch() async throws {
        let root = try tempDir("fien-gsf")
        try git(["init", "-q", "-b", "main"], in: root)
        try git(["config", "user.name", "T"], in: root)
        try git(["config", "user.email", "t@example.invalid"], in: root)
        try git(["config", "commit.gpgsign", "false"], in: root)
        try Data("1\n".utf8).write(to: root.appending(path: "a.txt"))
        try git(["add", "."], in: root)
        try git(["commit", "-q", "-m", "1"], in: root)
        // A different size: rewriting the index below must not make the change look racily clean.
        try Data("changed\n".utf8).write(to: root.appending(path: "a.txt"))

        let tree = FileTree(rootURL: root, excludePatterns: [".git"])
        let coordinator = GitCoordinator()
        coordinator.tracksChanges = true
        coordinator.attach(root: root, tree: tree)
        for _ in 0..<300 where coordinator.changedCount == 0 { try await Task.sleep(for: .milliseconds(50)) }
        await coordinator.waitUntilIdle()
        #expect(coordinator.branch == "main")
        #expect(coordinator.changedCount == 1)
        #expect(coordinator.snapshot?.unstaged.map(\.path) == ["a.txt"])
        #expect(tree.node(atRelativePath: "a.txt")?.gitStatus == .modified)
        #expect(coordinator.statusError == nil)

        // A corrupt index makes `git status` fail: nothing shown may be cleared.
        let index = root.appending(path: ".git/index")
        let good = try Data(contentsOf: index)
        try Data("garbage".utf8).write(to: index)
        coordinator.refreshNow()
        await coordinator.waitUntilIdle()
        #expect(coordinator.statusError != nil)
        #expect(coordinator.branch == "main")
        #expect(coordinator.changedCount == 1)
        #expect(coordinator.snapshot?.unstaged.map(\.path) == ["a.txt"])
        #expect(tree.node(atRelativePath: "a.txt")?.gitStatus == .modified)

        // Recovery clears the error.
        try good.write(to: index)
        coordinator.refreshNow()
        await coordinator.waitUntilIdle()
        #expect(coordinator.statusError == nil)
        #expect(coordinator.changedCount == 1)
    }
}
