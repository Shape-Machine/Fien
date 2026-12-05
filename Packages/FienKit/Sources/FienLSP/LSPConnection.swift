import Foundation
import Synchronization

/// Errors surfaced by the LSP transport and client.
public enum LSPError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The server answered with a JSON-RPC error.
    case responseError(code: Int, message: String)
    /// The process exited (status) before answering.
    case serverExited(Int32)
    case notRunning
    case launchFailed(String)
    case timeout(method: String)
    case decodingFailed(method: String, detail: String)
    case cancelled

    public var description: String {
        switch self {
        case .responseError(let code, let message): "Server error \(code): \(message)"
        case .serverExited(let s): "Language server exited (status \(s))"
        case .notRunning: "Language server is not running"
        case .launchFailed(let m): "Failed to launch language server: \(m)"
        case .timeout(let m): "Request \(m) timed out"
        case .decodingFailed(let m, let d): "Could not decode response to \(m): \(d)"
        case .cancelled: "Request cancelled"
        }
    }

    /// JSON-RPC error codes.
    public static let methodNotFound = -32601
    public static let requestCancelled = -32800
    public static let contentModified = -32801
    public static let serverCancelled = -32802
}

/// JSON-RPC request id (`integer | string`).
enum RequestID: Hashable, Sendable, Codable {
    case int(Int)
    case string(String)
    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) } else { self = .string(try c.decode(String.self)) }
    }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }
}

/// Envelope decoded first to classify an incoming message.
struct IncomingHeader: Decodable {
    struct ErrorBody: Decodable {
        var code: Int
        var message: String
    }
    var id: RequestID?
    var method: String?
    var params: JSONValue?
    var error: ErrorBody?

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        id = c.lenient(RequestID.self, AnyKey("id"))
        method = c.lenient(String.self, AnyKey("method"))
        // Only decode params for server->client traffic (responses can be huge).
        params = method != nil ? c.lenient(JSONValue.self, AnyKey("params")) : nil
        error = c.lenient(ErrorBody.self, AnyKey("error"))
    }
}

struct ResultEnvelope<R: Decodable>: Decodable {
    var result: R?
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        result = try c.decodeIfPresent(R.self, forKey: AnyKey("result"))
    }
}

struct OutgoingRequest<P: Encodable>: Encodable {
    var jsonrpc = "2.0"
    var id: RequestID
    var method: String
    var params: P
}

struct OutgoingNotification<P: Encodable>: Encodable {
    var jsonrpc = "2.0"
    var method: String
    var params: P
}

struct OutgoingResponse: Encodable {
    struct ErrorBody: Encodable {
        var code: Int
        var message: String
    }
    var jsonrpc = "2.0"
    var id: RequestID
    var result: JSONValue?
    var error: ErrorBody?

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(jsonrpc, forKey: AnyKey("jsonrpc"))
        try c.encode(id, forKey: AnyKey("id"))
        if let error {
            try c.encode(error, forKey: AnyKey("error"))
        } else {
            try c.encode(result ?? .null, forKey: AnyKey("result"))
        }
    }
}

/// Encodes as JSON `null` (for parameterless requests such as `shutdown`).
public struct NullParams: Encodable, Sendable {
    public init() {}
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encodeNil()
    }
}

/// A JSON-RPC 2.0 connection to a language server process over stdio.
public actor LSPConnection {
    public typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue?) -> Void
    /// Handles a server->client request. Return the result, or throw `LSPError.responseError` to reply with an error.
    public typealias RequestHandler = @Sendable (_ params: JSONValue?) async throws -> JSONValue

    public let executable: URL
    public let arguments: [String]
    public let environment: [String: String]?
    public let currentDirectory: URL?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private let writeQueue = DispatchQueue(label: "fien.lsp.write")
    private var framer = MessageFramer()
    private var nextID = 1
    private var pending: [Int: Pending] = [:]
    private var requestHandlers: [String: RequestHandler] = [:]
    private var notificationHandler: NotificationHandler?
    private var logHandler: (@Sendable (String) -> Void)?
    private var exitHandler: (@Sendable (Int32) -> Void)?
    private var exitStatus: Int32?
    private var readerTask: Task<Void, Never>?
    private var logTask: Task<Void, Never>?
    private var eventContinuation: AsyncStream<Event>.Continuation?
    private var stdoutEOF = false
    private var pendingExitStatus: Int32?
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }()

    private struct Pending {
        var method: String
        var resume: @Sendable (Result<Data, any Error>) -> Void
        var timeoutTask: Task<Void, Never>?
    }

    private enum Event: Sendable {
        case stdout(Data)
        case stdoutEOF
        case exit(Int32)
    }

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil,
                currentDirectory: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.currentDirectory = currentDirectory
        requestHandlers = LSPConnection.defaultRequestHandlers()
    }

    public var isRunning: Bool { process?.isRunning == true && exitStatus == nil && pendingExitStatus == nil }
    public var processIdentifier: Int32? { process?.processIdentifier }

    // MARK: Handlers

    public func setNotificationHandler(_ handler: NotificationHandler?) { notificationHandler = handler }
    public func setLogHandler(_ handler: (@Sendable (String) -> Void)?) { logHandler = handler }
    public func setExitHandler(_ handler: (@Sendable (Int32) -> Void)?) { exitHandler = handler }
    /// Registers (or replaces) the handler for a server->client request method.
    public func setRequestHandler(_ method: String, _ handler: RequestHandler?) { requestHandlers[method] = handler }

    static func defaultRequestHandlers() -> [String: RequestHandler] {
        [
            "workspace/configuration": { params in
                let n = params?["items"]?.arrayValue?.count ?? 0
                return .array(Array(repeating: .null, count: n))
            },
            "window/workDoneProgress/create": { _ in .null },
            "client/registerCapability": { _ in .null },
            "client/unregisterCapability": { _ in .null },
            "window/showMessageRequest": { _ in .null },
            "window/showDocument": { _ in ["success": false] },
            "workspace/applyEdit": { _ in ["applied": false] },
            "workspace/workspaceFolders": { _ in .null },
            "workspace/semanticTokens/refresh": { _ in .null },
            "workspace/inlayHint/refresh": { _ in .null },
            "workspace/codeLens/refresh": { _ in .null },
            "workspace/diagnostic/refresh": { _ in .null },
            "workspace/inlineValue/refresh": { _ in .null },
        ]
    }

    // MARK: Lifecycle

    public func start() throws {
        guard process == nil else { return }
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        if let environment { p.environment = environment }
        if let currentDirectory { p.currentDirectoryURL = currentDirectory }
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        // Avoid SIGPIPE killing the host when the server dies mid-write.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let (events, cont) = AsyncStream<Event>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                cont.yield(.stdoutEOF)
            } else {
                cont.yield(.stdout(d))
            }
        }
        let log = StderrLineBuffer()
        let (logLines, logCont) = AsyncStream<[String]>.makeStream()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; logCont.finish(); return }
            let lines = log.append(d)
            if !lines.isEmpty { logCont.yield(lines) }
        }
        p.terminationHandler = { proc in
            cont.yield(.exit(proc.terminationStatus))
        }
        do {
            try p.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            cont.finish()
            logCont.finish()
            throw LSPError.launchFailed("\(executable.path): \(error.localizedDescription)")
        }
        process = p
        stdinHandle = inPipe.fileHandleForWriting
        eventContinuation = cont
        readerTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
        logTask = Task { [weak self] in
            for await lines in logLines {
                await self?.emitLog(lines)
            }
        }
    }

    /// Terminates the process (SIGTERM, then SIGKILL after `grace`).
    public func terminate(grace: Duration = .seconds(1)) async {
        guard let p = process, p.isRunning else { return }
        p.terminate()
        let deadline = ContinuousClock.now + grace
        while p.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    /// Waits until the process exits or `timeout` elapses. Returns true if it exited.
    public func waitForExit(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if exitStatus != nil || process?.isRunning != true { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return exitStatus != nil || process?.isRunning != true
    }

    private func emitLog(_ lines: [String]) {
        guard let logHandler else { return }
        for l in lines { logHandler(l) }
    }

    // MARK: Sending

    /// Sends a request and decodes its result.
    public func request<P: Encodable & Sendable, R: Decodable & Sendable>(
        _ method: String, _ params: P, as type: R.Type = R.self, timeout: Duration? = nil
    ) async throws -> R {
        guard isRunning, stdinHandle != nil else { throw exitStatus.map(LSPError.serverExited) ?? .notRunning }
        let id = nextID
        nextID += 1
        let body = try encoder.encode(OutgoingRequest(id: .int(id), method: method, params: params))
        let decoder = self.decoder
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<R, any Error>) in
                let resume: @Sendable (Result<Data, any Error>) -> Void = { result in
                    switch result {
                    case .failure(let e): cont.resume(throwing: e)
                    case .success(let data):
                        do {
                            if let r = try decoder.decode(ResultEnvelope<R>.self, from: data).result {
                                cont.resume(returning: r)
                            } else {
                                cont.resume(returning: try decoder.decode(R.self, from: Data("null".utf8)))
                            }
                        } catch {
                            cont.resume(throwing: LSPError.decodingFailed(method: method, detail: "\(error)"))
                        }
                    }
                }
                var timeoutTask: Task<Void, Never>?
                if let timeout {
                    timeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        await self?.fail(id: id, with: .timeout(method: method), sendCancel: true)
                    }
                }
                pending[id] = Pending(method: method, resume: resume, timeoutTask: timeoutTask)
                write(body)
                if Task.isCancelled { fail(id: id, with: .cancelled, sendCancel: true) }
            }
        } onCancel: {
            Task { await self.fail(id: id, with: .cancelled, sendCancel: true) }
        }
    }

    /// Sends a notification.
    public func notify<P: Encodable & Sendable>(_ method: String, _ params: P) throws {
        guard isRunning else { throw exitStatus.map(LSPError.serverExited) ?? .notRunning }
        write(try encoder.encode(OutgoingNotification(method: method, params: params)))
    }

    private func fail(id: Int, with error: LSPError, sendCancel: Bool) {
        guard let p = pending.removeValue(forKey: id) else { return }
        p.timeoutTask?.cancel()
        p.resume(.failure(error))
        if sendCancel, isRunning {
            try? notify("$/cancelRequest", ["id": JSONValue.number(Double(id))] as JSONValue)
        }
    }

    private func write(_ body: Data) {
        guard let h = stdinHandle else { return }
        let framed = MessageFramer.frame(body)
        let log = logHandler
        writeQueue.async {
            do { try h.write(contentsOf: framed) } catch { log?("[fien] write failed: \(error)") }
        }
    }

    private func respond(_ response: OutgoingResponse) {
        guard isRunning, let body = try? encoder.encode(response) else { return }
        write(body)
    }

    // MARK: Receiving

    private func handle(_ event: Event) {
        switch event {
        case .stdout(let data):
            for body in framer.append(data) { dispatch(body) }
        case .stdoutEOF:
            stdoutEOF = true
            if let status = pendingExitStatus { finalizeExit(status) }
        case .exit(let status):
            stdinHandle = nil
            if stdoutEOF {
                finalizeExit(status)
            } else {
                // Let trailing stdout (e.g. a final response) be processed first.
                pendingExitStatus = status
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(500))
                    await self?.finalizeExit(status)
                }
            }
        }
    }

    private func finalizeExit(_ status: Int32) {
        guard exitStatus == nil else { return }
        exitStatus = status
        pendingExitStatus = nil
        stdinHandle = nil
        let failing = pending
        pending.removeAll()
        for (_, p) in failing {
            p.timeoutTask?.cancel()
            p.resume(.failure(LSPError.serverExited(status)))
        }
        eventContinuation?.finish()
        eventContinuation = nil
        exitHandler?(status)
    }

    private func dispatch(_ body: Data) {
        let header: IncomingHeader
        do {
            header = try decoder.decode(IncomingHeader.self, from: body)
        } catch {
            logHandler?("[fien] unparseable message: \(String(decoding: body.prefix(200), as: UTF8.self))")
            return
        }
        if let method = header.method {
            if let id = header.id {
                handleServerRequest(id: id, method: method, params: header.params)
            } else {
                notificationHandler?(method, header.params)
            }
            return
        }
        // Response.
        guard case .int(let id)? = header.id, let p = pending.removeValue(forKey: id) else { return }
        p.timeoutTask?.cancel()
        if let err = header.error {
            p.resume(.failure(LSPError.responseError(code: err.code, message: err.message)))
        } else {
            p.resume(.success(body))
        }
    }

    private func handleServerRequest(id: RequestID, method: String, params: JSONValue?) {
        guard let handler = requestHandlers[method] else {
            respond(OutgoingResponse(id: id, error: .init(code: LSPError.methodNotFound, message: "Unhandled method \(method)")))
            return
        }
        Task {
            let response: OutgoingResponse
            do {
                response = OutgoingResponse(id: id, result: try await handler(params))
            } catch let LSPError.responseError(code, message) {
                response = OutgoingResponse(id: id, error: .init(code: code, message: message))
            } catch {
                response = OutgoingResponse(id: id, error: .init(code: -32603, message: "\(error)"))
            }
            self.respond(response)
        }
    }
}

/// Splits stderr output into lines (thread-safe; used from the reader callback).
final class StderrLineBuffer: Sendable {
    private let state = Mutex<[UInt8]>([])
    func append(_ data: Data) -> [String] {
        state.withLock { buf in
            buf.append(contentsOf: data)
            var lines: [String] = []
            while let nl = buf.firstIndex(of: 0x0A) {
                var line = Array(buf[..<nl])
                if line.last == 0x0D { line.removeLast() }
                lines.append(String(decoding: line, as: UTF8.self))
                buf.removeFirst(nl + 1)
            }
            if buf.count > 16_384 { // flush very long partial lines
                lines.append(String(decoding: buf, as: UTF8.self))
                buf.removeAll()
            }
            return lines
        }
    }
}
