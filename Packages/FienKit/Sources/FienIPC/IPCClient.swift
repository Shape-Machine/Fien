import Darwin
import Foundation

public enum IPCClient {
    /// Connects, sends `request`, and blocks until the response line arrives (or `timeout` elapses;
    /// `nil` waits forever). Throws `IPCError.unreachable` if the socket can't be reached.
    public static func send(
        _ request: FienIPC.OpenRequest,
        socketURL: URL = FienIPC.socketURL,
        timeout: TimeInterval?
    ) throws -> FienIPC.Response {
        let fd = try UnixSocket.connect(to: socketURL.path)
        defer { Darwin.close(fd) }
        try UnixSocket.writeAll(fd, FienIPC.encodeLine(request))
        let line = try UnixSocket.readLine(fd, timeout: timeout)
        do {
            return try FienIPC.decodeLine(FienIPC.Response.self, from: line)
        } catch {
            throw IPCError.malformed(String(describing: error))
        }
    }

    /// True if something is accepting connections on `socketURL`.
    public static func isServerRunning(socketURL: URL = FienIPC.socketURL) -> Bool {
        guard let fd = try? UnixSocket.connect(to: socketURL.path) else { return false }
        Darwin.close(fd)
        return true
    }
}
