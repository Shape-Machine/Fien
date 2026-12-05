import Foundation

/// Incremental parser for `Content-Length`-framed JSON-RPC messages.
///
/// Feed arbitrary chunks with `append(_:)`; complete message bodies are returned
/// in order. Headers are case-insensitive; unknown headers (e.g. `Content-Type`) are ignored.
public struct MessageFramer: Sendable {
    private var buffer: [UInt8] = []
    private var readIndex = 0
    private var pendingLength: Int?

    public init() {}

    /// Number of buffered bytes not yet consumed.
    public var bufferedByteCount: Int { buffer.count - readIndex }

    public mutating func append(_ data: Data) -> [Data] {
        append(bytes: [UInt8](data))
    }

    public mutating func append(bytes: [UInt8]) -> [Data] {
        buffer.append(contentsOf: bytes)
        var messages: [Data] = []
        while true {
            if pendingLength == nil {
                guard let (length, bodyStart) = parseHeader() else { break }
                pendingLength = length
                readIndex = bodyStart
            }
            guard let length = pendingLength, buffer.count - readIndex >= length else { break }
            messages.append(Data(buffer[readIndex..<(readIndex + length)]))
            readIndex += length
            pendingLength = nil
        }
        compact()
        return messages
    }

    private mutating func compact() {
        if readIndex > 0 && (readIndex == buffer.count || readIndex > 65_536) {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }

    /// Returns (contentLength, bodyStartIndex) once a full header block is buffered.
    private mutating func parseHeader() -> (Int, Int)? {
        // Skip stray leading CR/LF between messages.
        while readIndex < buffer.count, buffer[readIndex] == 0x0D || buffer[readIndex] == 0x0A {
            readIndex += 1
        }
        guard let end = findHeaderTerminator(from: readIndex) else { return nil }
        let headerBytes = buffer[readIndex..<end.headerEnd]
        let header = String(decoding: headerBytes, as: UTF8.self)
        var length: Int?
        for line in header.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" { length = Int(value) }
        }
        guard let length, length >= 0 else {
            // Malformed header block: drop it and keep scanning.
            readIndex = end.bodyStart
            return parseHeader()
        }
        return (length, end.bodyStart)
    }

    /// Finds `\r\n\r\n` (or a lenient `\n\n`).
    private func findHeaderTerminator(from start: Int) -> (headerEnd: Int, bodyStart: Int)? {
        var i = start
        let n = buffer.count
        while i < n {
            if buffer[i] == 0x0A {
                if i + 1 < n, buffer[i + 1] == 0x0A { return (i, i + 2) }
                if i + 2 < n, buffer[i + 1] == 0x0D, buffer[i + 2] == 0x0A { return (i - (i > start && buffer[i - 1] == 0x0D ? 1 : 0), i + 3) }
            }
            i += 1
        }
        return nil
    }

    /// Frames a message body for sending.
    public static func frame(_ body: Data) -> Data {
        var out = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        out.append(body)
        return out
    }
}
