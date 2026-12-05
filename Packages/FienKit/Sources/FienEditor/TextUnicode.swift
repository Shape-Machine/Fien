import Foundation

/// Unicode helpers operating on UTF-8 line bytes.
public enum TextUnicode {
    /// Display width of a scalar in a monospaced grid (0, 1 or 2).
    @inline(__always)
    public static func width(of s: Unicode.Scalar) -> Int {
        let v = s.value
        if v < 0x300 { return v < 0x20 || v == 0x7F ? 1 : 1 }
        let p = s.properties
        switch p.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: break
        }
        if v == 0x200D || (0xFE00...0xFE0F).contains(v) { return 0 }
        if isWide(v) || p.isEmojiPresentation { return 2 }
        return 1
    }

    @inline(__always)
    static func isWide(_ v: UInt32) -> Bool {
        (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) || (0x3041...0x33FF).contains(v)
            || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xA000...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFE30...0xFE4F).contains(v)
            || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) || (0x1F300...0x1F64F).contains(v)
            || (0x1F900...0x1F9FF).contains(v) || (0x20000...0x3FFFD).contains(v)
    }

    /// Width of a grapheme cluster.
    public static func width(of c: Character) -> Int {
        var w = 0
        for s in c.unicodeScalars { w = max(w, width(of: s)) }
        if c.unicodeScalars.count > 1 && c.unicodeScalars.contains(where: { $0.properties.isEmoji && $0.value > 0xFF }) { w = 2 }
        return max(w, c.unicodeScalars.first.map { $0.value < 0x20 ? 1 : 0 } ?? 0)
    }

    /// Display column of a byte column within a line (tabs expanded).
    public static func displayColumn(ofByte byteColumn: Int, in line: [UInt8], tabSize: Int) -> Int {
        var col = 0
        var i = 0
        let end = min(byteColumn, line.count)
        // ASCII fast path.
        while i < end {
            let b = line[i]
            if b == 9 { col += tabSize - col % tabSize; i += 1; continue }
            if b < 0x80 { col += 1; i += 1; continue }
            break
        }
        if i >= end { return col }
        let s = String(decoding: line[i...], as: UTF8.self)
        var offset = i
        for ch in s {
            if offset >= end { break }
            let len = ch.utf8.count
            col += ch == "\t" ? tabSize - col % tabSize : width(of: ch)
            offset += len
        }
        return col
    }

    /// Byte column closest to (not exceeding) a display column.
    public static func byteColumn(forDisplayColumn target: Int, in line: [UInt8], tabSize: Int) -> Int {
        var col = 0
        var offset = 0
        var i = 0
        while i < line.count {
            let b = line[i]
            if b >= 0x80 { break }
            let w = b == 9 ? tabSize - col % tabSize : 1
            if col + w > target { return (target - col) * 2 >= w ? i + 1 : i }
            col += w
            i += 1
        }
        if i >= line.count { return line.count }
        offset = i
        for ch in String(decoding: line[i...], as: UTF8.self) {
            let w = ch == "\t" ? tabSize - col % tabSize : width(of: ch)
            if col + w > target { return (target - col) * 2 >= w && w > 0 ? offset + ch.utf8.count : offset }
            col += w
            offset += ch.utf8.count
        }
        return line.count
    }

    /// Total display width of a line.
    public static func displayWidth(of line: [UInt8], tabSize: Int) -> Int {
        displayColumn(ofByte: line.count, in: line, tabSize: tabSize)
    }

    /// Next grapheme boundary after byteColumn (or line.count).
    public static func nextGraphemeBoundary(in line: [UInt8], after byteColumn: Int) -> Int {
        if byteColumn >= line.count { return line.count }
        let b = line[byteColumn]
        if b < 0x80 && b != 13 && (byteColumn + 1 >= line.count || line[byteColumn + 1] < 0x80) { return byteColumn + 1 }
        let s = String(decoding: line[byteColumn...], as: UTF8.self)
        guard let first = s.first else { return line.count }
        return byteColumn + first.utf8.count
    }

    /// Previous grapheme boundary before byteColumn (or 0).
    public static func previousGraphemeBoundary(in line: [UInt8], before byteColumn: Int) -> Int {
        if byteColumn <= 0 { return 0 }
        let c = min(byteColumn, line.count)
        if line[c - 1] < 0x80 && (c - 2 < 0 || line[c - 2] < 0x80) { return c - 1 }
        // Decode from a safe start: up to 64 bytes back to a scalar boundary at an ASCII byte or line start.
        var start = max(0, c - 64)
        while start > 0 && line[start] & 0xC0 == 0x80 { start -= 1 }
        let s = String(decoding: line[start..<c], as: UTF8.self)
        guard let last = s.last else { return max(0, c - 1) }
        return c - last.utf8.count
    }

    /// Snaps a byte column to a grapheme boundary (at or before).
    public static func snapToBoundary(in line: [UInt8], _ byteColumn: Int) -> Int {
        let c = max(0, min(byteColumn, line.count))
        if c == 0 || c == line.count { return c }
        var start = c
        while start > 0 && line[start] & 0xC0 == 0x80 { start -= 1 }
        return start
    }

    public enum CharClass: Equatable {
        case whitespace, word, punctuation, newline
    }

    @inline(__always)
    public static func charClass(_ scalar: Unicode.Scalar) -> CharClass {
        if scalar == "\n" { return .newline }
        if scalar == " " || scalar == "\t" || scalar.properties.isWhitespace { return .whitespace }
        if scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil { return .word }
        if scalar.value >= 0x80 && scalar.properties.isEmoji { return .word }
        return .punctuation
    }

    /// Word boundary to the right (Sublime-like: skip whitespace, then a run of same class).
    public static func nextWordBoundary(in line: [UInt8], from byteColumn: Int) -> Int {
        let scalars = scalarsWithOffsets(line)
        var i = scalars.firstIndex { $0.offset >= byteColumn } ?? scalars.count
        while i < scalars.count && charClass(scalars[i].scalar) == .whitespace { i += 1 }
        guard i < scalars.count else { return line.count }
        let cls = charClass(scalars[i].scalar)
        while i < scalars.count && charClass(scalars[i].scalar) == cls { i += 1 }
        return i < scalars.count ? scalars[i].offset : line.count
    }

    public static func previousWordBoundary(in line: [UInt8], from byteColumn: Int) -> Int {
        let scalars = scalarsWithOffsets(line)
        var i = (scalars.lastIndex { $0.offset < byteColumn } ?? -1)
        while i >= 0 && charClass(scalars[i].scalar) == .whitespace { i -= 1 }
        guard i >= 0 else { return 0 }
        let cls = charClass(scalars[i].scalar)
        while i >= 0 && charClass(scalars[i].scalar) == cls { i -= 1 }
        return i >= 0 ? scalars[i + 1].offset : 0
    }

    /// Range of the word at a byte column (empty if none).
    public static func wordRange(in line: [UInt8], at byteColumn: Int) -> Range<Int> {
        let scalars = scalarsWithOffsets(line)
        guard !scalars.isEmpty else { return 0..<0 }
        var idx = scalars.firstIndex { $0.offset >= byteColumn } ?? scalars.count
        // Prefer the word to the left if the caret is just after a word.
        if idx == scalars.count || charClass(scalars[idx].scalar) != .word {
            if idx > 0 && charClass(scalars[idx - 1].scalar) == .word { idx -= 1 } else if idx == scalars.count { return byteColumn..<byteColumn }
        }
        let cls = charClass(scalars[idx].scalar)
        guard cls == .word else { return byteColumn..<byteColumn }
        var lo = idx, hi = idx
        while lo > 0 && charClass(scalars[lo - 1].scalar) == cls { lo -= 1 }
        while hi + 1 < scalars.count && charClass(scalars[hi + 1].scalar) == cls { hi += 1 }
        let end = hi + 1 < scalars.count ? scalars[hi + 1].offset : line.count
        return scalars[lo].offset..<end
    }

    public static func scalarsWithOffsets(_ line: [UInt8]) -> [(offset: Int, scalar: Unicode.Scalar)] {
        var out: [(Int, Unicode.Scalar)] = []
        out.reserveCapacity(line.count)
        var offset = 0
        for s in String(decoding: line, as: UTF8.self).unicodeScalars {
            out.append((offset, s))
            offset += UTF8.width(s)
        }
        return out
    }

    // MARK: UTF-16 conversions within a line

    public static func utf16Offset(ofByte byteColumn: Int, in line: [UInt8]) -> Int {
        var u16 = 0
        var i = 0
        let end = min(byteColumn, line.count)
        while i < end {
            let b = line[i]
            if b < 0x80 { u16 += 1; i += 1 }
            else if b & 0xE0 == 0xC0 { u16 += 1; i += 2 }
            else if b & 0xF0 == 0xE0 { u16 += 1; i += 3 }
            else { u16 += 2; i += 4 }
        }
        return u16
    }

    public static func byteOffset(ofUTF16 u16Target: Int, in line: [UInt8]) -> Int {
        var u16 = 0
        var i = 0
        while i < line.count && u16 < u16Target {
            let b = line[i]
            if b < 0x80 { u16 += 1; i += 1 }
            else if b & 0xE0 == 0xC0 { u16 += 1; i += 2 }
            else if b & 0xF0 == 0xE0 { u16 += 1; i += 3 }
            else { u16 += 2; i += 4 }
        }
        return min(i, line.count)
    }
}
