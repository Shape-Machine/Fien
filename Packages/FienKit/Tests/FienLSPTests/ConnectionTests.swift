import Foundation
import Testing
@testable import FienLSP

/// A tiny scripted LSP server in Python, used to exercise the transport.
let fakeServerScript = #"""
import sys, json
inp = sys.stdin.buffer
out = sys.stdout.buffer

def send(msg):
    body = json.dumps(msg).encode("utf-8")
    # Write header and body in separate, odd-sized chunks to exercise framing.
    out.write(b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n")
    out.flush()
    half = len(body) // 2
    out.write(body[:half]); out.flush()
    out.write(body[half:]); out.flush()

def read():
    length = None
    while True:
        line = inp.readline()
        if not line:
            return None
        line = line.strip()
        if not line:
            break
        k, _, v = line.decode().partition(":")
        if k.lower() == "content-length":
            length = int(v.strip())
    return json.loads(inp.read(length).decode("utf-8"))

waiting = {}
cancelled = []
while True:
    msg = read()
    if msg is None:
        break
    m = msg.get("method")
    if m == "initialize":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"capabilities": {
            "positionEncoding": "utf-8", "textDocumentSync": 2, "hoverProvider": True,
            "completionProvider": {"triggerCharacters": ["."]}}, "serverInfo": {"name": "fake"}}})
    elif m == "initialized":
        sys.stderr.write("initialized ok\n"); sys.stderr.flush()
    elif m == "echo":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": msg["params"]})
    elif m == "fail":
        send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32000, "message": "nope"}})
    elif m == "slow":
        pass
    elif m == "$/cancelRequest":
        cancelled.append(msg["params"]["id"])
    elif m == "wasCancelled":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": cancelled})
    elif m == "askConfig":
        waiting["cfg"] = msg["id"]
        send({"jsonrpc": "2.0", "id": "srv-1", "method": "workspace/configuration",
              "params": {"items": [{"section": "fake.option"}, {"section": "missing"}]}})
    elif m == "askEdit":
        waiting["edit"] = msg["id"]
        send({"jsonrpc": "2.0", "id": 900, "method": "workspace/applyEdit", "params": {"edit": {"changes": {
            "file:///a": [{"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}}, "newText": "x"}]}}}})
    elif m == "askUnknown":
        waiting["unk"] = msg["id"]
        send({"jsonrpc": "2.0", "id": 901, "method": "custom/unknown", "params": {}})
    elif m == "textDocument/didOpen":
        uri = msg["params"]["textDocument"]["uri"]
        send({"jsonrpc": "2.0", "method": "$/progress", "params": {"token": 1, "value": {"kind": "begin", "title": "Indexing"}}})
        send({"jsonrpc": "2.0", "method": "$/progress", "params": {"token": 1, "value": {"kind": "end"}}})
        send({"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics", "params": {"uri": uri, "diagnostics": [
            {"range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 3}}, "severity": 2, "message": "hmm"}]}})
    elif m == "textDocument/hover":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": {"contents": {"kind": "markdown", "value": "**hover**"}}})
    elif m == "crash":
        sys.exit(3)
    elif m == "shutdown":
        send({"jsonrpc": "2.0", "id": msg["id"], "result": None})
    elif m == "exit":
        sys.exit(0)
    elif "id" in msg and "method" not in msg:
        # response to one of our server->client requests
        if msg["id"] == "srv-1":
            send({"jsonrpc": "2.0", "id": waiting.pop("cfg"), "result": msg.get("result")})
        elif msg["id"] == 900:
            send({"jsonrpc": "2.0", "id": waiting.pop("edit"), "result": msg.get("result")})
        elif msg["id"] == 901:
            send({"jsonrpc": "2.0", "id": waiting.pop("unk"), "result": msg.get("error")})
"""#

let python3: URL? = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
    .map { URL(fileURLWithPath: $0) }
    .first { FileManager.default.isExecutableFile(atPath: $0.path) }

func fakeServerURL() throws -> URL {
    let dir = try makeTempDir("fien-fake-ls")
    let url = dir.appending(path: "server.py")
    try Data(fakeServerScript.utf8).write(to: url)
    return url
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
    func mutate(_ f: (inout T) -> Void) { lock.lock(); f(&_value); lock.unlock() }
}

func eventually(timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

@Suite(.enabled(if: python3 != nil, "python3 not available"), .timeLimit(.minutes(1)))
struct ConnectionTests {
    func connection() throws -> LSPConnection {
        LSPConnection(executable: python3!, arguments: ["-u", try fakeServerURL().path])
    }

    @Test func requestsResponsesAndErrors() async throws {
        let c = try connection()
        try await c.start()
        let r: JSONValue = try await c.request("echo", ["a": "héllo 🌍", "n": 3] as JSONValue)
        #expect(r["a"] == "héllo 🌍")
        await #expect(throws: LSPError.responseError(code: -32000, message: "nope")) {
            let _: JSONValue = try await c.request("fail", JSONValue.object([:]))
        }
        // Many concurrent requests are matched to the right ids.
        try await withThrowingTaskGroup(of: Bool.self) { g in
            for i in 0..<50 {
                g.addTask {
                    let v: JSONValue = try await c.request("echo", ["i": .number(Double(i))] as JSONValue)
                    return v["i"]?.intValue == i
                }
            }
            for try await ok in g { #expect(ok) }
        }
        await c.terminate()
    }

    @Test func cancellationSendsCancelRequest() async throws {
        let c = try connection()
        try await c.start()
        let task = Task { () -> JSONValue in try await c.request("slow", JSONValue.object([:])) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let result = await task.result
        #expect(throws: LSPError.cancelled) { try result.get() }
        let ok = await eventually {
            let ids: [Int] = (try? await c.request("wasCancelled", JSONValue.object([:]))) ?? []
            return !ids.isEmpty
        }
        #expect(ok)
        await c.terminate()
    }

    @Test func timeout() async throws {
        let c = try connection()
        try await c.start()
        await #expect(throws: LSPError.timeout(method: "slow")) {
            let _: JSONValue = try await c.request("slow", JSONValue.object([:]), timeout: .milliseconds(200))
        }
        await c.terminate()
    }

    @Test func crashFailsPendingAndReportsExit() async throws {
        let c = try connection()
        let exit = Box<Int32?>(nil)
        await c.setExitHandler { exit.value = $0 }
        try await c.start()
        let slow = Task { () -> JSONValue in try await c.request("slow", JSONValue.object([:])) }
        try await Task.sleep(for: .milliseconds(100))
        try await c.notify("crash", JSONValue.object([:]))
        let result = await slow.result
        #expect(throws: LSPError.serverExited(3)) { try result.get() }
        #expect(await eventually { exit.value == 3 })
        #expect(await c.isRunning == false)
        await #expect(throws: LSPError.serverExited(3)) {
            let _: JSONValue = try await c.request("echo", JSONValue.object([:]))
        }
    }

    @Test func serverThatNeverInitializesIsTerminated() async throws {
        let dir = try makeTempDir("fien-silent-ls")
        let pidFile = dir.appending(path: "pid")
        // Records its pid, then reads stdin forever without answering `initialize`.
        let client = LanguageServerClient(executable: URL(fileURLWithPath: "/bin/sh"),
                                          arguments: ["-c", "echo $$ > '\(pidFile.path)'; exec cat > /dev/null"],
                                          rootURL: dir)
        await #expect(throws: (any Error).self) { try await client.start(timeout: .milliseconds(300)) }
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await eventually { kill(pid, 0) != 0 })
    }

    @Test func launchFailure() async throws {
        let c = LSPConnection(executable: URL(fileURLWithPath: "/nonexistent/server"))
        await #expect(throws: LSPError.self) { try await c.start() }
    }

    @Test func clientEndToEndWithFakeServer() async throws {
        let root = try makeTempDir("fien-root")
        let client = LanguageServerClient(executable: python3!, arguments: ["-u", try fakeServerURL().path],
                                          rootURL: root, settings: ["fake": ["option": 42]])
        let diags = Box<[Diagnostic]>([])
        let logs = Box<[String]>([])
        let progress = Box<[String]>([])
        let edits = Box<Int>(0)
        await client.setHandlers(
            onDiagnostics: { _, d in diags.value = d },
            onApplyEdit: { _ in edits.mutate { $0 += 1 }; return true },
            onLog: { l in logs.mutate { $0.append(l) } },
            onExit: { _ in },
            onProgress: { t, done in progress.mutate { $0.append("\(t)|\(done)") } })
        try await client.start()
        #expect(await client.positionEncoding == .utf8)
        #expect(await client.serverCapabilities.textDocumentSync == .incremental)
        #expect(await client.serverCapabilities.completionTriggerCharacters == ["."])
        #expect(await client.serverInfo?.name == "fake")

        let cfg: JSONValue = try await client.sendRequest("askConfig", JSONValue.object([:]))
        #expect(cfg == [42, nil])
        let applied: JSONValue = try await client.sendRequest("askEdit", JSONValue.object([:]))
        #expect(applied == ["applied": true])
        #expect(edits.value == 1)
        let unk: JSONValue = try await client.sendRequest("askUnknown", JSONValue.object([:]))
        #expect(unk["code"] == .number(Double(LSPError.methodNotFound)))

        let file = root.appending(path: "a.txt")
        try await client.didOpen(uri: file, languageId: "plaintext", version: 1, text: "abc")
        #expect(await eventually { diags.value.first?.message == "hmm" })
        #expect(await eventually { progress.value == ["Indexing|false", "Indexing|true"] })
        #expect(await eventually { logs.value.contains("initialized ok") })
        let hover = try await client.hover(uri: file, position: Position(line: 0, character: 1))
        #expect(hover?.markdown == "**hover**")
        // Unsupported features return empty without contacting the server.
        #expect(try await client.definition(uri: file, position: Position(line: 0, character: 0)).isEmpty)
        #expect(try await client.formatting(uri: file, options: .init(tabSize: 4, insertSpaces: true)).isEmpty)
        await client.shutdown()
        #expect(await client.isRunning == false)
    }
}

@Suite struct TerminateTests {
    /// `terminate` from a cancelled task must not spin until the grace deadline (Task.sleep throws
    /// immediately when cancelled); it escalates to SIGKILL right away.
    @Test func terminateFromCancelledTaskEscalatesPromptly() async throws {
        let c = LSPConnection(executable: URL(fileURLWithPath: "/bin/sh"),
                              arguments: ["-c", "trap '' TERM; while :; do sleep 1; done"])
        try await c.start()
        try await Task.sleep(for: .milliseconds(200))  // let the shell install its trap
        let clock = ContinuousClock()
        let started = clock.now
        let t = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await c.terminate(grace: .seconds(5))
        }
        await t.value
        #expect(clock.now - started < .seconds(2))
        #expect(await c.waitForExit(timeout: .seconds(3)))
    }
}
