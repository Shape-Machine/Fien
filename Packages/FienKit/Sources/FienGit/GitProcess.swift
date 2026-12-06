import Foundation

/// Errors produced by the git runner.
public enum GitError: Error, Sendable, Equatable {
    /// No usable git executable was found.
    case gitNotFound
    /// git exited with a non-zero status.
    case commandFailed(status: Int32, stderr: String)
    /// The process could not be launched.
    case launchFailed(String)
    /// git ran longer than `GitRunner.timeout` and was stopped.
    case timedOut
    /// git exited before reading all of its standard input (the write failed with EPIPE).
    case inputNotConsumed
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
        private weak var process: Process?
        /// Set when the run is stopped (timeout or cancellation): the run throws it.
        private var stopError: Error?
        /// Set when writing standard input failed (git closed it early).
        private var inputError: Error?

        init(_ cont: CheckedContinuation<GitOutput, Error>) { self.cont = cont }

        /// Records the process to stop. Returns false if the run was already stopped.
        func attach(_ p: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            process = p
            return stopError == nil && cont != nil
        }

        /// Stops the run: terminates git and throws `error` once its pipes close, or after a
        /// short grace period if a child of git keeps them open.
        func stop(with error: Error) {
            lock.lock()
            guard cont != nil, stopError == nil else { lock.unlock(); return }
            stopError = error
            let p = process
            lock.unlock()
            if let p, p.isRunning { p.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in fail(error) }
        }

        func retain(_ objects: [AnyObject]) { lock.lock(); keepAlive = objects; lock.unlock() }

        func inputFailed(_ e: Error) { lock.lock(); inputError = e; lock.unlock() }

        /// The run also waits for standard input to be written (or to fail).
        func expectInput() { lock.lock(); pending += 1; lock.unlock() }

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
            let stopped = stopError
            let inputFailed = inputError != nil
            lock.unlock()
            if let stopped { c.resume(throwing: stopped) }
            // A failing git explains itself on stderr; a "successful" one that ignored its input
            // did not do what was asked.
            else if inputFailed && result.status == 0 { c.resume(throwing: GitError.inputNotConsumed) }
            else { c.resume(returning: result) }
        }

        func fail(_ e: Error) {
            lock.lock(); let c = cont; cont = nil; keepAlive = []; lock.unlock()
            c?.resume(throwing: e)
        }
    }

    /// Runs git with `arguments` in `directory`. Never throws for a non-zero exit status;
    /// inspect `GitOutput.status`. At most `limiter.limit` git processes run at once; no thread
    /// is blocked while waiting (pipes are drained by readability handlers).
    /// `timeout` nil: no time limit (commands that run hooks); the run still stops when the
    /// calling task is cancelled.
    static func run(_ arguments: [String], in directory: URL, input: Data? = nil,
                    timeout: TimeInterval? = GitRunner.timeout) async throws -> GitOutput {
        guard let git = gitURL else { throw GitError.gitNotFound }
        let args = literalPathspecs(arguments)
        let path = await LoginShellPath.shared.path()
        return try await limiter.withPermit {
            try await launch(git, args, in: directory, input: input, timeout: timeout, path: path)
        }
    }

    /// Marks every pathspec (each argument after `--`) as literal: `app/[id]/page.tsx` must not
    /// also match `app/i/page.tsx`. Per-path `:(literal)` magic is used instead of
    /// `GIT_LITERAL_PATHSPECS` / `--literal-pathspecs`, because git exports those to the
    /// environment of hooks (husky, lint-staged), whose own glob pathspecs would then break.
    static func literalPathspecs(_ arguments: [String]) -> [String] {
        guard let dash = arguments.firstIndex(of: "--") else { return arguments }
        var out = arguments
        for i in out.index(after: dash)..<out.endIndex where !out[i].hasPrefix(":(literal)") {
            out[i] = ":(literal)" + out[i]
        }
        return out
    }

    /// How long one git invocation may run before it is stopped (a hung git would otherwise hold
    /// one of the `limiter` slots forever).
    nonisolated(unsafe) static var timeout: TimeInterval = 30

    /// Runs `executable` and collects its output. Cancelling the calling task, or running past
    /// `timeout`, terminates the process and throws (`CancellationError` / `GitError.timedOut`).
    static func launch(_ executable: URL, _ arguments: [String], in directory: URL, input: Data? = nil,
                       timeout: TimeInterval? = GitRunner.timeout, path: String? = nil) async throws -> GitOutput {
        let holder = CollectorHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<GitOutput, Error>) in
                let c = Collector(cont)
                holder.set(c)
                if Task.isCancelled { c.fail(CancellationError()); return }
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                process.currentDirectoryURL = directory
                process.qualityOfService = .utility
                var env = ProcessInfo.processInfo.environment
                env["GIT_OPTIONAL_LOCKS"] = "0"
                env["LC_ALL"] = "C"
                env["GIT_TERMINAL_PROMPT"] = "0"
                env["GIT_PAGER"] = "cat"
                // Hooks (husky, lint-staged) and filters (git-lfs) need the user's PATH, not launchd's.
                if let path { env["PATH"] = path }
                // Pathspecs are made literal per argument (`literalPathspecs`); never via the
                // environment, which hooks would inherit.
                env.removeValue(forKey: "GIT_LITERAL_PATHSPECS")
                // Never open an editor (merge messages from pull, etc.): accept git's default text.
                env["GIT_EDITOR"] = "true"
                env["GIT_SEQUENCE_EDITOR"] = "true"
                env.removeValue(forKey: "GIT_DIR")
                env.removeValue(forKey: "GIT_WORK_TREE")
                env.removeValue(forKey: "GIT_INDEX_FILE")
                process.environment = env
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe
                let inPipe = input.map { _ in Pipe() }
                if let inPipe {
                    // A git that exits without reading its input must not SIGPIPE-kill the app:
                    // the write fails with EPIPE instead.
                    _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                }
                process.standardInput = inPipe ?? FileHandle.nullDevice
                c.retain([process, outPipe, errPipe])
                if inPipe != nil { c.expectInput() }
                outPipe.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil; c.finishOne() } else { c.append(d, toErr: false) }
                }
                errPipe.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    if d.isEmpty { h.readabilityHandler = nil; c.finishOne() } else { c.append(d, toErr: true) }
                }
                process.terminationHandler = { p in c.exited(p.terminationStatus) }
                guard c.attach(process) else {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    return
                }
                do {
                    try process.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    c.fail(GitError.launchFailed(String(describing: error)))
                    return
                }
                if let inPipe, let input {
                    // Feed stdin off this thread; a large input would otherwise block on a full pipe.
                    DispatchQueue.global(qos: .utility).async {
                        let h = inPipe.fileHandleForWriting
                        do { try h.write(contentsOf: input) } catch { c.inputFailed(error) }
                        try? h.close()
                        c.finishOne()
                    }
                }
                if let timeout {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak c] in
                        c?.stop(with: GitError.timedOut)
                    }
                }
            }
        } onCancel: {
            holder.collector?.stop(with: CancellationError())
        }
    }

    /// Lets the cancellation handler reach the collector created inside the continuation.
    private final class CollectorHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Collector?
        func set(_ c: Collector) { lock.lock(); value = c; lock.unlock() }
        var collector: Collector? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Runs git and throws `GitError.commandFailed` on a non-zero exit status.
    static func runChecked(_ arguments: [String], in directory: URL, input: Data? = nil,
                           timeout: TimeInterval? = GitRunner.timeout) async throws -> GitOutput {
        let out = try await run(arguments, in: directory, input: input, timeout: timeout)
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
