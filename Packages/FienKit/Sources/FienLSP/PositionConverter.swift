import Foundation

/// Converts columns between UTF-8 byte offsets (Fien's internal representation)
/// and LSP `character` offsets in the negotiated `PositionEncoding`.
///
/// `line` is the text of a single line (a trailing newline, if present, is treated as text).
/// Out-of-range inputs are clamped to the line; offsets inside a multi-unit character are
/// snapped to that character's start.
public enum PositionConverter {
    /// UTF-8 byte column -> LSP character column.
    public static func character(fromUTF8Offset offset: Int, in line: [UInt8], encoding: PositionEncoding) -> Int {
        let target = max(0, min(offset, line.count))
        if encoding == .utf8 { return snapUTF8(target, in: line) }
        var i = 0, units = 0
        while i < target {
            let len = scalarLength(line[i])
            if i + len > target { break } // inside a scalar: snap to its start
            units += (encoding == .utf16 && len == 4) ? 2 : 1
            i += len
        }
        return units
    }

    /// LSP character column -> UTF-8 byte column.
    public static func utf8Offset(fromCharacter character: Int, in line: [UInt8], encoding: PositionEncoding) -> Int {
        let target = max(0, character)
        if encoding == .utf8 { return snapUTF8(min(target, line.count), in: line) }
        var i = 0, units = 0
        while i < line.count {
            let len = min(scalarLength(line[i]), line.count - i)
            let w = (encoding == .utf16 && len == 4) ? 2 : 1
            if units + w > target { break } // target falls inside this scalar (or before it)
            units += w
            i += len
        }
        return i
    }

    public static func character(fromUTF8Offset offset: Int, in line: String, encoding: PositionEncoding) -> Int {
        character(fromUTF8Offset: offset, in: Array(line.utf8), encoding: encoding)
    }

    public static func utf8Offset(fromCharacter character: Int, in line: String, encoding: PositionEncoding) -> Int {
        utf8Offset(fromCharacter: character, in: Array(line.utf8), encoding: encoding)
    }

    /// Builds an LSP position from a line number and UTF-8 column.
    public static func position(line: Int, utf8Column: Int, lineText: [UInt8], encoding: PositionEncoding) -> Position {
        Position(line: line, character: character(fromUTF8Offset: utf8Column, in: lineText, encoding: encoding))
    }

    public static func position(line: Int, utf8Column: Int, lineText: String, encoding: PositionEncoding) -> Position {
        position(line: line, utf8Column: utf8Column, lineText: Array(lineText.utf8), encoding: encoding)
    }

    /// The UTF-8 column for an LSP position, given that line's text.
    public static func utf8Column(of position: Position, lineText: [UInt8], encoding: PositionEncoding) -> Int {
        utf8Offset(fromCharacter: position.character, in: lineText, encoding: encoding)
    }

    public static func utf8Column(of position: Position, lineText: String, encoding: PositionEncoding) -> Int {
        utf8Column(of: position, lineText: Array(lineText.utf8), encoding: encoding)
    }

    // MARK: Private

    /// Byte length of a UTF-8 sequence from its lead byte (invalid bytes count as 1).
    @inline(__always)
    static func scalarLength(_ b: UInt8) -> Int {
        switch b {
        case 0x00..<0x80: 1
        case 0xC0..<0xE0: 2
        case 0xE0..<0xF0: 3
        case 0xF0..<0xF8: 4
        default: 1 // continuation or invalid byte
        }
    }

    /// Moves a byte offset back to the start of the scalar containing it.
    static func snapUTF8(_ offset: Int, in line: [UInt8]) -> Int {
        var o = offset
        while o > 0, o < line.count, line[o] & 0xC0 == 0x80 {
            // Only snap within a plausible sequence (max 3 continuation bytes).
            if offset - o >= 3 { return offset }
            o -= 1
        }
        return o
    }
}
