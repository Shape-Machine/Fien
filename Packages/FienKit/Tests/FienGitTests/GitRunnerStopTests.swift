import Foundation
import Testing
@testable import FienGit

/// A hung git must not hold a runner slot forever: runs time out, and cancelling the caller
/// terminates the process.
@Suite struct GitRunnerStopTests {
    private let sleep = URL(fileURLWithPath: "/bin/sleep")
    private let dir = URL(fileURLWithPath: NSTemporaryDirectory())

    @Test func runsTimeOut() async throws {
        let start = Date()
        await #expect(throws: GitError.timedOut) {
            _ = try await GitRunner.launch(sleep, ["30"], in: dir, timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func cancellingTerminatesTheProcess() async throws {
        let start = Date()
        let task = Task { try await GitRunner.launch(sleep, ["30"], in: dir) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func alreadyCancelledRunsDoNotStart() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GitRunner.launch(sleep, ["30"], in: dir)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func normalRunsAreUnaffected() async throws {
        let out = try await GitRunner.launch(URL(fileURLWithPath: "/bin/echo"), ["hi"], in: dir, timeout: 5)
        #expect(out.status == 0)
        #expect(out.stdoutString == "hi\n")
    }
}
