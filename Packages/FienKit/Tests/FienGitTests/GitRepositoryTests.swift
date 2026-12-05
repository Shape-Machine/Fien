import Foundation
import Testing
@testable import FienGit

/// A throwaway git repository in a temp directory.
private struct TempRepo {
    let url: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FienGitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        url = base.resolvingSymlinksInPath()
    }

    @discardableResult
    func git(_ args: String...) async throws -> String {
        let out = try await GitRunner.runChecked(args, in: url)
        return out.stdoutString
    }

    func write(_ path: String, _ content: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: file, atomically: true, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    static func initialized() async throws -> TempRepo {
        let repo = try TempRepo()
        try await repo.git("init", "-q", "-b", "main")
        try await repo.git("config", "user.name", "Fien Tests")
        try await repo.git("config", "user.email", "tests@example.invalid")
        try await repo.git("config", "commit.gpgsign", "false")
        return repo
    }
}

@Suite struct GitRepositoryTests {
    @Test func discoverOutsideRepoIsNil() async throws {
        let dir = try TempRepo()
        defer { dir.remove() }
        #expect(await GitRepository.discover(at: dir.url) == nil)
    }

    @Test func discoverFromNestedFileAndFolder() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        try repo.write("src/deep/file.swift", "x")
        let fromFile = try #require(await GitRepository.discover(at: repo.url.appendingPathComponent("src/deep/file.swift")))
        #expect(fromFile.root.path == repo.url.path)
        let fromDir = try #require(await GitRepository.discover(at: repo.url.appendingPathComponent("src")))
        #expect(fromDir.root.path == repo.url.path)
        // A not-yet-existing file still resolves via its existing ancestor.
        let fromMissing = try #require(await GitRepository.discover(at: repo.url.appendingPathComponent("src/new/none.txt")))
        #expect(fromMissing.root.path == repo.url.path)
        #expect(fromFile.relativePath(for: repo.url.appendingPathComponent("src/deep/file.swift")) == "src/deep/file.swift")
    }

    @Test func statusBranchAndHeadContent() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        try repo.write("a.txt", "one\ntwo\n")
        try repo.write("dir/b.txt", "bee\n")
        try repo.write("dir/sub/c.txt", "see\n")
        try repo.write("gone.txt", "bye\n")
        try repo.write("old name.txt", "rename me\n")
        try repo.write(".gitignore", "*.log\n")
        try await repo.git("add", "-A")
        try await repo.git("commit", "-q", "-m", "initial")

        let git = try #require(await GitRepository.discover(at: repo.url))
        #expect(try await git.status().isEmpty)
        #expect(await git.currentBranch() == "main")

        try repo.write("a.txt", "one\nTWO\n")
        try repo.write("dir/sub/c.txt", "changed\n")
        try repo.write("new/untracked file.txt", "hi\n")
        try repo.write("staged.txt", "staged\n")
        try repo.write("debug.log", "ignored\n")
        try await repo.git("add", "staged.txt")
        try FileManager.default.removeItem(at: repo.url.appendingPathComponent("gone.txt"))
        try await repo.git("mv", "old name.txt", "new name.txt")

        let status = try await git.status()
        #expect(status["a.txt"] == .modified)
        #expect(status["dir/sub/c.txt"] == .modified)
        #expect(status["new/untracked file.txt"] == .untracked)
        #expect(status["staged.txt"] == .added)
        #expect(status["gone.txt"] == .deleted)
        #expect(status["new name.txt"] == .renamed)
        #expect(status["old name.txt"] == nil)
        #expect(status["debug.log"] == nil)
        #expect(status["dir/b.txt"] == nil)
        #expect(status.count == 6)

        let withParents = try await git.statusIncludingParents()
        #expect(withParents["dir"] == .modified)
        #expect(withParents["dir/sub"] == .modified)
        #expect(withParents["new"] == .untracked)
        #expect(withParents["a.txt"] == .modified)

        #expect(try await git.headContent(relativePath: "a.txt") == "one\ntwo\n")
        #expect(try await git.headContent(relativePath: "dir/sub/c.txt") == "see\n")
        #expect(try await git.headContent(relativePath: "staged.txt") == nil)
        #expect(try await git.headContent(relativePath: "nope/missing.txt") == nil)
    }

    @Test func detachedHeadShowsShortSHA() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        try repo.write("f.txt", "1\n")
        try await repo.git("add", "-A")
        try await repo.git("commit", "-q", "-m", "c1")
        try repo.write("f.txt", "2\n")
        try await repo.git("commit", "-q", "-am", "c2")
        let sha = try await repo.git("rev-parse", "--short", "HEAD~1").trimmingCharacters(in: .whitespacesAndNewlines)
        try await repo.git("checkout", "-q", "--detach", "HEAD~1")
        let git = try #require(await GitRepository.discover(at: repo.url))
        #expect(await git.currentBranch() == sha)
        #expect(try await git.headContent(relativePath: "f.txt") == "1\n")
    }

    @Test func emptyRepoHasBranchButNoHead() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        try repo.write("x.txt", "x")
        let git = try #require(await GitRepository.discover(at: repo.url))
        #expect(await git.currentBranch() == "main")
        #expect(try await git.headContent(relativePath: "x.txt") == nil)
        #expect(try await git.status() == ["x.txt": .untracked])
    }

    @Test func conflictedMerge() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        try repo.write("dir/f.txt", "base\n")
        try await repo.git("add", "-A")
        try await repo.git("commit", "-q", "-m", "base")
        try await repo.git("checkout", "-q", "-b", "other")
        try repo.write("dir/f.txt", "other\n")
        try await repo.git("commit", "-q", "-am", "other")
        try await repo.git("checkout", "-q", "main")
        try repo.write("dir/f.txt", "main\n")
        try repo.write("dir/added.txt", "new\n")
        try await repo.git("add", "dir/added.txt")
        try await repo.git("commit", "-q", "-am", "main")
        _ = try await GitRunner.run(["merge", "other"], in: repo.url) // fails with conflict
        try repo.write("dir/u.txt", "untracked\n")
        let git = try #require(await GitRepository.discover(at: repo.url))
        let st = try await git.statusIncludingParents()
        #expect(st["dir/f.txt"] == .conflicted)
        #expect(st["dir"] == .conflicted)
        #expect(st["dir/u.txt"] == .untracked)
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let repo = try await TempRepo.initialized()
        defer { repo.remove() }
        let big = String(repeating: "0123456789abcdef\n", count: 200_000) // ~3.4 MB
        try repo.write("big.txt", big)
        try await repo.git("add", "-A")
        try await repo.git("commit", "-q", "-m", "big")
        let git = try #require(await GitRepository.discover(at: repo.url))
        #expect(try await git.headContent(relativePath: "big.txt") == big)
    }

    @Test func parsePorcelain() {
        let raw = "R  new.txt\0old.txt\0 M m.txt\0?? u.txt\0UU c.txt\0A  a.txt\0 D d.txt\0!! i.txt\0"
        let st = GitRepository.parsePorcelainZ(Data(raw.utf8))
        #expect(st == ["new.txt": .renamed, "m.txt": .modified, "u.txt": .untracked, "c.txt": .conflicted,
                       "a.txt": .added, "d.txt": .deleted, "i.txt": .ignored])
    }

    @Test func parentAggregation() {
        let st = GitRepository.addingParents(["a/b/x": .untracked, "a/y": .added, "a/b/z": .modified, "c/d": .renamed])
        #expect(st["a"] == .modified)
        #expect(st["a/b"] == .modified)
        #expect(st["c"] == .modified)
        let st2 = GitRepository.addingParents(["a/x": .untracked, "a/y": .added])
        #expect(st2["a"] == .added)
    }
}
