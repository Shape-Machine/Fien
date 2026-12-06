import Testing
import FienBuffer
@testable import FienEditor

/// Deterministic PRNG so failures are reproducible.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor @Suite struct DisplayMapTests {
    static func sampleText(lines: Int, rng: inout SplitMix) -> String {
        let words = ["let", "x", "=", "foo(bar,", "baz)", "\t", "alpha", "beta-gamma", "δέλτα", "漢字", "a/b;c", "{", "}"]
        var out: [String] = []
        for _ in 0..<lines {
            let indent = String(repeating: " ", count: Int.random(in: 0...3, using: &rng) * 2)
            let n = Int.random(in: 0...14, using: &rng)
            out.append(indent + (0..<n).map { _ in words.randomElement(using: &rng)! }.joined(separator: " "))
        }
        return out.joined(separator: "\n")
    }

    /// Asserts `map` is equivalent to a DisplayMap freshly built from `buffer` with the same folds.
    func expectMatchesFresh(_ map: DisplayMap, _ buffer: TextBuffer, wrap: Int?) -> Bool {
        let fresh = DisplayMap(tabSize: 4)
        fresh.configure(buffer: buffer, wrapWidth: wrap, tabSize: 4)
        for f in map.folds { fresh.fold(f) }
        guard fresh.folds == map.folds else { return false }  // unusual overlaps; not comparable
        #expect(map.rowCount == fresh.rowCount)
        for line in 0..<buffer.lineCount {
            #expect(map.isHidden(line) == fresh.isHidden(line), "isHidden \(line)")
            #expect(map.row(forLine: line) == fresh.row(forLine: line), "row(forLine: \(line))")
            #expect(map.rows(inLine: line) == fresh.rows(inLine: line), "rows(inLine: \(line))")
        }
        for row in 0..<fresh.rowCount {
            let a = map.location(ofRow: row), b = fresh.location(ofRow: row)
            #expect(a.line == b.line && a.subrow == b.subrow, "location(ofRow: \(row))")
        }
        return true
    }

    @Test func incrementalEditsMatchFreshRebuild() {
        var rng = SplitMix(state: 42)
        let e = Editor(buffer: TextBuffer(DisplayMapTests.sampleText(lines: 120, rng: &rng)))
        let wrap = 24
        e.display.configure(buffer: e.buffer, wrapWidth: wrap, tabSize: 4)
        var compared = 0
        for step in 0..<300 {
            // Occasionally fold something.
            if step % 7 == 0, e.buffer.lineCount > 4 {
                let h = Int.random(in: 0..<(e.buffer.lineCount - 2), using: &rng)
                let end = min(e.buffer.lineCount - 1, h + Int.random(in: 1...8, using: &rng))
                e.display.fold(Fold(header: h, end: end))
            }
            if step % 31 == 0 { e.display.unfoldAll() }
            let len = e.buffer.length
            let lo = Int.random(in: 0...len, using: &rng)
            let hi = min(len, lo + Int.random(in: 0...6, using: &rng))
            let inserts = ["x", "\n", "", "  long words that will wrap around the limit ", "\n\n", "漢", "\t"]
            let text = inserts.randomElement(using: &rng)!
            // Keep UTF-8 boundaries valid: snap to ASCII positions.
            let bytes = e.buffer.bytes(in: 0..<len)
            var a = lo, b = hi
            while a > 0 && a < len && bytes[a] & 0xC0 == 0x80 { a -= 1 }
            while b < len && bytes[b] & 0xC0 == 0x80 { b += 1 }
            e.transact([TextEdit(range: a..<max(a, b), string: text)])
            if expectMatchesFresh(e.display, e.buffer, wrap: wrap) { compared += 1 }
        }
        #expect(compared > 200)
    }

    @Test func isHiddenAndVisibleLineWithManyFolds() {
        let lines = 5000
        let text = (0..<lines).map { "line \($0)" }.joined(separator: "\n")
        let buf = TextBuffer(text)
        let map = DisplayMap(tabSize: 4)
        map.configure(buffer: buf, wrapWidth: nil, tabSize: 4)
        var rng = SplitMix(state: 7)
        for _ in 0..<800 {
            let h = Int.random(in: 0..<(lines - 2), using: &rng)
            map.fold(Fold(header: h, end: min(lines - 1, h + Int.random(in: 1...12, using: &rng))))
        }
        #expect(map.folds.count > 100)
        // Naive reference implementations (the original linear scans).
        func naiveHidden(_ line: Int) -> Bool {
            for f in map.folds {
                if f.header >= line { return false }
                if line <= f.end { return true }
            }
            return false
        }
        func naiveVisible(_ line: Int) -> Int {
            for f in map.folds {
                if f.header >= line { break }
                if line <= f.end { return f.header }
            }
            return line
        }
        for line in 0..<lines {
            #expect(map.isHidden(line) == naiveHidden(line))
            #expect(map.visibleLine(for: line) == naiveVisible(line))
        }
        // Same answers with wrapping on (Fenwick path).
        map.configure(buffer: buf, wrapWidth: 40, tabSize: 4)
        #expect(expectMatchesFresh(map, buf, wrap: 40))
    }

    @Test func editKeepsWrapCacheForOtherLines() {
        var rng = SplitMix(state: 3)
        let e = Editor(buffer: TextBuffer(DisplayMapTests.sampleText(lines: 200, rng: &rng)))
        e.display.configure(buffer: e.buffer, wrapWidth: 20, tabSize: 4)
        func touchAll() {
            for l in 0..<e.buffer.lineCount { _ = e.display.breaks(forLine: l, bytes: e.buffer.lineBytes(l)) }
        }
        touchAll()
        // Type on line 10: only that line's breaks should be recomputed.
        var before = e.display.wrapComputeCount
        e.transact([TextEdit(range: e.buffer.lineStart(10)..<e.buffer.lineStart(10), string: "q")])
        touchAll()
        #expect(e.display.wrapComputeCount - before <= 1)
        // Insert a line: shifted lines keep their (content-addressed) breaks.
        before = e.display.wrapComputeCount
        e.transact([TextEdit(range: 0..<0, string: "a brand new first line here\n")])
        touchAll()
        #expect(e.display.wrapComputeCount - before <= 2)
        #expect(expectMatchesFresh(e.display, e.buffer, wrap: 20))
    }
}
