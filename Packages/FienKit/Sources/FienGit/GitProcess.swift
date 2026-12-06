import Foundation

/// Errors produced by the git runner.
public enum GitError: Error, Sendable, Equatable {
    /// No usable git executable was found.
    case gitNotFound
    /// git exited with a non-zero status.
    case commandFailed(status: Int32, stderr: String)
    /// The process could not be launched.
    case launchFailed(String)
}

/// Output of a finished git invocation.
struct GitOutput: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: Data

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

/// Runs `git` asynchronously at utility QoS. Pipes are drained by readability handlers so no
/// thread blocks and a large output cannot deadlock the child.
enum GitRunner {
    /// Resolved path of the git executable (computed once, lazily, thread-safely).
    static let gitURL: URL? = {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: "/usr/bin/git") {
            return URL(fileURLWithPath: "/usr/bin/git")
        }
        // Fallback: ask xcrun.
        let xcrun = "/usr/bin/xcrun"
        guard fm.isExecutableFile(atPath: xcrun) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xcrun)
        p.arguments = ["--find", "git"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, fm.isExecutableFile(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }()

    /// Caps concurrently running git processes (status refreshes, `git show` per tab, ...).
    static let limiter = AsyncLimiter(limit: 3)

    /// Collects a child's stdout/stderr via readability handlers and its exit via the
    /// termination handler; resumes the continuation once all three have finished.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        private var pending = 3
        private var status: Int32 = 0
        private var cont: CheckedContinuation<GitOutput, Error>?
        /// The process and its pipes, kept alive until every callback has fired: if they were
        /// released when the process exits, a pipe's end-of-file callback could be dropped and
        /// the continuation would never resume.
        private var keepAlive: [AnyObject] = []

        init(_ cont: CheckedContinuation<GitOutput, Error>) { self.cont = cont }

        func retain(_ objects: [AnyObject]) { lock.lock(); keepAlive = objects; lock.unlock() }

        func append(_ d: Data, toErr: Bool) {
            lock.lock(); if toErr { err.append(d) } else { out.append(d) }; lock.unlock()
        }

        func exited(_ s: Int32) {
            lock.lock(); status = s; lock.unlock()
            finishOne()
        }

        func finishOne() {
            lock.lock()
            pending -= 1
            guard pending == 0, let c = cont else { lock.unlock(); return }
            cont = nil
            keepAlive = []
            let result = GitOutput(status: status, stdout: out, stderr: err)
            lock.unlock()
            c.resume(returning: result)
        }

        func fail(_ e: Error) {
            lock.lock(); let c = cont; cont = nil; keepAlive = []; lock.unlock()
            c?.resume(throwing: e)
        }
    }

    /// Runs git with `arguments` in `directory`. Never throws for a non-zero exit status;
    /// inspect `GitOutput.status`. At most `limiter.limit` git processes run at once; no thread
    /// is blocked while waiting (pipes are drained by readability handlers).
    static func run(_ arguments: [String], in directory: URL) async throws -> GitOutput {
        guard let git = gitURL else { throw GitError.gitNotFound }
        return try await limiter.withPermit {
            try await launch(git, arguments, in: directory)
        }
    }

    private static func launch(_ git: URL, _ arguments: [String], in directory: URL) async throws -> GitOutput {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<GitOutput, Error>) in
            let process = Process()
            process.executableURL = git
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.qualityOfService = .utility
            var env = ProcessInfo.processInfo.environment
            env["GIT_OPTIONAL_LOCKS"] = "0"
            env["LC_ALL"] = "C"
            env["GIT_TERMINAL_PROMPT"] = "0"
            env["GIT_PAGER"] = "cat"
            env.removeValue(forKey: "GIT_DIR")
            env.removeValue(forKey: "GIT_WORK_TREE")
            env.removeValue(forKey: "GIT_INDEX_FILE")
            process.environment = env
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = FileHandle.nullDevice
            let c = Collector(cont)
            c.retain([process, outPipe, errPipe])
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; c.finishOne() } else { c.append(d, toErr: false) }
            }
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; c.finishOne() } else { c.append(d, toErr: true) }
            }
            process.terminationHandler = { p in c.exited(p.terminationStatus) }
            do {
                try process.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                c.fail(GitError.launchFailed(String(describing: error)))
            }
        }
    }

    /// Runs git and throws `GitError.commandFailed` on a non-zero exit status.
    static func runChecked(_ arguments: [String], in directory: URL) async throws -> GitOutput {
        let out = try await run(arguments, in: directory)
        guard out.status == 0 else {
            throw GitError.commandFailed(status: out.status, stderr: out.stderrString)
        }
        return out
    }
}

/// An async counting semaphore: at most `limit` bodies run concurrently; the rest wait (FIFO)
/// without blocking a thread.
public actor AsyncLimiter {
    public nonisolated let limit: Int
    public private(set) var inFlight = 0
    /// Highest `inFlight` ever observed (for tests/diagnostics).
    public private(set) var peak = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) { self.limit = max(1, limit) }

    public func acquire() async {
        if inFlight < limit {
            inFlight += 1
            peak = max(peak, inFlight)
            return
        }
        // The releasing task hands its slot over directly, so `inFlight` stays unchanged.
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        if waiters.isEmpty { inFlight -= 1 } else { waiters.removeFirst().resume() }
    }

    public nonisolated func withPermit<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        do {
            let r = try await body()
            await release()
            return r
        } catch {
            await release()
            throw error
        }
    }
}
