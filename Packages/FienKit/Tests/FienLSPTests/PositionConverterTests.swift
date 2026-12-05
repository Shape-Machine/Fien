import Testing
@testable import FienLSP

@Suite struct PositionConverterTests {
    @Test func ascii() {
        let line = "hello world"
        for enc in PositionEncoding.allCases {
            for i in 0...11 {
                #expect(PositionConverter.character(fromUTF8Offset: i, in: line, encoding: enc) == i)
                #expect(PositionConverter.utf8Offset(fromCharacter: i, in: line, encoding: enc) == i)
            }
        }
    }

    @Test func multibyte() {
        let line = "aé世b" // a(1) é(2) 世(3) b(1)
        // UTF-8 offsets: a=0, é=1, 世=3, b=6, end=7
        #expect(PositionConverter.character(fromUTF8Offset: 6, in: line, encoding: .utf16) == 3)
        #expect(PositionConverter.character(fromUTF8Offset: 6, in: line, encoding: .utf32) == 3)
        #expect(PositionConverter.character(fromUTF8Offset: 6, in: line, encoding: .utf8) == 6)
        #expect(PositionConverter.utf8Offset(fromCharacter: 3, in: line, encoding: .utf16) == 6)
        #expect(PositionConverter.utf8Offset(fromCharacter: 2, in: line, encoding: .utf16) == 3)
        #expect(PositionConverter.utf8Offset(fromCharacter: 4, in: line, encoding: .utf16) == 7)
        // Mid-character UTF-8 offset snaps to character start.
        #expect(PositionConverter.character(fromUTF8Offset: 4, in: line, encoding: .utf16) == 2)
        #expect(PositionConverter.character(fromUTF8Offset: 4, in: line, encoding: .utf8) == 3)
    }

    @Test func emojiSurrogates() {
        let line = "x🌍y" // 🌍 = 4 bytes UTF-8, 2 UTF-16 units, 1 scalar
        #expect(PositionConverter.character(fromUTF8Offset: 5, in: line, encoding: .utf16) == 3)
        #expect(PositionConverter.character(fromUTF8Offset: 5, in: line, encoding: .utf32) == 2)
        #expect(PositionConverter.character(fromUTF8Offset: 5, in: line, encoding: .utf8) == 5)
        #expect(PositionConverter.utf8Offset(fromCharacter: 3, in: line, encoding: .utf16) == 5)
        #expect(PositionConverter.utf8Offset(fromCharacter: 2, in: line, encoding: .utf32) == 5)
        // Inside a surrogate pair -> start of the emoji.
        #expect(PositionConverter.utf8Offset(fromCharacter: 2, in: line, encoding: .utf16) == 1)
        let bytes = Array(line.utf8)
        #expect(PositionConverter.character(fromUTF8Offset: 6, in: bytes, encoding: .utf16) == 4)
    }

    @Test func clamping() {
        let line = "abc"
        #expect(PositionConverter.character(fromUTF8Offset: 99, in: line, encoding: .utf16) == 3)
        #expect(PositionConverter.character(fromUTF8Offset: -5, in: line, encoding: .utf16) == 0)
        #expect(PositionConverter.utf8Offset(fromCharacter: 99, in: line, encoding: .utf16) == 3)
        #expect(PositionConverter.utf8Offset(fromCharacter: 99, in: line, encoding: .utf8) == 3)
        #expect(PositionConverter.utf8Offset(fromCharacter: -1, in: line, encoding: .utf32) == 0)
        #expect(PositionConverter.character(fromUTF8Offset: 0, in: "", encoding: .utf16) == 0)
    }

    @Test func roundTripAllEncodings() {
        let line = "let 🎉 = \"héllo 世界\" // 👩‍👩‍👧"
        let bytes = Array(line.utf8)
        var boundaries: [Int] = []
        var o = 0
        for s in line.unicodeScalars { boundaries.append(o); o += String(s).utf8.count }
        boundaries.append(o)
        for enc in PositionEncoding.allCases {
            for b in boundaries {
                let ch = PositionConverter.character(fromUTF8Offset: b, in: bytes, encoding: enc)
                #expect(PositionConverter.utf8Offset(fromCharacter: ch, in: bytes, encoding: enc) == b)
            }
        }
        #expect(PositionConverter.character(fromUTF8Offset: bytes.count, in: bytes, encoding: .utf16) == line.utf16.count)
        #expect(PositionConverter.character(fromUTF8Offset: bytes.count, in: bytes, encoding: .utf32) == line.unicodeScalars.count)
    }

    @Test func positionHelpers() {
        let p = PositionConverter.position(line: 4, utf8Column: 5, lineText: "x🌍y", encoding: .utf16)
        #expect(p == Position(line: 4, character: 3))
        #expect(PositionConverter.utf8Column(of: p, lineText: "x🌍y", encoding: .utf16) == 5)
    }
}
