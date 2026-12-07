// `fien` — open files and folders in Fien from the command line.
//
// Built by SwiftPM (executable `FienCLI`) and by Xcode (project.yml `fien` tool target, embedded at
// Fien.app/Contents/SharedSupport/bin/fien); both link the `FienIPC` library.
import FienIPC
import Darwin
import Foundation

let version = "0.1.0"

let usage = """
    Usage: fien [options] [path[:line[:column]] ...]

    Open files and folders in Fien. With no paths, brings Fien to the front.

    Options:
      -w, --wait         Wait for the opened files to be closed before returning
                         (use as EDITOR="fien -w")
      -n, --new-window   Open in a new window
      -a, --add          Add folders/files to the frontmost window
      -                  Read text from stdin into a new untitled tab
      -h, --help         Show this help
      -v, --version      Show the version
      --                 Treat all following arguments as paths

    """

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("fien: \(message)\n".utf8))
    exit(code)
}

// MARK: - Argument parsing

struct Options {
    var wait = false
    var newWindow = false
    var addToWindow = false
    var readStdin = false
    var paths: [String] = []
}

func parseArguments(_ args: [String]) -> Options {
    var opts = Options()
    var onlyPaths = false
    for arg in args {
        if onlyPaths { opts.paths.append(arg); continue }
        switch arg {
        case "--": onlyPaths = true
        case "-": opts.readStdin = true
        case "-w", "--wait": opts.wait = true
        case "-n", "--new-window": opts.newWindow = true
        case "-a", "--add": opts.addToWindow = true
        case "-h", "--help":
            print(usage, terminator: "")
            exit(0)
        case "-v", "--version":
            print("fien \(version)")
            exit(0)
        default:
            if arg.hasPrefix("--") {
                fail("unknown option '\(arg)'\n\n\(usage)", code: 2)
            } else if arg.hasPrefix("-") && arg.count > 1 {
                // Combined short flags, e.g. -wn.
                for ch in arg.dropFirst() {
                    switch ch {
                    case "w": opts.wait = true
                    case "n": opts.newWindow = true
                    case "a": opts.addToWindow = true
                    case "h": print(usage, terminator: ""); exit(0)
                    case "v": print("fien \(version)"); exit(0)
                    default: fail("unknown option '-\(ch)'\n\n\(usage)", code: 2)
                    }
                }
            } else {
                opts.paths.append(arg)
            }
        }
    }
    return opts
}

// MARK: - App launching

/// If this binary lives inside `Something.app/Contents/` (e.g. `SharedSupport/bin`), returns that `.app` path.
func enclosingAppBundle() -> String? {
    guard let exeURL = Bundle.main.executableURL else { return nil }
    let exe = exeURL.resolvingSymlinksInPath().path
    guard let range = exe.range(of: ".app/Contents/", options: .backwards) else { return nil }
    return String(exe[..<range.lowerBound]) + ".app"
}

func runOpen(_ arguments: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = arguments
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    } catch {
        return false
    }
}

func launchApp() -> Bool {
    // -g: don't steal focus yet; the app activates itself when it handles the request.
    if let bundle = enclosingAppBundle(), runOpen(["-g", bundle]) { return true }
    if runOpen(["-g", "-b", FienIPC.appBundleIdentifier]) { return true }
    return runOpen(["-g", "-a", "Fien"])
}

/// Sends `request`, launching Fien and retrying for up to ~10 s if it isn't running.
func deliver(_ request: FienIPC.OpenRequest, timeout: TimeInterval?) throws -> FienIPC.Response {
    do {
        return try IPCClient.send(request, timeout: timeout)
    } catch IPCError.unreachable {
        guard launchApp() else {
            fail("can’t launch Fien: bundle id \(FienIPC.appBundleIdentifier) not found")
        }
    }
    let deadline = Date().addingTimeInterval(10)
    while true {
        do {
            return try IPCClient.send(request, timeout: timeout)
        } catch IPCError.unreachable {
            if Date() >= deadline { throw IPCError.timedOut }
            usleep(100_000)
        }
    }
}

// MARK: - Main

signal(SIGPIPE, SIG_IGN)

let opts = parseArguments(Array(CommandLine.arguments.dropFirst()))
let cwd = FileManager.default.currentDirectoryPath

var stdinText: String?
if opts.readStdin {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    stdinText = String(decoding: data, as: UTF8.self)
}

let specs = opts.paths.map { arg in
    FienIPC.parsePathSpec(arg, cwd: cwd, fileExists: { FileManager.default.fileExists(atPath: $0) })
}

let request = FienIPC.OpenRequest(
    paths: specs,
    wait: opts.wait,
    newWindow: opts.newWindow,
    addToWindow: opts.addToWindow,
    stdinText: stdinText,
    cwd: cwd
)

do {
    // With --wait, block until every opened tab is closed; otherwise just wait for the quick ack.
    let response = try deliver(request, timeout: opts.wait ? nil : 5)
    if response.ok {
        exit(0)
    } else {
        fail(response.message ?? "can’t open the files: Fien gave no reason")
    }
} catch {
    fail(String(describing: error))
}
