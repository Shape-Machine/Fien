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

/// Runs `git` asynchronously. Pipes are drained on background GCD threads so neither the
/// caller's (cooperative) thread is blocked nor can a large output deadlock the child.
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

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    /// Runs git with `arguments` in `directory`. Never throws for a non-zero exit status;
    /// inspect `GitOutput.status`.
    static func run(_ arguments: [String], in directory: URL) async throws -> GitOutput {
        guard let git = gitURL else { throw GitError.gitNotFound }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<GitOutput, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = git
                process.arguments = arguments
                process.currentDirectoryURL = directory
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
                do {
                    try process.run()
                } catch {
                    cont.resume(throwing: GitError.launchFailed(String(describing: error)))
                    return
                }
                // Drain stderr concurrently so a chatty stderr can't block stdout.
                let errBox = DataBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errBox.data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
                    group.leave()
                }
                let outData = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
                group.wait()
                process.waitUntilExit()
                cont.resume(returning: GitOutput(status: process.terminationStatus, stdout: outData, stderr: errBox.data))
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
