import Foundation

/// Minimal-diff edits on JSONC text: replace or insert a top-level key's value while preserving
/// comments, ordering and formatting everywhere else.
public enum JSONCEditor {
    public struct Member: Sendable, Equatable {
        public var key: String
        /// UTF-8 byte offsets into the text.
        public var keyStart: Int
        public var valueStart: Int
        public var valueEnd: Int
    }

    public struct Document: Sendable, Equatable {
        public var openBrace: Int
        public var closeBrace: Int
        public var members: [Member]
    }

    /// Scans the top-level object. Returns nil when the text is not a (JSONC) object.
    public static func scan(_ text: String) -> Document? {
        let b = Array(text.utf8)
        let s = Scanner(b: b)
        var i = s.skipTrivia(0)
        guard i < b.count, b[i] == UInt8(ascii: "{") else { return nil }
        let open = i
        i += 1
        var members: [Member] = []
        while true {
            i = s.skipTrivia(i)
            guard i < b.count else { return nil }
            if b[i] == UInt8(ascii: "}") { return Document(openBrace: open, closeBrace: i, members: members) }
            guard b[i] == UInt8(ascii: "\"") else { return nil }
            let keyStart = i
            guard let keyEnd = s.skipString(i) else { return nil }
            let rawKey = String(decoding: b[keyStart..<keyEnd], as: UTF8.self)
            let key = (try? JSONSerialization.jsonObject(with: Data(rawKey.utf8), options: .fragmentsAllowed)) as? String ?? rawKey
            i = s.skipTrivia(keyEnd)
            guard i < b.count, b[i] == UInt8(ascii: ":") else { return nil }
            i = s.skipTrivia(i + 1)
            guard i < b.count, let valueEnd = s.skipValue(i), valueEnd > i else { return nil }
            members.append(Member(key: key, keyStart: keyStart, valueStart: i, valueEnd: valueEnd))
            i = s.skipTrivia(valueEnd)
            guard i < b.count else { return nil }
            if b[i] == UInt8(ascii: ",") { i += 1; continue }
            if b[i] == UInt8(ascii: "}") { return Document(openBrace: open, closeBrace: i, members: members) }
            return nil
        }
    }

    /// Sets top-level `key` to `value`. Replaces the existing value in place (the last occurrence,
    /// which is the effective one) or inserts a new member after the last one.
    /// - Throws: `JSONCError` when the text is non-empty but not an editable JSONC object.
    public static func setTopLevelValue(_ value: JSONValue, forKey key: String, in text: String) throws -> String {
        try setTopLevelRawValue(value.jsonText, forKey: key, in: text)
    }

    public static func setTopLevelRawValue(_ valueText: String, forKey key: String, in text: String) throws -> String {
        let keyText = JSONValue.quote(key)
        guard let doc = scan(text) else {
            if JSONC.stripCommentsAndTrailingCommas(text).allSatisfy(\.isWhitespace) {
                let prefix = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
                return prefix + "{\n  \(keyText): \(valueText)\n}\n"
            }
            throw JSONCError("Cannot update settings: the file is not a valid JSON object")
        }
        var b = Array(text.utf8)
        if let m = doc.members.last(where: { $0.key == key }) {
            b.replaceSubrange(m.valueStart..<m.valueEnd, with: Array(valueText.utf8))
            return String(decoding: b, as: UTF8.self)
        }

        let s = Scanner(b: b)
        if let last = doc.members.last {
            let indent = s.indentation(ofLineContaining: doc.members[0].keyStart)
            // Is there a trailing comma after the last member?
            let afterValue = s.skipTrivia(last.valueEnd)
            let hasTrailingComma = afterValue < b.count && b[afterValue] == UInt8(ascii: ",")
            let p = hasTrailingComma ? afterValue + 1 : last.valueEnd
            let eol = s.endOfLineSkippingSpacesAndLineComment(p)
            let member = "\n" + indent + keyText + ": " + valueText + (hasTrailingComma ? "," : "")
            b.insert(contentsOf: Array(member.utf8), at: eol)
            if !hasTrailingComma { b.insert(UInt8(ascii: ","), at: last.valueEnd) }
            return String(decoding: b, as: UTF8.self)
        }

        // Empty object: insert before the closing brace.
        let indent = s.firstIndentation(after: doc.openBrace, before: doc.closeBrace) ?? "  "
        let lineStart = s.lineStart(doc.closeBrace)
        let onlySpacesBefore = b[lineStart..<doc.closeBrace].allSatisfy { $0 == 0x20 || $0 == 0x09 }
        if onlySpacesBefore, lineStart > doc.openBrace {
            b.insert(contentsOf: Array((indent + keyText + ": " + valueText + "\n").utf8), at: lineStart)
        } else {
            b.insert(contentsOf: Array(("\n" + indent + keyText + ": " + valueText + "\n").utf8), at: doc.closeBrace)
        }
        return String(decoding: b, as: UTF8.self)
    }

    // MARK: Scanner

    struct Scanner {
        let b: [UInt8]

        func skipTrivia(_ start: Int) -> Int {
            var i = start
            while i < b.count {
                let c = b[i]
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { i += 1; continue }
                if c == UInt8(ascii: "/"), i + 1 < b.count {
                    if b[i + 1] == UInt8(ascii: "/") {
                        while i < b.count, b[i] != 0x0A { i += 1 }
                        continue
                    }
                    if b[i + 1] == UInt8(ascii: "*") {
                        i += 2
                        while i + 1 < b.count, !(b[i] == UInt8(ascii: "*") && b[i + 1] == UInt8(ascii: "/")) { i += 1 }
                        i = min(b.count, i + 2)
                        continue
                    }
                }
                break
            }
            return i
        }

        /// `i` at an opening quote; returns the index after the closing quote.
        func skipString(_ start: Int) -> Int? {
            var i = start + 1
            while i < b.count {
                if b[i] == UInt8(ascii: "\\") { i += 2; continue }
                if b[i] == UInt8(ascii: "\"") { return i + 1 }
                i += 1
            }
            return nil
        }

        func skipValue(_ start: Int) -> Int? {
            guard start < b.count else { return nil }
            let c = b[start]
            if c == UInt8(ascii: "\"") { return skipString(start) }
            if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") {
                var depth = 0
                var i = start
                while i < b.count {
                    let ch = b[i]
                    if ch == UInt8(ascii: "\"") { guard let e = skipString(i) else { return nil }; i = e; continue }
                    if ch == UInt8(ascii: "/"), i + 1 < b.count, b[i + 1] == UInt8(ascii: "/") || b[i + 1] == UInt8(ascii: "*") {
                        i = skipTrivia(i); continue
                    }
                    if ch == UInt8(ascii: "{") || ch == UInt8(ascii: "[") { depth += 1 }
                    if ch == UInt8(ascii: "}") || ch == UInt8(ascii: "]") {
                        depth -= 1
                        if depth == 0 { return i + 1 }
                    }
                    i += 1
                }
                return nil
            }
            var i = start
            while i < b.count {
                let ch = b[i]
                if ch == UInt8(ascii: ",") || ch == UInt8(ascii: "}") || ch == UInt8(ascii: "]")
                    || ch == 0x20 || ch == 0x09 || ch == 0x0A || ch == 0x0D || ch == UInt8(ascii: "/") { break }
                i += 1
            }
            return i
        }

        func lineStart(_ i: Int) -> Int {
            var j = i
            while j > 0, b[j - 1] != 0x0A { j -= 1 }
            return j
        }

        func indentation(ofLineContaining i: Int) -> String {
            let start = lineStart(i)
            var j = start
            while j < i, b[j] == 0x20 || b[j] == 0x09 { j += 1 }
            let s = String(decoding: b[start..<j], as: UTF8.self)
            return j == i ? s : "  "
        }

        /// From `p`, skips spaces/tabs and a `//` comment; returns the index of the newline (or the
        /// position where something else starts).
        func endOfLineSkippingSpacesAndLineComment(_ p: Int) -> Int {
            var i = p
            while i < b.count, b[i] == 0x20 || b[i] == 0x09 { i += 1 }
            if i + 1 < b.count, b[i] == UInt8(ascii: "/"), b[i + 1] == UInt8(ascii: "/") {
                while i < b.count, b[i] != 0x0A { i += 1 }
                return i
            }
            if i < b.count, b[i] == 0x0A || b[i] == 0x0D { return i }
            return p
        }

        func firstIndentation(after open: Int, before close: Int) -> String? {
            var i = open + 1
            while i < close {
                if b[i] == 0x0A {
                    var j = i + 1
                    while j < close, b[j] == 0x20 || b[j] == 0x09 { j += 1 }
                    if j > i + 1, j < close, b[j] != 0x0A { return String(decoding: b[(i + 1)..<j], as: UTF8.self) }
                    i = j
                    continue
                }
                i += 1
            }
            return nil
        }
    }
}
