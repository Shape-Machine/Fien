import Foundation
import Synchronization
import Testing
@testable import FienGit

private func makeRepo() async throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("FienGitPerf-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let u = url.resolvingSymlinksInPath()
    for args in [["init", "-q", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.invalid"],
                 ["config", "commit.gpgsign", "false"]] {
        _ = try await GitRunner.runChecked(args, in: u)
    }
    return u
}

private func git(_ repo: URL, _ args: String...) async throws -> String {
    try await GitRunner.runChecked(args, in: repo).stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
}

@Suite struct AsyncLimiterTests {
    @Test func capsInFlightCount() async throws {
        let limiter = AsyncLimiter(limit: 3)
        final class Box: Sendable { let current = Mutex(0); let maxSeen = Mutex(0) }
        let box = Box()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await limiter.withPermit {
                        let n = box.current.withLock { $0 += 1; return $0 }
                        box.maxSeen.withLock { $0 = max($0, n) }
                        try await Task.sleep(for: .milliseconds(30))
                        box.current.withLock { $0 -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(box.maxSeen.withLock { $0 } == 3)
        #expect(await limiter.peak == 3)
        #expect(await limiter.inFlight == 0)
    }

    @Test func releasesPermitOnError() async throws {
        struct Boom: Error {}
        let limiter = AsyncLimiter(limit: 1)
        await #expect(throws: Boom.self) { try await limiter.withPermit { throw Boom() } }
        let v = try await limiter.withPermit { 42 }
        #expect(v == 42)
        #expect(await limiter.inFlight == 0)
    }

    @Test func gitRunnerNeverExceedsThreeProcesses() async throws {
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for _ in 0..<10 { group.addTask { try await GitRunner.run(["--version"], in: FileManager.default.temporaryDirectory).status } }
            for try await s in group { #expect(s == 0) }
        }
        #expect(await GitRunner.limiter.peak <= 3)
    }
}

@Suite struct HeadStateTests {
    @Test func headStateTracksCommitsBranchesAndDetachedHead() async throws {
        let repo = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let r = GitRepository(root: repo)
        // Unborn branch.
        var s = await r.headState()
        #expect(s == GitRepository.HeadState(oid: nil, branch: "main"))

        try "a".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await git(repo, "add", ".")
        _ = try await git(repo, "commit", "-q", "-m", "1")
        let c1 = try await git(repo, "rev-parse", "HEAD")
        s = await r.headState()
        #expect(s == GitRepository.HeadState(oid: c1, branch: "main"))
        #expect(GitRepository.readHeadFromFiles(root: repo) == s)   // no process needed

        // Packed refs.
        _ = try await git(repo, "pack-refs", "--all")
        #expect(await r.headState() == GitRepository.HeadState(oid: c1, branch: "main"))

        // New commit on another branch.
        _ = try await git(repo, "checkout", "-q", "-b", "feature")
        try "b".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        _ = try await git(repo, "commit", "-q", "-am", "2")
        let c2 = try await git(repo, "rev-parse", "HEAD")
        #expect(c2 != c1)
        #expect(await r.headState() == GitRepository.HeadState(oid: c2, branch: "feature"))

        // Detached.
        _ = try await git(repo, "checkout", "-q", "--detach", c1)
        let d = await r.headState()
        #expect(d.oid == c1)
        #expect(d.branch == String(c1.prefix(7)))
    }
}
