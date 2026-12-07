import Foundation

/// Wire protocol shared by the Fien app and the `fien` command-line tool.
///
/// Transport: a Unix domain socket at `socketURL`. One connection per request. The client writes a
/// single newline-terminated JSON `OpenRequest`; the server answers with a single newline-terminated
/// JSON `Response` (immediately, or — for `wait` requests — once every opened tab has been closed).
public enum FienIPC {
    /// Bundle identifier of the app, used by the CLI to launch it.
    public static let appBundleIdentifier = "com.shapemachine.Fien"

    /// Environment variable that overrides the socket path (useful for tests and multiple dev builds).
    public static let socketPathEnvironmentKey = "FIEN_SOCKET"

    /// `~/Library/Application Support/Fien/fien.sock`, or `$FIEN_SOCKET` when set.
    public static var socketURL: URL {
        if let override = ProcessInfo.processInfo.environment[socketPathEnvironmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Fien", isDirectory: true).appendingPathComponent("fien.sock")
    }

    public struct PathSpec: Codable, Sendable, Hashable {
        /// Absolute, standardized path. May not exist yet (the app opens a new tab bound to it).
        public var path: String
        /// 1-based line, if given.
        public var line: Int?
        /// 1-based column, if given.
        public var column: Int?

        public init(path: String, line: Int? = nil, column: Int? = nil) {
            self.path = path
            self.line = line
            self.column = column
        }
    }

    public struct OpenRequest: Codable, Sendable {
        public var id: UUID
        /// Already absolutized by the CLI relative to `cwd`. Empty means "bring to front / new window if none".
        public var paths: [PathSpec]
        /// `-w/--wait`: reply only after all opened files' tabs are closed.
        public var wait: Bool
        /// `-n/--new-window`.
        public var newWindow: Bool
        /// `-a/--add`: add folder/files to the frontmost window.
        public var addToWindow: Bool
        /// `fien -` reads stdin into a new untitled tab.
        public var stdinText: String?
        public var cwd: String

        public init(
            id: UUID = UUID(),
            paths: [PathSpec],
            wait: Bool = false,
            newWindow: Bool = false,
            addToWindow: Bool = false,
            stdinText: String? = nil,
            cwd: String
        ) {
            self.id = id
            self.paths = paths
            self.wait = wait
            self.newWindow = newWindow
            self.addToWindow = addToWindow
            self.stdinText = stdinText
            self.cwd = cwd
        }
    }

    public struct Response: Codable, Sendable {
        public var id: UUID
        public var ok: Bool
        public var message: String?

        public init(id: UUID, ok: Bool, message: String? = nil) {
            self.id = id
            self.ok = ok
            self.message = message
        }
    }

    /// Makes `path` absolute relative to `cwd` (expanding `~`) and standardizes it.
    public static func absolutize(_ path: String, cwd: String) -> String {
        var p = path
        if p == "~" || p.hasPrefix("~/") {
            p = NSHomeDirectory() + p.dropFirst()
        }
        if !p.hasPrefix("/") {
            p = (cwd.hasSuffix("/") ? cwd : cwd + "/") + p
        }
        let standardized = (p as NSString).standardizingPath
        return standardized.isEmpty ? "/" : standardized
    }

    /// Parses "file.swift:12:5", "file.swift:12", "file.swift". A trailing `:N` is only treated as
    /// line/column if the full string isn't an existing path. A single trailing `:` (as printed by
    /// grep/compilers, e.g. "file.swift:12:") is tolerated.
    public static func parsePathSpec(_ arg: String, cwd: String, fileExists: (String) -> Bool) -> PathSpec {
        let whole = absolutize(arg, cwd: cwd)
        if fileExists(whole) { return PathSpec(path: whole) }

        var rest = Substring(arg)
        if rest.hasSuffix(":") && rest.count > 1 { rest = rest.dropLast() }

        var numbers: [Int] = []
        while numbers.count < 2, let colon = rest.lastIndex(of: ":") {
            let tail = rest[rest.index(after: colon)...]
            guard !tail.isEmpty, tail.allSatisfy(\.isASCII), tail.allSatisfy(\.isNumber),
                  let n = Int(tail), colon != rest.startIndex
            else { break }
            numbers.insert(n, at: 0)
            rest = rest[..<colon]
        }
        guard !numbers.isEmpty else { return PathSpec(path: whole) }

        let path = absolutize(String(rest), cwd: cwd)
        let line = numbers[0] > 0 ? numbers[0] : nil
        let column = numbers.count > 1 && numbers[1] > 0 && line != nil ? numbers[1] : nil
        return PathSpec(path: path, line: line, column: column)
    }

    // MARK: - Framing

    static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)  // JSON never contains a raw newline.
        data.append(0x0A)
        return data
    }

    static func decodeLine<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

/// A socket or protocol failure. The text is written for the command line (`fien: <text>`):
/// lowercase start, no trailing period, so it also composes as the reason part of a message.
public enum IPCError: Error, CustomStringConvertible, Sendable, LocalizedError {
    case socketPathTooLong(String)
    case unreachable(String, errno: Int32)
    case alreadyRunning(String)
    case system(String, errno: Int32)
    case timedOut
    case connectionClosed
    case messageTooLarge
    case malformed(String)

    public var description: String {
        switch self {
        case .socketPathTooLong(let p): "can’t use socket \(p): the path is longer than 103 bytes"
        case .unreachable(let p, let e): "can’t connect to Fien at \(p): \(Self.reason(e))"
        case .alreadyRunning(let p): "another Fien instance is already listening on \(p)"
        case .system(let what, let e): "can’t \(what): \(Self.reason(e))"
        case .timedOut: "can’t reach Fien: timed out"
        case .connectionClosed: "can’t reach Fien: the connection closed"
        case .messageTooLarge: "can’t send the request: it’s too large"
        case .malformed(let why): "can’t read the message: \(why)"
        }
    }
    public var errorDescription: String? { description }

    /// `strerror` text as a reason ("Connection refused" → "connection refused").
    static func reason(_ e: Int32) -> String {
        let s = String(cString: strerror(e))
        guard let f = s.first else { return s }
        return f.lowercased() + s.dropFirst()
    }
}
