import Foundation
import Testing
@testable import FienLSP

@Suite struct FramingTests {
    func frame(_ s: String) -> Data { MessageFramer.frame(Data(s.utf8)) }

    @Test func singleMessage() {
        var f = MessageFramer()
        let out = f.append(frame(#"{"a":1}"#))
        #expect(out.map { String(decoding: $0, as: UTF8.self) } == [#"{"a":1}"#])
        #expect(f.bufferedByteCount == 0)
    }

    @Test func lotsOfNoiseBeforeAMessageDoesntOverflowTheStack() {
        var f = MessageFramer()
        var d = Data(String(repeating: "log line\n\n", count: 50_000).utf8)
        d.append(frame(#"{"ok":true}"#))
        let out = f.append(d).map { String(decoding: $0, as: UTF8.self) }
        #expect(out == [#"{"ok":true}"#])
    }

    @Test func mergedMessages() {
        var f = MessageFramer()
        var d = frame(#"{"a":1}"#)
        d.append(frame(#"{"b":2}"#))
        d.append(frame(#"{"c":3}"#))
        let out = f.append(d).map { String(decoding: $0, as: UTF8.self) }
        #expect(out == [#"{"a":1}"#, #"{"b":2}"#, #"{"c":3}"#])
    }

    @Test func byteByByteWithUnicode() {
        let bodies = [#"{"text":"héllo 🌍 世界"}"#, #"{"x":"\r\n\r\n"}"#, "{}"]
        var all = Data()
        for b in bodies { all.append(frame(b)) }
        var f = MessageFramer()
        var out: [String] = []
        for byte in all { out += f.append(Data([byte])).map { String(decoding: $0, as: UTF8.self) } }
        #expect(out == bodies)
    }

    @Test func randomSplits() {
        let bodies = (0..<50).map { i in #"{"id":\#(i),"s":"\#(String(repeating: "é🌍", count: i))"}"# }
        var all = Data()
        for b in bodies { all.append(frame(b)) }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            var f = MessageFramer()
            var out: [String] = []
            var i = 0
            while i < all.count {
                let n = Int.random(in: 1...97, using: &rng)
                let end = min(all.count, i + n)
                out += f.append(all.subdata(in: i..<end)).map { String(decoding: $0, as: UTF8.self) }
                i = end
            }
            #expect(out == bodies)
        }
    }

    @Test func extraHeadersAndCaseInsensitive() {
        var f = MessageFramer()
        let body = #"{"ok":true}"#
        let raw = "content-type: application/vscode-jsonrpc; charset=utf-8\r\nCONTENT-LENGTH: \(body.utf8.count)\r\n\r\n\(body)"
        let split = raw.utf8.count / 2
        let bytes = Array(raw.utf8)
        var out = f.append(bytes: Array(bytes[..<split]))
        out += f.append(bytes: Array(bytes[split...]))
        #expect(out.map { String(decoding: $0, as: UTF8.self) } == [body])
    }

    @Test func headerSplitAcrossCRLF() {
        let body = #"{"k":"v"}"#
        let raw = Array("Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
        for cut in 1..<raw.count {
            var f = MessageFramer()
            var out = f.append(bytes: Array(raw[..<cut]))
            out += f.append(bytes: Array(raw[cut...]))
            #expect(out.count == 1, "cut at \(cut)")
        }
    }

    @Test func emptyBody() {
        var f = MessageFramer()
        let out = f.append(Data("Content-Length: 0\r\n\r\nContent-Length: 2\r\n\r\n{}".utf8))
        #expect(out.count == 2)
        #expect(out[0].isEmpty)
    }
}

@Suite struct FramingResyncTests {
    func frame(_ s: String) -> Data { MessageFramer.frame(Data(s.utf8)) }
    func strings(_ d: [Data]) -> [String] { d.map { String(decoding: $0, as: UTF8.self) } }

    @Test func noiseWithoutNewlineBeforeHeader() {
        var f = MessageFramer()
        var d = Data("log text".utf8)
        d.append(frame(#"{"a":1}"#))
        d.append(frame(#"{"b":2}"#))
        #expect(strings(f.append(d)) == [#"{"a":1}"#, #"{"b":2}"#])
    }

    @Test func noiseWithoutNewlineByteByByte() {
        var all = Data("[info] starting".utf8)
        all.append(frame(#"{"a":1}"#))
        all.append(Data("more noise".utf8))
        all.append(frame(#"{"b":2}"#))
        var f = MessageFramer()
        var out: [String] = []
        for byte in all { out += strings(f.append(Data([byte]))) }
        #expect(out == [#"{"a":1}"#, #"{"b":2}"#])
    }

    @Test func malformedBlockFollowedByTwoValidMessages() {
        var f = MessageFramer()
        // A block with a misspelled header and a "body" that must not be taken as the next header.
        var d = Data("Content-Lngth: 5\r\n\r\nhello".utf8)
        d.append(frame(#"{"a":1}"#))
        d.append(frame(#"{"b":2}"#))
        #expect(strings(f.append(d)) == [#"{"a":1}"#, #"{"b":2}"#])
    }

    @Test func invalidLengthValueResyncs() {
        var f = MessageFramer()
        var d = Data("Content-Length: abc\r\n\r\n".utf8)
        d.append(frame(#"{"a":1}"#))
        d.append(frame(#"{"b":2}"#))
        #expect(strings(f.append(d)) == [#"{"a":1}"#, #"{"b":2}"#])
    }
}
