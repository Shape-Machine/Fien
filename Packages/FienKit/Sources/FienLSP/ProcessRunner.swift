import Darwin
import Foundation
import Synchronization

/// Runs short-lived helper processes (npm, go, xcrun, tar, ...) asynchronously.
///
/// Each process is spawned as the leader of its own process group, so a timeout or task
/// cancellation kills the whole tree (npm/go spawn node, git, compilers, ... that would otherwise
/// keep running and keep the output pipes open).
enum ProcessRunner {
    struct Output: Sendable {
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    private final class Collector: Sendable {
        let out = Mutex<Data>(Data())
        let err = Mutex<Data>(Data())
        let lineBuffer = StderrLineBuffer()
        let eofCount = Mutex(0)
        let exited = Mutex(false)
        let timedOut = Mutex(false)
        /// Process group id once spawned (0 before).
        let pgid = Mutex<pid_t>(0)

        /// Kills the process group (no-op once the leader has been reaped, so a recycled pid is never hit).
        func killGroup(_ signal: Int32) {
            let g = pgid.withLock { $0 }
            guard g > 0, !exited.withLock({ $0 }) else { return }
            if killpg(g, signal) != 0 { kill(g, signal) }
        }
    }

    /// - Parameter onLine: receives each output line (stdout and stderr) as it arrives.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    currentDirectory: URL? = nil, timeout: Duration? = nil,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        let outPipe = Pipe(), errPipe = Pipe()
        let c = Collector()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; c.eofCount.withLock { $0 += 1 }; return }
            c.out.withLock { $0.append(d) }
            if let onLine { for l in c.lineBuffer.append(d) { onLine(l) } }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; c.eofCount.withLock { $0 += 1 }; return }
            c.err.withLock { $0.append(d) }
            if let onLine { for l in c.lineBuffer.append(d) { onLine(l) } }
        }

        let pid: pid_t
        do {
            pid = try spawn(executable, arguments, environment: environment ?? ProcessInfo.processInfo.environment,
                            currentDirectory: currentDirectory,
                            stdout: outPipe.fileHandleForWriting.fileDescriptor,
                            stderr: errPipe.fileHandleForWriting.fileDescriptor)
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        // The child has its own copies; close ours so EOF arrives when the tree exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        c.pgid.withLock { $0 = pid }

        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                Thread.detachNewThread {
                    var st: Int32 = 0
                    var r: pid_t
                    repeat { r = waitpid(pid, &st, 0) } while r == -1 && errno == EINTR
                    c.exited.withLock { $0 = true }
                    cont.resume(returning: r == -1 ? -1 : Self.terminationStatus(st))
                }
                if let timeout {
                    Task.detached {
                        try? await Task.sleep(for: timeout)
                        if !c.exited.withLock({ $0 }) {
                            c.timedOut.withLock { $0 = true }
                            c.killGroup(SIGKILL)
                        }
                    }
                }
            }
        } onCancel: {
            c.killGroup(SIGTERM)
            Task.detached {
                try? await Task.sleep(for: .seconds(2))
                c.killGroup(SIGKILL)
            }
        }
        if c.timedOut.withLock({ $0 }) || Task.isCancelled {
            // The leader is gone; make sure no orphaned descendants of the group linger.
            _ = killpg(pid, SIGKILL)
        }
        // Drain remaining output (bounded wait: children may keep the pipe open).
        let drainDeadline = ContinuousClock.now + .seconds(2)
        while c.eofCount.withLock({ $0 }) < 2, ContinuousClock.now < drainDeadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { break } // don't spin when cancelled
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        return Output(status: status,
                      stdout: String(decoding: c.out.withLock { $0 }, as: UTF8.self),
                      stderr: String(decoding: c.err.withLock { $0 }, as: UTF8.self),
                      timedOut: c.timedOut.withLock { $0 })
    }

    /// Exit code, or the signal number for a signalled process (like `Process.terminationStatus`).
    static func terminationStatus(_ st: Int32) -> Int32 {
        let sig = st & 0x7f
        return sig == 0 ? (st >> 8) & 0xff : sig
    }

    /// posix_spawn with: own process group, stdin = /dev/null, only fds 0-2 inherited, default signals.
    private static func spawn(_ executable: URL, _ arguments: [String], environment: [String: String],
                              currentDirectory: URL?, stdout: Int32, stderr: Int32) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attr, 0)
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        if let currentDirectory {
            posix_spawn_file_actions_addchdir(&actions, currentDirectory.path)
        }

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for p in argv { free(p) }
            for p in envp { free(p) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable.path, &actions, &attr, argv, envp)
        guard rc == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "Can’t launch \(executable.path): \(String(cString: strerror(rc)).lowercased())"])
        }
        return pid
    }
}
