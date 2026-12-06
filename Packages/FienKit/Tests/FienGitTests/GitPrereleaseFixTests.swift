import Foundation
import Testing
@testable import FienGit

@discardableResult
private func sh(_ args: [String], in dir: URL) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = args
    p.currentDirectoryURL = dir
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0, "git \(args)")
    return String(decoding: data, as: UTF8.self)
}

private func makeRepo(_ files: [String: String], executable: Set<String> = []) async throws -> GitRepository {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-pr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let root = dir.resolvingSymlinksInPath()
    for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.invalid"],
                 ["config", "commit.gpgsign", "false"]] { try sh(args, in: root) }
    for (name, text) in files {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if executable.contains(name) { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }
    try sh(["add", "."], in: root)
    try sh(["commit", "-q", "-m", "initial"], in: root)
    return try #require(await GitRepository.discover(at: root))
}

private func indexEntry(_ repo: GitRepository, _ path: String) throws -> String {
    try sh(["ls-files", "-s", "--", path], in: repo.root).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: #33 Partial staging of deleted files and file modes

@Suite struct PartialStagingDeletionTests {
    @Test func stagingEveryHunkOfADeletedFileStagesTheDeletion() async throws {
        let repo = try await makeRepo(["a.txt": "one\ntwo\n", "b.txt": "keep\n"])
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("a.txt"))
        let hunks = PartialStaging.hunks(old: "one\ntwo\n", new: "")
        try await repo.stage(.hunk(try #require(hunks.first)), in: "a.txt", expecting: DiffSides(old: "one\ntwo\n", new: ""))
        #expect(try indexEntry(repo, "a.txt").isEmpty)
        let staged = try sh(["diff", "--cached", "--name-status"], in: repo.root)
        #expect(staged.trimmingCharacters(in: .whitespacesAndNewlines) == "D\ta.txt")
    }

    @Test func stagingPartOfADeletedExecutableKeepsItsMode() async throws {
        let repo = try await makeRepo(["run.sh": "a\nb\nc\n"], executable: ["run.sh"])
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("run.sh"))
        try await repo.stage(LineSelection(old: [0]), in: "run.sh")
        #expect(try indexEntry(repo, "run.sh").hasPrefix("100755 "))
        #expect(try await repo.content(of: "run.sh", at: nil) == "b\nc\n")
    }

    @Test func stagingLinesOfAnExecutableKeepsItsMode() async throws {
        let repo = try await makeRepo(["run.sh": "a\nb\n"], executable: ["run.sh"])
        let url = repo.root.appendingPathComponent("run.sh")
        try Data("a\nB\nc\n".utf8).write(to: url)
        try await repo.stage(LineSelection(old: [1], new: [1]), in: "run.sh")
        #expect(try indexEntry(repo, "run.sh").hasPrefix("100755 "))
    }

    @Test func unstagingPartOfAStagedDeletionUsesHeadsMode() async throws {
        let repo = try await makeRepo(["run.sh": "a\nb\nc\n"], executable: ["run.sh"])
        try sh(["rm", "-q", "--cached", "run.sh"], in: repo.root)
        // Unstage the deletion of the first line only: the index gets back a one-line file.
        try await repo.unstage(LineSelection(old: [0]), in: "run.sh")
        #expect(try indexEntry(repo, "run.sh").hasPrefix("100755 "))
        #expect(try await repo.content(of: "run.sh", at: nil) == "a\n")
        // Unstaging the rest restores HEAD's entry exactly.
        try await repo.unstage(LineSelection(old: [1, 2]), in: "run.sh")
        let staged = try sh(["diff", "--cached", "--name-status"], in: repo.root)
        #expect(staged.isEmpty)
    }

    @Test func revertingLinesOfADeletedFileRecreatesIt() async throws {
        let repo = try await makeRepo(["run.sh": "a\nb\n"], executable: ["run.sh"])
        let url = repo.root.appendingPathComponent("run.sh")
        try FileManager.default.removeItem(at: url)
        let text = try await repo.revert(LineSelection(old: [1]), in: "run.sh")
        #expect(text == "b\n")
        #expect(try String(contentsOf: url, encoding: .utf8) == "b\n")
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o755)
    }
}

// MARK: #65 Atomic hunk revert

@Suite struct AtomicRevertTests {
    @Test func revertReplacesTheFileAndKeepsPermissions() async throws {
        let repo = try await makeRepo(["a.sh": "one\ntwo\nthree\n"])
        let url = repo.root.appendingPathComponent("a.sh")
        try Data("one\nTWO\nthree\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: url.path)
        let text = try await repo.revert(LineSelection(old: [1], new: [1]), in: "a.sh")
        #expect(text == "one\ntwo\nthree\n")
        #expect(try String(contentsOf: url, encoding: .utf8) == text)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o750)
        // No temporary file is left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: repo.root.path).filter { $0.contains(".fien-") }
        #expect(leftovers.isEmpty)
    }

    @Test func replaceRefusesSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-at-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("target.txt")
        try Data("target\n".utf8).write(to: target)
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: GitCommandError.self) {
            try GitRepository.replaceAtomically(link, with: Data("x\n".utf8), permissions: 0o644)
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == "target\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: link.path)
        #expect(attrs[.type] as? FileAttributeType == .typeSymbolicLink)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["link.txt", "target.txt"])
    }
}

// MARK: #34 / #35 Commits

@Suite struct CommitFixTests {
    @Test func messageLinesStartingWithHashAreKept() async throws {
        let repo = try await makeRepo(["a.txt": "1\n"])
        // A commit template must not leak into the message either.
        let template = repo.root.appendingPathComponent(".tmpl")
        try Data("# template text\nTemplate body\n".utf8).write(to: template)
        try sh(["config", "commit.template", template.path], in: repo.root)
        try Data("2\n".utf8).write(to: repo.root.appendingPathComponent("a.txt"))
        try await repo.stage(["a.txt"])
        let message = "#123 Fix crash\n\nCloses #4.\n# not a comment\n"
        try await repo.commit(message: "\n" + message + "\n\n")
        let logged = try sh(["log", "-1", "--format=%B"], in: repo.root)
        #expect(logged == message + "\n")
    }

    @Test func runsWithoutATimeLimitRunToCompletion() async throws {
        let out = try await GitRunner.launch(URL(fileURLWithPath: "/bin/sleep"), ["0.5"],
                                             in: FileManager.default.temporaryDirectory, timeout: nil)
        #expect(out.status == 0)
        #expect(GitRepository.hookTimeout == nil)
    }

    @Test func aSlowCommitHookCanBeCancelled() async throws {
        let repo = try await makeRepo(["a.txt": "1\n"])
        let hook = repo.root.appendingPathComponent(".git/hooks/pre-commit")
        try Data("#!/bin/sh\nexec sleep 20\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try Data("2\n".utf8).write(to: repo.root.appendingPathComponent("a.txt"))
        try await repo.stage(["a.txt"])
        let start = Date()
        let task = Task { try await repo.commit(message: "slow") }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(start) < 8)
    }
}

// MARK: #66 SIGPIPE

@Suite struct StdinPipeTests {
    @Test func aProcessThatIgnoresItsInputDoesNotKillUs() async throws {
        // 4 MB is far more than a pipe buffer: the write fails with EPIPE once `true` exits.
        let input = Data(repeating: 0x61, count: 4 << 20)
        do {
            let out = try await GitRunner.launch(URL(fileURLWithPath: "/usr/bin/true"), [],
                                                 in: FileManager.default.temporaryDirectory, input: input, timeout: 10)
            Issue.record("expected inputNotConsumed, got status \(out.status)")
        } catch let e as GitError {
            #expect(e == .inputNotConsumed)
        }
    }

    @Test func inputIsStillDelivered() async throws {
        let out = try await GitRunner.launch(URL(fileURLWithPath: "/bin/cat"), [],
                                             in: FileManager.default.temporaryDirectory, input: Data("hello".utf8), timeout: 10)
        #expect(out.stdoutString == "hello")
    }
}

// MARK: #36 Non-ASCII paths in history

@Suite struct HistoryPathTests {
    @Test func historyKeepsNonASCIIPathsAndRenames() async throws {
        let repo = try await makeRepo(["café.txt": "a\n"])
        try sh(["mv", "café.txt", "naïve\tname.txt"], in: repo.root)
        try sh(["commit", "-q", "-m", "#1 rename"], in: repo.root)
        try Data("a\nb\n".utf8).write(to: repo.root.appendingPathComponent("naïve\tname.txt"))
        try sh(["commit", "-q", "-am", "edit"], in: repo.root)
        let h = try await repo.history(of: "naïve\tname.txt")
        #expect(h.map(\.subject) == ["edit", "#1 rename", "initial"])
        #expect(h[0].path == "naïve\tname.txt" && h[0].previousPath == nil)
        #expect(h[1].path == "naïve\tname.txt" && h[1].previousPath == "café.txt")
        #expect(h[2].path == "café.txt")
        // The paths are usable for showing the file at each commit.
        #expect(try await repo.content(of: h[2].path, at: h[2].oid) == "a\n")
    }
}

// MARK: #38 One status pass

@Suite struct SnapshotStatusTests {
    @Test func fileStatusesMatchPorcelainV1() async throws {
        let repo = try await makeRepo(["m.txt": "1\n", "d.txt": "1\n", "r.txt": "rename me\n", "dir/x.txt": "1\n", "s.txt": "1\n"])
        let root = repo.root
        try Data("2\n".utf8).write(to: root.appendingPathComponent("m.txt"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("d.txt"))
        try sh(["mv", "r.txt", "renamed.txt"], in: root)
        try Data("new\n".utf8).write(to: root.appendingPathComponent("dir/new.txt"))
        try Data("2\n".utf8).write(to: root.appendingPathComponent("dir/x.txt"))
        try Data("added\n".utf8).write(to: root.appendingPathComponent("added.txt"))
        try sh(["add", "added.txt"], in: root)
        try Data("2\n".utf8).write(to: root.appendingPathComponent("s.txt"))
        try sh(["add", "s.txt"], in: root)
        try Data("3\n".utf8).write(to: root.appendingPathComponent("s.txt"))
        let v1 = try await repo.statusIncludingParents()
        let snap = try await repo.snapshot()
        #expect(snap.fileStatusesIncludingParents == v1)
        #expect(v1["renamed.txt"] == .renamed && v1["dir"] == .modified && v1["dir/new.txt"] == .untracked)
        #expect(snap.headState.branch == "main")
        #expect(snap.headState.oid == (await repo.headState()).oid)
    }
}
