import Foundation
import FienBuffer

public struct FindQuery: Hashable, Sendable {
    public var pattern: String
    public var isRegex: Bool
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public init(pattern: String, isRegex: Bool = false, caseSensitive: Bool = false, wholeWord: Bool = false) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
    }
}

public enum FindError: Error, Sendable { case invalidRegex(String) }

/// Search inside a TextBuffer. Literal searches stream over chunks (works for multi-GB buffers);
/// regex searches decode the buffer (capped at `regexMaxBytes`).
public enum InBufferSearch {
    public static let regexMaxBytes = 256 << 20

    @inline(__always) static func isWordByte(_ c: UInt8) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80
    }

    static func isWholeWord(_ buffer: TextBuffer, _ r: Range<Int>) -> Bool {
        let before = r.lowerBound > 0 ? buffer.byte(at: r.lowerBound - 1) : nil
        let after = buffer.byte(at: r.upperBound)
        return !(before.map(isWordByte) ?? false) && !(after.map(isWordByte) ?? false)
    }

    /// Streams literal matches (non-overlapping) within `range`. Return false from `body` to stop.
    public static func forEachLiteral(in buffer: TextBuffer, needle: [UInt8], caseSensitive: Bool, wholeWord: Bool,
                                      range: Range<Int>? = nil, _ body: (Range<Int>) -> Bool) {
        let n = needle.count
        guard n > 0 else { return }
        let searchRange = range ?? 0..<buffer.length
        let lowerNeedle = caseSensitive ? needle : needle.map(asciiLower)
        var carry: [UInt8] = []
        var carryStart = searchRange.lowerBound
        var nextAllowed = searchRange.lowerBound  // enforce non-overlap
        var stop = false
        buffer.forEachChunk(in: searchRange) { chunk in
            var window = carry
            window.append(contentsOf: chunk)
            let windowStart = carryStart
            window.withUnsafeBufferPointer { w in
                var i = 0
                let limit = w.count - n
                while i <= limit {
                    let found: Int?
                    if caseSensitive {
                        if let p = memmem(w.baseAddress! + i, w.count - i, lowerNeedle, n) {
                            found = UnsafePointer<UInt8>(p.assumingMemoryBound(to: UInt8.self)) - w.baseAddress!
                        } else { found = nil }
                    } else {
                        var k = i
                        var f: Int? = nil
                        let first = lowerNeedle[0]
                        while k <= limit {
                            if asciiLower(w[k]) == first {
                                var j = 1
                                while j < n && asciiLower(w[k + j]) == lowerNeedle[j] { j += 1 }
                                if j == n { f = k; break }
                            }
                            k += 1
                        }
                        found = f
                    }
                    guard let idx = found else { break }
                    let abs = windowStart + idx
                    if abs >= nextAllowed {
                        let r = abs..<(abs + n)
                        if !wholeWord || isWholeWord(buffer, r) {
                            if !body(r) { stop = true; return }
                            nextAllowed = r.upperBound
                        }
                    }
                    i = idx + 1
                }
            }
            if stop { return false }
            let keep = min(n - 1, window.count)
            carry = Array(window.suffix(keep))
            carryStart = windowStart + window.count - keep
            return true
        }
    }

    @inline(__always) static func asciiLower(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c + 32 : c }

    public static func findAll(in buffer: TextBuffer, needle: [UInt8], wholeWord: Bool, caseSensitive: Bool, limit: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        forEachLiteral(in: buffer, needle: needle, caseSensitive: caseSensitive, wholeWord: wholeWord) { r in
            out.append(r)
            return out.count < limit
        }
        return out
    }

    public static func findNext(in buffer: TextBuffer, needle: [UInt8], from: Int, wrap: Bool, wholeWord: Bool, caseSensitive: Bool,
                                accept: (Range<Int>) -> Bool = { _ in true }) -> Range<Int>? {
        var result: Range<Int>?
        forEachLiteral(in: buffer, needle: needle, caseSensitive: caseSensitive, wholeWord: wholeWord, range: from..<buffer.length) { r in
            if accept(r) { result = r; return false }
            return true
        }
        if result == nil && wrap {
            forEachLiteral(in: buffer, needle: needle, caseSensitive: caseSensitive, wholeWord: wholeWord, range: 0..<min(buffer.length, from + needle.count)) { r in
                if accept(r) { result = r; return false }
                return true
            }
        }
        return result
    }

    // MARK: Query-based search

    public static func needsRegex(_ q: FindQuery) -> Bool {
        q.isRegex || (!q.caseSensitive && q.pattern.utf8.contains { $0 >= 0x80 })
    }

    public static func makeRegex(_ q: FindQuery) throws -> NSRegularExpression {
        var pattern = q.isRegex ? q.pattern : NSRegularExpression.escapedPattern(for: q.pattern)
        if q.wholeWord { pattern = "\\b(?:" + pattern + ")\\b" }
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if !q.caseSensitive { opts.insert(.caseInsensitive) }
        do { return try NSRegularExpression(pattern: pattern, options: opts) } catch {
            throw FindError.invalidRegex(error.localizedDescription)
        }
    }

    /// All matches for a query (byte ranges), up to `limit`.
    public static func findAll(_ q: FindQuery, in buffer: TextBuffer, limit: Int = 200_000, range: Range<Int>? = nil) throws -> [Range<Int>] {
        guard !q.pattern.isEmpty else { return [] }
        if !needsRegex(q) {
            var out: [Range<Int>] = []
            forEachLiteral(in: buffer, needle: Array(q.pattern.utf8), caseSensitive: q.caseSensitive, wholeWord: q.wholeWord, range: range) { r in
                out.append(r)
                return out.count < limit
            }
            return out
        }
        let regex = try makeRegex(q)
        let r = range ?? 0..<buffer.length
        guard r.count <= regexMaxBytes else { return [] }
        let bytes = buffer.bytes(in: r)
        let string = String(decoding: bytes, as: UTF8.self)
        let ns = string as NSString
        var out: [Range<Int>] = []
        let mapper = UTF16ToUTF8Mapper(bytes: bytes)
        regex.enumerateMatches(in: string, range: NSRange(location: 0, length: ns.length)) { m, _, stop in
            guard let m, m.range.length > 0 || q.isRegex else { return }
            if m.range.length == 0 { return }
            let lo = mapper.byteOffset(forUTF16: m.range.location)
            let hi = mapper.byteOffset(forUTF16: m.range.location + m.range.length)
            out.append((r.lowerBound + lo)..<(r.lowerBound + hi))
            if out.count >= limit { stop.pointee = true }
        }
        return out
    }

    /// Expands a replacement template ($0, $1, \n, \t) for a regex match at `range`.
    public static func replacement(for q: FindQuery, template: String, matchedText: String) -> String {
        guard q.isRegex, let regex = try? makeRegex(q) else { return template }
        let ns = matchedText as NSString
        guard let m = regex.firstMatch(in: matchedText, range: NSRange(location: 0, length: ns.length)) else { return template }
        let t = template.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
        return regex.replacementString(for: m, in: matchedText, offset: 0, template: t)
    }
}

/// Converts UTF-16 offsets of a decoded byte array back to UTF-8 byte offsets (monotonic queries are fast).
struct UTF16ToUTF8Mapper {
    let bytes: [UInt8]
    private var checkpoints: [(u16: Int, byte: Int)] = []

    init(bytes: [UInt8]) {
        self.bytes = bytes
        var u16 = 0
        var i = 0
        var cps: [(Int, Int)] = [(0, 0)]
        while i < bytes.count {
            let b = bytes[i]
            let len: Int
            if b < 0x80 { len = 1; u16 += 1 } else if b & 0xE0 == 0xC0 { len = 2; u16 += 1 } else if b & 0xF0 == 0xE0 { len = 3; u16 += 1 } else { len = 4; u16 += 2 }
            i += len
            if i % 4096 < len { cps.append((u16, i)) }
        }
        checkpoints = cps.map { (u16: $0.0, byte: $0.1) }
    }

    func byteOffset(forUTF16 target: Int) -> Int {
        var lo = 0, hi = checkpoints.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if checkpoints[mid].u16 <= target { lo = mid } else { hi = mid - 1 }
        }
        var u16 = checkpoints[lo].u16
        var i = checkpoints[lo].byte
        while i < bytes.count && u16 < target {
            let b = bytes[i]
            if b < 0x80 { u16 += 1; i += 1 } else if b & 0xE0 == 0xC0 { u16 += 1; i += 2 } else if b & 0xF0 == 0xE0 { u16 += 1; i += 3 } else { u16 += 2; i += 4 }
        }
        return min(i, bytes.count)
    }
}
