import Foundation
import Testing
@testable import FienBuffer

@Suite struct EncodingDecodeTests {
    @Test func utf16LoneSurrogateDecodesLeniently() {
        // "a", lone high surrogate D800, "b"
        let le = TextBuffer.decode(data: Data([0xFF, 0xFE, 0x61, 0x00, 0x00, 0xD8, 0x62, 0x00]))
        #expect(le.encoding == .utf16LE)
        #expect(le.buffer.string == "a\u{FFFD}b")
        let be = TextBuffer.decode(data: Data([0xFE, 0xFF, 0x00, 0x61, 0xDC, 0x00, 0x00, 0x62]))
        #expect(be.encoding == .utf16BE)
        #expect(be.buffer.string == "a\u{FFFD}b")
    }

    @Test func utf16TrailingOddByteIsKept() {
        let le = TextBuffer.decode(data: Data([0xFF, 0xFE, 0x61, 0x00, 0x62]))
        #expect(le.buffer.string == "a\u{FFFD}")
        let forced = TextBuffer.decode(data: Data([0x61]), forcedEncoding: .utf16LE)
        #expect(forced.buffer.length > 0)
    }

    @Test func cp1252UndefinedBytesDecodeAsC1() {
        let bytes: [UInt8] = [0x48, 0x80, 0x81, 0x8D, 0x8F, 0x90, 0x9D, 0x93, 0xE9]
        let t = TextBuffer.decode(data: Data(bytes))
        #expect(t.encoding == .windowsLatin1)
        #expect(t.buffer.string == "H\u{20AC}\u{81}\u{8D}\u{8F}\u{90}\u{9D}\u{201C}\u{E9}")
    }

    @Test func cp1252RoundTripsEveryByte() throws {
        let all = (0...255).map { UInt8($0) }.filter { $0 != 10 && $0 != 13 }
        let t = TextBuffer.decode(data: Data(all), forcedEncoding: .windowsLatin1)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fien-cp1252-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try t.buffer.write(to: url, encoding: .windowsLatin1, lineEnding: .lf)
        #expect([UInt8](try Data(contentsOf: url)) == all)
    }

    @Test func cp1252RejectsUnrepresentableText() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fien-cp1252-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: (any Error).self) {
            try TextBuffer("日本").write(to: url, encoding: .windowsLatin1, lineEnding: .lf)
        }
    }
}
