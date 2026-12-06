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
    ///
    /// Robust against noise (e.g. a server's log output on stdout):
    /// - `Content-Length:` is matched case-insensitively anywhere in the header block, not only
    ///   at the start of a line, so junk without a trailing newline (`log textContent-Length: 12`)
    ///   doesn't swallow the header.
    /// - A complete block with no usable `Content-Length` is skipped by scanning forward to the
    ///   next `Content-Length:` occurrence (resync), instead of treating whatever follows the
    ///   block's blank line as the next header.
    /// Iterative, so any amount of noise is fine.
    private mutating func parseHeader() -> (Int, Int)? {
        while true {
            // Skip stray leading CR/LF between messages.
            while readIndex < buffer.count, buffer[readIndex] == 0x0D || buffer[readIndex] == 0x0A {
                readIndex += 1
            }
            guard let end = findHeaderTerminator(from: readIndex) else { return nil }
            var searchFrom = readIndex
            while let match = findContentLength(from: searchFrom, to: end.headerEnd) {
                if let length = parseLengthValue(from: match.valueStart, to: end.headerEnd) {
                    return (length, end.bodyStart)
                }
                searchFrom = match.valueStart
            }
            // Malformed block: resync at the next `Content-Length` occurrence after this block's
            // start (it may lie past the block terminator, e.g. after a stray blank line in noise).
            if let next = findContentLength(from: end.headerEnd, to: buffer.count) {
                readIndex = next.nameStart
                continue
            }
            // No candidate buffered yet: drop the block. Whatever follows is scanned as a new block,
            // and since `Content-Length:` is matched anywhere within it, leading junk is harmless.
            readIndex = end.bodyStart
        }
    }

    private static let contentLengthName: [UInt8] = Array("content-length".utf8)

    @inline(__always) private static func lower(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? b + 0x20 : b
    }

    /// Case-insensitive search for `content-length<spaces>:` within `[from, to)`.
    private func findContentLength(from: Int, to: Int) -> (nameStart: Int, valueStart: Int)? {
        let name = Self.contentLengthName
        guard to - from >= name.count else { return nil }
        var i = from
        while i + name.count <= to {
            if Self.lower(buffer[i]) == name[0] {
                var k = 1
                while k < name.count, Self.lower(buffer[i + k]) == name[k] { k += 1 }
                if k == name.count {
                    var j = i + k
                    while j < to, buffer[j] == 0x20 || buffer[j] == 0x09 { j += 1 }
                    if j < to, buffer[j] == 0x3A { return (i, j + 1) }
                }
            }
            i += 1
        }
        return nil
    }

    /// Parses `<spaces>digits<spaces>` up to the end of the line (or `to`).
    private func parseLengthValue(from: Int, to: Int) -> Int? {
        var i = from
        while i < to, buffer[i] == 0x20 || buffer[i] == 0x09 { i += 1 }
        var value = 0
        var digits = 0
        while i < to, buffer[i] >= 0x30, buffer[i] <= 0x39 {
            let (m, o1) = value.multipliedReportingOverflow(by: 10)
            let (a, o2) = m.addingReportingOverflow(Int(buffer[i] - 0x30))
            if o1 || o2 { return nil }
            value = a
            digits += 1
            i += 1
        }
        guard digits > 0 else { return nil }
        while i < to, buffer[i] == 0x20 || buffer[i] == 0x09 { i += 1 }
        guard i == to || buffer[i] == 0x0D || buffer[i] == 0x0A else { return nil }
        return value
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
