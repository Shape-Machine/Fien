import Foundation
import Testing
@testable import FienGit

private func sh(_ args: [String], in dir: URL, input: String? = nil) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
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

private func makeRepo(_ files: [String: String], attributes: String? = nil) async throws -> GitRepository {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-rb-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let root = dir.resolvingSymlinksInPath()
    for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.invalid"],
                 ["config", "commit.gpgsign", "false"]] { _ = try sh(args, in: root) }
    if let attributes { try Data(attributes.utf8).write(to: root.appendingPathComponent(".gitattributes")) }
    for (name, text) in files { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
    _ = try sh(["add", "."], in: root)
    _ = try sh(["commit", "-q", "-m", "initial"], in: root)
    return try #require(await GitRepository.discover(at: root))
}

@Suite struct GitRobustnessTests {
    // MARK: Literal pathspecs without leaking into hooks

    @Test func pathspecsAfterDoubleDashAreMadeLiteral() {
        #expect(GitRunner.literalPathspecs(["status", "-z"]) == ["status", "-z"])
        #expect(GitRunner.literalPathspecs(["add", "-A", "--", "a/[id].txt", ":(literal)b"])
                == ["add", "-A", "--", ":(literal)a/[id].txt", ":(literal)b"])
    }

    @Test func hooksDontSeeLiteralPathspecsAndGetAUsefulPATH() async throws {
        let repo = try await makeRepo(["a.txt": "1\n"])
        let envFile = repo.root.appendingPathComponent("hook-env.txt")
        let hook = repo.root.appendingPathComponent(".git/hooks/pre-commit")
        try Data("#!/bin/sh\nenv > '\(envFile.path)'\nexit 0\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try Data("2\n".utf8).write(to: repo.root.appendingPathComponent("a.txt"))
        try await repo.stage(["a.txt"])
        try await repo.commit(message: "two")
        let env = try String(contentsOf: envFile, encoding: .utf8)
        #expect(!env.contains("GIT_LITERAL_PATHSPECS"))
        let path = env.split(separator: "\n").first { $0.hasPrefix("PATH=") } ?? ""
        #expect(path.contains("/opt/homebrew/bin") && path.contains("/usr/local/bin"))
    }

    @Test func pathMergeKeepsShellOrderAndAddsFallbacks() {
        let p = LoginShellPath.merge(shell: ["/Users/x/.volta/bin", "/usr/bin"], inherited: "/usr/bin:/bin")
        #expect(p == "/Users/x/.volta/bin:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin:/usr/sbin:/sbin")
        #expect(LoginShellPath.merge(shell: nil, inherited: nil) == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    }

    // MARK: Symlinks

    @Test func hunkOperationsRefuseSymlinks() async throws {
        let repo = try await makeRepo(["target.txt": "one\ntwo\n"])
        let link = repo.root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")
        _ = try sh(["add", "link.txt"], in: repo.root)
        _ = try sh(["commit", "-q", "-m", "link"], in: repo.root)
        let target = repo.root.appendingPathComponent("target.txt")
        try Data("one\nTWO\n".utf8).write(to: target)

        for op in 0..<3 {
            do {
                switch op {
                case 0: try await repo.revert(LineSelection(old: [1], new: [1]), in: "link.txt")
                case 1: try await repo.stage(LineSelection(old: [1], new: [1]), in: "link.txt")
                default: try await repo.unstage(LineSelection(old: [0]), in: "link.txt")
                }
                Issue.record("operation \(op) on a symlink should have failed")
            } catch let e as GitCommandError {
                #expect(e.message.contains("symbolic link"))
            }
        }
        // Neither the link's target nor the link's staged blob changed.
        #expect(try String(contentsOf: target, encoding: .utf8) == "one\nTWO\n")
        #expect(try await repo.indexMode(of: "link.txt") == "120000")
        #expect(try await repo.content(of: "link.txt", at: nil) == "target.txt")
    }

    // MARK: HEAD text with filters

    @Test func headBlobAppliesEolAttributes() async throws {
        let repo = try await makeRepo(["a.txt": "one\ntwo\n"], attributes: "*.txt eol=crlf\n")
        // Stored with LF; checked out (and compared) with CRLF.
        #expect(try await repo.contentData(of: "a.txt", at: "HEAD") == Data("one\ntwo\n".utf8))
        #expect(try await repo.headBlob(relativePath: "a.txt") == .data(Data("one\r\ntwo\r\n".utf8)))
        #expect(try await repo.headBlob(relativePath: "missing.txt") == .missing)
    }

    @Test func headBlobRecognizesUnsmudgedLFSPointers() async throws {
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 12345\n"
        let repo = try await makeRepo(["big.bin": pointer])
        #expect(try await repo.headBlob(relativePath: "big.bin") == .lfsPointer(Data(pointer.utf8)))
        #expect(!GitRepository.isLFSPointer(Data("plain text\n".utf8)))
    }

    // MARK: Serialized index writes

    @Test func wholeFileAndHunkOperationsDontRace() async throws {
        let repo = try await makeRepo(["a.txt": "1\n2\n3\n", "b.txt": "x\n"])
        try Data("1\nB\n3\n".utf8).write(to: repo.root.appendingPathComponent("a.txt"))
        try Data("y\n".utf8).write(to: repo.root.appendingPathComponent("b.txt"))
        // Without one queue for every index writer these collide on index.lock (or a hunk write
        // based on a stale index read undoes a whole-file stage).
        for _ in 0..<5 {
            try await withThrowingTaskGroup(of: Void.self) { g in
                g.addTask { try await repo.stage(["b.txt"]) }
                g.addTask { try await repo.stage(LineSelection(old: [1], new: [1]), in: "a.txt") }
                g.addTask { try await repo.unstage(["b.txt"]) }
                g.addTask { try await repo.stage(["b.txt"]) }
                try await g.waitForAll()
            }
            try await repo.unstage(["a.txt"])
        }
        try await repo.stage(LineSelection(old: [1], new: [1]), in: "a.txt")
        #expect(try await repo.content(of: "a.txt", at: nil) == "1\nB\n3\n")
        #expect(try await repo.content(of: "b.txt", at: nil) == "y\n")
    }

    @Test func metadataDirectoriesOfALinkedWorktree() async throws {
        let repo = try await makeRepo(["a.txt": "1\n"])
        let wt = repo.root.deletingLastPathComponent().appendingPathComponent("wt-\(UUID().uuidString)")
        _ = try sh(["worktree", "add", "-q", "-b", "side", wt.path], in: repo.root)
        let linked = try #require(await GitRepository.discover(at: wt))
        let dirs = await linked.metadataDirectories().map(\.path)
        let common = repo.root.appendingPathComponent(".git").path
        #expect(dirs.count == 2)
        #expect(dirs.contains(common))
        #expect(dirs.contains { $0.hasPrefix(common + "/worktrees/") })
    }
}
