import Darwin
import Foundation

/// Accepts `fien` CLI connections on a Unix domain socket and hands requests to the app.
public final class IPCServer: @unchecked Sendable {
    public typealias Reply = @Sendable (FienIPC.Response) -> Void
    public typealias Handler = @MainActor (FienIPC.OpenRequest, _ reply: @escaping Reply) -> Void

    public let socketURL: URL
    private let handler: Handler
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let acceptQueue = DispatchQueue(label: "com.shapemachine.Fien.ipc.accept")
    private let connectionQueue = DispatchQueue(label: "com.shapemachine.Fien.ipc.conn", attributes: .concurrent)

    /// How long a connected client has to send its request line.
    public var requestReadTimeout: TimeInterval = 30

    /// `handler` is called on the main queue; it must eventually call `reply` exactly once (immediately
    /// for non-wait requests, or later when wait requests finish). Extra calls are ignored.
    public init(
        socketURL: URL = FienIPC.socketURL,
        handler: @escaping @MainActor (FienIPC.OpenRequest, _ reply: @escaping @Sendable (FienIPC.Response) -> Void) -> Void
    ) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit { stopLocked() }

    public var isRunning: Bool { lock.withLock { listenFD >= 0 } }

    public func start() throws {
        try lock.withLock {
            guard listenFD < 0 else { return }
            let path = socketURL.path
            let (addr, len) = try UnixSocket.address(for: path)

            try FileManager.default.createDirectory(
                at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])

            // Remove a stale socket file, but refuse to steal one that's still being served.
            if FileManager.default.fileExists(atPath: path) {
                if let fd = try? UnixSocket.connect(to: path) {
                    Darwin.close(fd)
                    throw IPCError.alreadyRunning(path)
                }
                unlink(path)
            }

            let fd = try UnixSocket.makeSocket()
            var a = addr
            let rc = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
            }
            if rc != 0 {
                let e = errno
                Darwin.close(fd)
                throw IPCError.system("bind the socket", errno: e)
            }
            chmod(path, 0o600)
            if Darwin.listen(fd, 64) != 0 {
                let e = errno
                Darwin.close(fd)
                unlink(path)
                throw IPCError.system("listen on the socket", errno: e)
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            src.setEventHandler { [weak self] in self?.acceptPending(fd) }
            src.setCancelHandler { Darwin.close(fd) }
            listenFD = fd
            source = src
            src.resume()
        }
    }

    public func stop() {
        lock.withLock { stopLocked() }
    }

    private func stopLocked() {
        guard listenFD >= 0 else { return }
        source?.cancel()  // closes the fd in the cancel handler
        source = nil
        listenFD = -1
        unlink(socketURL.path)
    }

    private func acceptPending(_ fd: Int32) {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return  // EAGAIN (drained) or a transient error; the source will fire again.
            }
            UnixSocket.configure(client)
            // Accepted sockets don't inherit O_NONBLOCK on Darwin, but be explicit.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            connectionQueue.async { [weak self] in
                guard let self else { Darwin.close(client); return }
                self.serve(client)
            }
        }
    }

    private func serve(_ fd: Int32) {
        let request: FienIPC.OpenRequest
        do {
            let line = try UnixSocket.readLine(fd, timeout: requestReadTimeout)
            request = try FienIPC.decodeLine(FienIPC.OpenRequest.self, from: line)
        } catch {
            let response = FienIPC.Response(id: UUID(), ok: false, message: "Bad request: \(error)")
            if let data = try? FienIPC.encodeLine(response) { try? UnixSocket.writeAll(fd, data) }
            Darwin.close(fd)
            return
        }

        let connection = Connection(fd: fd)
        let reply: Reply = { response in connection.send(response) }
        let handler = self.handler
        DispatchQueue.main.async {
            MainActor.assumeIsolated { handler(request, reply) }
        }
    }
}

/// One accepted client. Sends at most one response, then closes. Safe if the client has gone away.
private final class Connection: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32

    init(fd: Int32) { self.fd = fd }

    func send(_ response: FienIPC.Response) {
        let target: Int32 = lock.withLock {
            let f = fd
            fd = -1
            return f
        }
        guard target >= 0 else { return }
        if let data = try? FienIPC.encodeLine(response) {
            try? UnixSocket.writeAll(target, data)  // EPIPE is fine: SO_NOSIGPIPE is set.
        }
        Darwin.close(target)
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }
}
