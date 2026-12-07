import Darwin
import Foundation

/// Low-level Unix domain socket helpers. Internal; shared by `IPCServer` and `IPCClient`.
enum UnixSocket {
    static let maxMessageSize = 256 * 1024 * 1024

    /// Builds a `sockaddr_un` for `path`, validating the 104-byte `sun_path` limit.
    static func address(for path: String) throws -> (sockaddr_un, socklen_t) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { throw IPCError.socketPathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)! + bytes.count + 1)
        addr.sun_len = UInt8(truncatingIfNeeded: len)
        return (addr, len)
    }

    /// Creates a stream socket with SIGPIPE suppressed and close-on-exec set.
    static func makeSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.system("create a socket", errno: errno) }
        configure(fd)
        return fd
    }

    static func configure(_ fd: Int32) {
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    /// Connects to `path`. Throws `.unreachable` if nobody is listening.
    static func connect(to path: String) throws -> Int32 {
        let (addr, len) = try address(for: path)
        let fd = try makeSocket()
        var a = addr
        let rc = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, len) }
        }
        if rc != 0 {
            let e = errno
            Darwin.close(fd)
            throw IPCError.unreachable(path, errno: e)
        }
        return fd
    }

    /// Writes all bytes, retrying on EINTR/partial writes. SIGPIPE is suppressed via SO_NOSIGPIPE.
    static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.send(fd, base + offset, raw.count - offset, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN {
                        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&p, 1, 1000)
                        continue
                    }
                    throw IPCError.system("send the request", errno: errno)
                }
                offset += n
            }
        }
    }

    /// Reads until a newline. `timeout == nil` waits forever. Returns the line without the newline.
    static func readLine(_ fd: Int32, timeout: TimeInterval?) throws -> Data {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var waitMs: Int32 = -1
            if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { throw IPCError.timedOut }
                waitMs = Int32(min(remaining * 1000, Double(Int32.max)).rounded(.up))
            }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&p, 1, waitMs)
            if pr < 0 {
                if errno == EINTR { continue }
                throw IPCError.system("wait for Fien", errno: errno)
            }
            if pr == 0 { throw IPCError.timedOut }

            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw IPCError.system("read the reply", errno: errno)
            }
            if n == 0 { throw IPCError.connectionClosed }
            let start = buffer.count
            buffer.append(contentsOf: chunk[0..<n])
            if let nl = buffer[start...].firstIndex(of: 0x0A) {
                return buffer.subdata(in: buffer.startIndex..<nl)
            }
            if buffer.count > maxMessageSize { throw IPCError.messageTooLarge }
        }
    }
}
