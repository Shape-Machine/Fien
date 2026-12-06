import Foundation
import Testing
@testable import FienGit

private func sh(_ args: [String], in dir: URL) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = args
    p.currentDirectoryURL = dir
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0, "git \(args)")
}

/// A fresh repository with one commit of `files`.
private func makeRepo(_ files: [String: String] = ["a.txt": "one\ntwo\nthree\n"]) async throws -> GitRepository {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-sc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let root = dir.resolvingSymlinksInPath()
    for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.invalid"],
                 ["config", "commit.gpgsign", "false"]] { try sh(args, in: root) }
    for (name, text) in files { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
    if !files.isEmpty {
        try sh(["add", "."], in: root)
        try sh(["commit", "-q", "-m", "initial"], in: root)
    }
    return try #require(await GitRepository.discover(at: root))
}

private func write(_ repo: GitRepository, _ name: String, _ text: String) throws {
    try Data(text.utf8).write(to: repo.root.appendingPathComponent(name))
}

@Suite struct PorcelainV2Tests {
    @Test func parsesBranchesAndAreas() {
        let raw = [
            "# branch.oid 1234567890abcdef", "# branch.head main", "# branch.upstream origin/main", "# branch.ab +2 -1",
            "1 M. N... 100644 100644 100644 aaa bbb staged.txt",
            "1 .M N... 100644 100644 100644 aaa bbb work.txt",
            "1 MM N... 100644 100644 100644 aaa bbb both.txt",
            "2 R. N... 100644 100644 100644 aaa bbb R100 new name.txt", "old name.txt",
            "u UU N... 100644 100644 100644 100644 a b c conflict.txt",
            "? new dir/file.txt",
        ].joined(separator: "\0") + "\0"
        let s = GitRepository.parsePorcelainV2(Data(raw.utf8))
        #expect(s.branch == "main" && s.upstream == "origin/main" && s.ahead == 2 && s.behind == 1)
        #expect(s.oid == "1234567890abcdef")
        #expect(s.staged.map(\.path) == ["both.txt", "new name.txt", "staged.txt"])
        #expect(s.staged.first { $0.path == "new name.txt" }?.originalPath == "old name.txt")
        #expect(s.staged.first { $0.path == "new name.txt" }?.code == "R")
        #expect(Set(s.unstaged.map(\.path)) == ["work.txt", "both.txt", "conflict.txt", "new dir/file.txt"])
        #expect(s.changes.first { $0.area == .conflicted }?.code == "U")
        #expect(s.changes.first { $0.area == .untracked }?.path == "new dir/file.txt")
    }

    @Test func initialAndDetachedHeads() {
        let s = GitRepository.parsePorcelainV2(Data("# branch.oid (initial)\0# branch.head (detached)\0".utf8))
        #expect(s.oid == nil && s.branch == nil && s.headLabel == "No commits")
    }
}

@Suite struct PartialStagingTests {
    @Test func appliesSelectedLinesOnly() {
        let old = "a\nb\nc\nd\n"
        let new = "a\nB\nc\nd\ne\n"
        let hunks = PartialStaging.hunks(old: old, new: new)
        #expect(hunks == [DiffHunk(old: 1..<2, new: 1..<2), DiffHunk(old: 4..<4, new: 4..<5)])
        // Only the appended line.
        #expect(PartialStaging.apply(old: old, new: new, selection: .hunk(hunks[1])) == "a\nb\nc\nd\ne\n")
        // Only the modification.
        #expect(PartialStaging.apply(old: old, new: new, selection: .hunk(hunks[0])) == "a\nB\nc\nd\n")
        // Only the deletion half of the modification: b removed, B not added.
        #expect(PartialStaging.apply(old: old, new: new, selection: LineSelection(old: [1])) == "a\nc\nd\n")
        // Everything, and nothing.
        #expect(PartialStaging.apply(old: old, new: new, selection: LineSelection(old: [1], new: [1, 4])) == new)
        #expect(PartialStaging.apply(old: old, new: new, selection: LineSelection()) == old)
        // Inverted: every change except the selected one.
        #expect(PartialStaging.apply(old: old, new: new, selection: .hunk(hunks[1]), invert: true) == "a\nB\nc\nd\n")
    }

    @Test func missingFinalNewlines() {
        // A line added after a last line that had no newline.
        #expect(PartialStaging.apply(old: "a", new: "a\nb", selection: LineSelection(new: [1])) == "a\nb")
        #expect(PartialStaging.lines("x\ny") == ["x\n", "y"])
        #expect(PartialStaging.lines("") == [])
        #expect(PartialStaging.hunks(old: "a\n", new: "a").count == 1)
    }
}

@Suite struct SourceControlRepoTests {
    @Test func stageUnstageCommitAndAmend() async throws {
        let repo = try await makeRepo()
        try write(repo, "a.txt", "one\nTWO\nthree\n")
        try write(repo, "b.txt", "new\n")
        var s = try await repo.snapshot()
        #expect(s.branch == "main")
        #expect(s.unstaged.map(\.path) == ["a.txt", "b.txt"])
        #expect(s.unstaged.first { $0.path == "b.txt" }?.area == .untracked)

        try await repo.stage(["a.txt", "b.txt"])
        s = try await repo.snapshot()
        #expect(s.staged.map(\.path) == ["a.txt", "b.txt"] && s.unstaged.isEmpty)

        try await repo.unstage(["b.txt"])
        s = try await repo.snapshot()
        #expect(s.staged.map(\.path) == ["a.txt"])

        try await repo.commit(message: "Change two\n\nBody line")
        #expect(await repo.lastCommitMessage() == "Change two\n\nBody line")
        try await repo.stage(["b.txt"])
        try await repo.commit(message: "Change two, add b", amend: true)
        #expect(await repo.lastCommitMessage() == "Change two, add b")
        s = try await repo.snapshot()
        #expect(s.changes.isEmpty)
        #expect(try await repo.content(of: "b.txt", at: "HEAD") == "new\n")
        #expect(try await repo.history(of: "a.txt").count == 2)   // amended, not a third commit
    }

    @Test func commitFailsWithGitsMessageWhenNothingIsStaged() async throws {
        let repo = try await makeRepo()
        await #expect(throws: GitCommandError.self) { try await repo.commit(message: "nothing") }
    }

    @Test func discardIsPermanent() async throws {
        let repo = try await makeRepo()
        try write(repo, "a.txt", "changed\n")
        try write(repo, "junk.txt", "x\n")
        try await repo.discard(tracked: ["a.txt"], untracked: ["junk.txt"])
        #expect(try repo.workingText(of: "a.txt") == "one\ntwo\nthree\n")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("junk.txt").path))
    }

    @Test func pathsWithGlobCharactersAreLiteral() async throws {
        // `[id].txt` as a pattern matches `i.txt` and `d.txt`: those must be left alone.
        let repo = try await makeRepo(["[id].txt": "a\n", "i.txt": "b\n", "d.txt": "c\n"])
        for f in ["[id].txt", "i.txt", "d.txt"] { try write(repo, f, "edited\n") }
        try write(repo, "[s].new", "x\n")
        try write(repo, "s.new", "keep\n")
        try await repo.discard(tracked: ["[id].txt"], untracked: ["[s].new"])
        #expect(try repo.workingText(of: "[id].txt") == "a\n")
        #expect(try repo.workingText(of: "i.txt") == "edited\n")
        #expect(try repo.workingText(of: "d.txt") == "edited\n")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent("[s].new").path))
        #expect(try repo.workingText(of: "s.new") == "keep\n")
        try write(repo, "[id].txt", "edited again\n")
        try await repo.stage(["[id].txt"])
        let staged = try await repo.snapshot().staged.map(\.path)
        #expect(staged == ["[id].txt"])
    }

    @Test func partialStagingRefusesWhenTheFileMovedOn() async throws {
        let repo = try await makeRepo()
        try write(repo, "a.txt", "one\nTWO\nthree\n")
        let shown = DiffSides(old: "one\ntwo\nthree\n", new: "one\nTWO\nthree\n")
        // The file is saved again before the click: line numbers no longer match.
        try write(repo, "a.txt", "zero\none\nTWO\nthree\n")
        await #expect(throws: GitCommandError.self) {
            try await repo.revert(LineSelection(old: [1], new: [1]), in: "a.txt", expecting: shown)
        }
        await #expect(throws: GitCommandError.self) {
            try await repo.stage(LineSelection(old: [1], new: [1]), in: "a.txt", expecting: shown)
        }
        #expect(try repo.workingText(of: "a.txt") == "zero\none\nTWO\nthree\n")
        #expect(try await repo.content(of: "a.txt", at: nil) == "one\ntwo\nthree\n")
        // With the current texts it goes through.
        let now = DiffSides(old: "one\ntwo\nthree\n", new: "zero\none\nTWO\nthree\n")
        try await repo.stage(LineSelection(new: [0]), in: "a.txt", expecting: now)
        #expect(try await repo.content(of: "a.txt", at: nil) == "zero\none\ntwo\nthree\n")
    }

    @Test func concurrentPartialStagesDontUndoEachOther() async throws {
        let repo = try await makeRepo(["a.txt": "1\n2\n3\n4\n"])
        try write(repo, "a.txt", "1\nB\n3\nD\n")
        async let first: Void = repo.stage(LineSelection(old: [1], new: [1]), in: "a.txt")
        async let second: Void = repo.stage(LineSelection(old: [3], new: [3]), in: "a.txt")
        _ = try await (first, second)
        // Run one at a time, the second sees the first's index and both changes stay staged.
        let index = try await repo.content(of: "a.txt", at: nil)
        #expect(index == "1\nB\n3\nD\n")
    }

    @Test func stageAndUnstageLines() async throws {
        let repo = try await makeRepo()
        try write(repo, "a.txt", "zero\none\nTWO\nthree\nfour\n")
        // Stage only the added first line.
        try await repo.stage(LineSelection(new: [0]), in: "a.txt")
        #expect(try await repo.content(of: "a.txt", at: nil) == "zero\none\ntwo\nthree\n")
        // Stage the rest, then unstage just "four".
        try await repo.stage(["a.txt"])
        try await repo.unstage(LineSelection(new: [4]), in: "a.txt")
        #expect(try await repo.content(of: "a.txt", at: nil) == "zero\none\nTWO\nthree\n")
        #expect(try repo.workingText(of: "a.txt") == "zero\none\nTWO\nthree\nfour\n")   // working tree untouched
    }

    @Test func stagingLinesOfANewFile() async throws {
        let repo = try await makeRepo()
        try write(repo, "n.txt", "1\n2\n")
        try await repo.stage(LineSelection(new: [1]), in: "n.txt")
        #expect(try await repo.content(of: "n.txt", at: nil) == "2\n")
        try await repo.unstage(LineSelection(new: [0]), in: "n.txt")
        let s = try await repo.snapshot()
        #expect(!s.staged.contains { $0.path == "n.txt" })   // nothing left: back to untracked
    }

    @Test func revertLines() async throws {
        let repo = try await makeRepo()
        try write(repo, "a.txt", "one\nTWO\nthree\nfour\n")
        let text = try await repo.revert(LineSelection(old: [1], new: [1]), in: "a.txt")
        #expect(text == "one\ntwo\nthree\nfour\n")
        #expect(try repo.workingText(of: "a.txt") == text)
    }

    @Test func branchesCreateAndSwitch() async throws {
        let repo = try await makeRepo()
        try await repo.createBranch("feature/x")
        var s = try await repo.snapshot()
        #expect(s.branch == "feature/x")
        let branches = try await repo.branches()
        #expect(Set(branches.map(\.name)) == ["main", "feature/x"])
        #expect(branches.first { $0.isCurrent }?.name == "feature/x")
        try await repo.switchTo(try #require(branches.first { $0.name == "main" }))
        s = try await repo.snapshot()
        #expect(s.branch == "main")
        #expect(await repo.isValidBranchName("ok-name"))
        #expect(await !repo.isValidBranchName("bad name"))
    }

    @Test func switchBlockedByLocalChangesThenStash() async throws {
        let repo = try await makeRepo()
        try await repo.createBranch("other")
        try write(repo, "a.txt", "other\n")
        try await repo.stage(["a.txt"]); try await repo.commit(message: "other")
        try await repo.switchTo(GitBranch(name: "main", isRemote: false, isCurrent: false))
        try write(repo, "a.txt", "local edit\n")
        do {
            try await repo.switchTo(GitBranch(name: "other", isRemote: false, isCurrent: false))
            Issue.record("switch should have failed")
        } catch let e as GitCommandError {
            #expect(e.blocksCheckout)
        }
        try await repo.stash(message: "Fien test")
        try await repo.switchTo(GitBranch(name: "other", isRemote: false, isCurrent: false))
        #expect(try await repo.snapshot().branch == "other")
    }

    @Test func pushPullFetchWithALocalRemote() async throws {
        let remoteDir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        try sh(["init", "-q", "--bare", "-b", "main"], in: remoteDir)
        let repo = try await makeRepo()
        try sh(["remote", "add", "origin", remoteDir.path], in: repo.root)
        try await repo.push()                       // first push sets the upstream
        var s = try await repo.snapshot()
        #expect(s.upstream == "origin/main" && s.ahead == 0)
        try write(repo, "a.txt", "pushed\n")
        try await repo.stage(["a.txt"]); try await repo.commit(message: "two")
        s = try await repo.snapshot()
        #expect(s.ahead == 1)
        try await repo.push()
        try await repo.fetch()
        try await repo.pull()
        s = try await repo.snapshot()
        #expect(s.ahead == 0 && s.behind == 0)
    }

    @Test func historyFollowsRenames() async throws {
        let repo = try await makeRepo()
        try sh(["mv", "a.txt", "b.txt"], in: repo.root)
        try sh(["commit", "-q", "-m", "rename"], in: repo.root)
        let h = try await repo.history(of: "b.txt")
        #expect(h.map(\.subject) == ["rename", "initial"])
        #expect(h[0].path == "b.txt" && h[0].previousPath == "a.txt")
        #expect(h[1].path == "a.txt")
    }
}
