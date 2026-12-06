import Foundation
import Testing
@testable import FienIPC

@Suite struct PathSpecTests {
    let cwd = "/Users/me/proj"

    func parse(_ arg: String, existing: Set<String> = []) -> FienIPC.PathSpec {
        FienIPC.parsePathSpec(arg, cwd: cwd, fileExists: { existing.contains($0) })
    }

    @Test func plainRelative() {
        #expect(parse("file.swift") == .init(path: "/Users/me/proj/file.swift"))
    }

    @Test func lineOnly() {
        #expect(parse("src/a.swift:12") == .init(path: "/Users/me/proj/src/a.swift", line: 12))
    }

    @Test func lineAndColumn() {
        #expect(parse("a.swift:12:5") == .init(path: "/Users/me/proj/a.swift", line: 12, column: 5))
    }

    @Test func trailingColonFromCompilerOutput() {
        #expect(parse("a.swift:12:5:") == .init(path: "/Users/me/proj/a.swift", line: 12, column: 5))
    }

    @Test func absolutePathAndDotSegments() {
        #expect(parse("/tmp/x/../y.txt:3") == .init(path: "/tmp/y.txt", line: 3))
        #expect(parse("../other/b.c") == .init(path: "/Users/me/other/b.c"))
        #expect(parse(".") == .init(path: "/Users/me/proj"))
    }

    @Test func existingFileWithColonInNameWins() {
        let existing: Set = ["/Users/me/proj/weird:12"]
        #expect(parse("weird:12", existing: existing) == .init(path: "/Users/me/proj/weird:12"))
    }

    @Test func nonNumericSuffixIsPartOfPath() {
        #expect(parse("a:b") == .init(path: "/Users/me/proj/a:b"))
        #expect(parse("a.swift:12x") == .init(path: "/Users/me/proj/a.swift:12x"))
    }

    @Test func atMostTwoNumbers() {
        #expect(parse("a:1:2:3") == .init(path: "/Users/me/proj/a:1", line: 2, column: 3))
    }

    @Test func zeroLineIgnored() {
        #expect(parse("a.swift:0") == .init(path: "/Users/me/proj/a.swift"))
    }

    @Test func tildeExpansion() {
        #expect(parse("~/notes.md:4") == .init(path: NSHomeDirectory() + "/notes.md", line: 4))
    }

    @Test func defaultSocketPathFits() {
        #expect(FienIPC.socketURL.lastPathComponent == "fien.sock")
        #expect(FienIPC.socketURL.path.utf8.count < 104)
    }
}

@Suite(.serialized) struct RoundTripTests {
    func tempSocket() -> URL {
        URL(fileURLWithPath: "/tmp/fien-ipc-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock")
    }

    /// Runs the blocking client off the cooperative pool.
    func send(_ req: FienIPC.OpenRequest, to url: URL, timeout: TimeInterval?) async throws -> FienIPC.Response {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                cont.resume(with: Result { try IPCClient.send(req, socketURL: url, timeout: timeout) })
            }
        }
    }

    @Test func immediateReply() async throws {
        let url = tempSocket()
        let server = IPCServer(socketURL: url) { request, reply in
            dispatchPrecondition(condition: .onQueue(.main))
            let names = request.paths.map(\.path).joined(separator: ",")
            reply(.init(id: request.id, ok: true, message: names))
        }
        try server.start()
        defer { server.stop() }

        let req = FienIPC.OpenRequest(
            paths: [.init(path: "/a/b.swift", line: 3, column: 4)], cwd: "/a")
        let resp = try await send(req, to: url, timeout: 5)
        #expect(resp.id == req.id)
        #expect(resp.ok)
        #expect(resp.message == "/a/b.swift")
    }

    @Test func delayedReplyAndConcurrentClients() async throws {
        let url = tempSocket()
        let server = IPCServer(socketURL: url) { request, reply in
            if request.wait {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    reply(.init(id: request.id, ok: false, message: "closed with error"))
                }
            } else {
                reply(.init(id: request.id, ok: true, message: request.stdinText))
                reply(.init(id: request.id, ok: false, message: "second reply ignored"))
            }
        }
        try server.start()
        defer { server.stop() }

        let waitReq = FienIPC.OpenRequest(paths: [], wait: true, cwd: "/")
        let quickReq = FienIPC.OpenRequest(paths: [], stdinText: "hello\nworld \"quoted\"", cwd: "/")

        let start = Date()
        async let waited = send(waitReq, to: url, timeout: nil)
        async let quick = send(quickReq, to: url, timeout: 30)  // generous: the main queue is shared with every @MainActor test
        let q = try await quick
        #expect(q.ok)
        #expect(q.message == "hello\nworld \"quoted\"")
        let quickDone = Date()

        let w = try await waited
        let waitedDone = Date()
        // The waiting client must not block the quick one (ordering, not wall-clock, so it holds under load).
        #expect(quickDone < waitedDone)
        #expect(w.id == waitReq.id)
        #expect(!w.ok)
        #expect(w.message == "closed with error")
        #expect(Date().timeIntervalSince(start) >= 0.29)
    }

    @Test func clientDisconnectBeforeReplyDoesNotCrash() async throws {
        let url = tempSocket()
        let server = IPCServer(socketURL: url) { request, reply in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                reply(.init(id: request.id, ok: true))
            }
        }
        try server.start()
        defer { server.stop() }

        await #expect(throws: IPCError.self) {
            _ = try await send(.init(paths: [], cwd: "/"), to: url, timeout: 0.05)
        }
        try await Task.sleep(for: .milliseconds(400))  // reply now writes to a closed socket
        let resp = try await send(.init(paths: [], cwd: "/"), to: url, timeout: 5)
        #expect(resp.ok)
    }

    @Test func unreachableAndStaleSocket() async throws {
        let url = tempSocket()
        #expect(throws: IPCError.self) {
            _ = try IPCClient.send(.init(paths: [], cwd: "/"), socketURL: url, timeout: 1)
        }
        // A leftover socket file with no listener is removed on start.
        FileManager.default.createFile(atPath: url.path, contents: Data())
        let server = IPCServer(socketURL: url) { req, reply in reply(.init(id: req.id, ok: true)) }
        try server.start()
        #expect(IPCClient.isServerRunning(socketURL: url))
        // A second server on a live socket refuses to start.
        let other = IPCServer(socketURL: url) { req, reply in reply(.init(id: req.id, ok: true)) }
        #expect(throws: IPCError.self) { try other.start() }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func socketPathTooLong() {
        let url = URL(fileURLWithPath: "/tmp/" + String(repeating: "x", count: 120))
        let server = IPCServer(socketURL: url) { req, reply in reply(.init(id: req.id, ok: true)) }
        #expect(throws: IPCError.self) { try server.start() }
    }
}
