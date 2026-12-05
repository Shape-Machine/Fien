import Foundation
import Synchronization

/// Runs short-lived helper processes (npm, go, xcrun, tar, ...) asynchronously.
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
    }

    /// - Parameter onLine: receives each output line (stdout and stderr) as it arrives.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                    currentDirectory: URL? = nil, timeout: Duration? = nil,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        if let environment { p.environment = environment }
        if let currentDirectory { p.currentDirectoryURL = currentDirectory }
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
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
        let status: Int32 = try await withCheckedThrowingContinuation { cont in
            p.terminationHandler = { proc in
                c.exited.withLock { $0 = true }
                cont.resume(returning: proc.terminationStatus)
            }
            do {
                try p.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                p.terminationHandler = nil
                cont.resume(throwing: error)
                return
            }
            if let timeout {
                let pid = p.processIdentifier
                Task.detached {
                    try? await Task.sleep(for: timeout)
                    if !c.exited.withLock({ $0 }) {
                        c.timedOut.withLock { $0 = true }
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
        // Drain remaining output (bounded wait: children may keep the pipe open).
        let drainDeadline = ContinuousClock.now + .seconds(2)
        while c.eofCount.withLock({ $0 }) < 2, ContinuousClock.now < drainDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        return Output(status: status,
                      stdout: String(decoding: c.out.withLock { $0 }, as: UTF8.self),
                      stderr: String(decoding: c.err.withLock { $0 }, as: UTF8.self),
                      timedOut: c.timedOut.withLock { $0 })
    }
}
