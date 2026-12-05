import Foundation
import Testing
@testable import FienBuffer

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

func modelLines(_ b: [UInt8]) -> [Range<Int>] {
    var out: [Range<Int>] = []
    var s = 0
    for (i, c) in b.enumerated() where c == 10 { out.append(s..<i); s = i + 1 }
    out.append(s..<b.count)
    return out
}

@Test func emptyBuffer() {
    let b = TextBuffer()
    #expect(b.length == 0)
    #expect(b.lineCount == 1)
    #expect(b.lineRange(0) == 0..<0)
    #expect(b.string == "")
}

@Test func basicEdits() {
    var b = TextBuffer("hello\nworld")
    #expect(b.lineCount == 2)
    #expect(b.lineString(1) == "world")
    b.insert(", there", at: 5)
    #expect(b.string == "hello, there\nworld")
    b.delete(0..<7)
    #expect(b.string == "there\nworld")
    b.replace(5..<6, with: "\n\n")
    #expect(b.lineCount == 3)
    #expect(b.lineString(2) == "world")
    #expect(b.line(at: 7) == 2)
    #expect(b.position(of: 8) == TextPosition(line: 2, column: 1))
}

@Test func snapshotsAreIndependent() {
    var a = TextBuffer("abc")
    let snap = a
    a.insert("X", at: 1)
    a.insert("Y", at: 2)
    #expect(snap.string == "abc")
    #expect(a.string == "aXYbc")
    var c = snap
    c.insert("Z", at: 3)
    #expect(c.string == "abcZ")
    #expect(a.string == "aXYbc")
}

@Test func typingCoalescesPieces() {
    var b = TextBuffer("")
    for (i, ch) in "the quick brown fox".utf8.enumerated() {
        b.replace(i..<i, with: [ch])
    }
    #expect(b.string == "the quick brown fox")
}

@Test func randomizedAgainstModel() {
    var rng = SplitMix(state: 42)
    let alphabet: [UInt8] = Array("ab\ncdé\n🙂x".utf8)
    for round in 0..<20 {
        var model: [UInt8] = (0..<Int.random(in: 0...3000, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! }
        var buf = TextBuffer(bytes: model)
        var snapshots: [(TextBuffer, [UInt8])] = []
        for step in 0..<400 {
            let lo = Int.random(in: 0...model.count, using: &rng)
            let hi = min(model.count, lo + Int.random(in: 0...20, using: &rng))
            let ins: [UInt8] = Bool.random(using: &rng) ? (0..<Int.random(in: 0...12, using: &rng)).map { _ in alphabet.randomElement(using: &rng)! } : []
            model.replaceSubrange(lo..<hi, with: ins)
            buf.replace(lo..<hi, with: ins)
            if step % 50 == 0 { snapshots.append((buf, model)) }
        }
        #expect(buf.length == model.count, "round \(round)")
        #expect(buf.bytes(in: 0..<buf.length) == model)
        let lines = modelLines(model)
        #expect(buf.lineCount == lines.count)
        for _ in 0..<50 {
            let l = Int.random(in: 0..<lines.count, using: &rng)
            #expect(buf.lineRange(l) == lines[l])
            let off = Int.random(in: 0...model.count, using: &rng)
            let expectedLine = model[0..<off].filter { $0 == 10 }.count
            #expect(buf.line(at: off) == expectedLine)
            let r0 = Int.random(in: 0...model.count, using: &rng)
            let r1 = Int.random(in: r0...model.count, using: &rng)
            #expect(buf.bytes(in: r0..<r1) == Array(model[r0..<r1]))
        }
        // forEachLine matches model.
        var collected: [[UInt8]] = []
        buf.forEachLine(0..<buf.lineCount) { _, _, bytes in collected.append(bytes); return true }
        #expect(collected == lines.map { Array(model[$0]) })
        for (snap, m) in snapshots { #expect(snap.bytes(in: 0..<snap.length) == m) }
    }
}

@Test func largeBufferLineIndex() {
    var model = [UInt8]()
    for i in 0..<100_000 { model.append(contentsOf: Array("line \(i)\n".utf8)) }
    let b = TextBuffer(bytes: model)
    #expect(b.lineCount == 100_001)
    #expect(b.lineString(54321) == "line 54321")
    #expect(b.line(at: b.lineStart(77777) + 3) == 77777)
}

@Test func encodingDetectionAndSave() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-test-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let crlf = dir.appendingPathComponent("crlf.txt")
    try Data("a\r\nb\r\nc".utf8).write(to: crlf)
    let l1 = try TextBuffer.load(contentsOf: crlf)
    #expect(l1.lineEnding == .crlf)
    #expect(l1.buffer.string == "a\nb\nc")
    var buf = l1.buffer
    buf.insert("X", at: 0)
    try buf.write(to: crlf, encoding: l1.encoding, lineEnding: l1.lineEnding)
    #expect(try Data(contentsOf: crlf) == Data("Xa\r\nb\r\nc".utf8))

    let u16 = dir.appendingPathComponent("u16.txt")
    try (Data([0xFF, 0xFE]) + "héllo\n".data(using: .utf16LittleEndian)!).write(to: u16)
    let l2 = try TextBuffer.load(contentsOf: u16)
    #expect(l2.encoding == .utf16LE)
    #expect(l2.buffer.string == "héllo\n")

    let latin = dir.appendingPathComponent("latin.txt")
    try Data([0x63, 0x61, 0x66, 0xE9]).write(to: latin)
    let l3 = try TextBuffer.load(contentsOf: latin)
    #expect(l3.encoding == .windowsLatin1)
    #expect(l3.buffer.string == "café")

    // Memory-mapped mode.
    let big = dir.appendingPathComponent("big.txt")
    try Data(String(repeating: "0123456789\n", count: 1000).utf8).write(to: big)
    let l4 = try TextBuffer.load(contentsOf: big, options: LoadOptions(mapThreshold: 100))
    #expect(l4.isMapped)
    #expect(l4.buffer.lineCount == 1001)
    var b4 = l4.buffer
    b4.insert("HEAD\n", at: 0)
    try b4.write(to: big, encoding: .utf8, lineEnding: .lf, rawLineEndings: true)
    let reread = try TextBuffer.load(contentsOf: big)
    #expect(reread.buffer.lineString(0) == "HEAD")
    #expect(reread.buffer.lineCount == 1002)
    // Old snapshot still readable after the file was replaced.
    #expect(l4.buffer.lineString(999) == "0123456789")
}
