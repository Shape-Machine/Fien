import Foundation
import Testing
import FienBuffer
@testable import FienEditor

/// Regressions: sort lines, bracket wrapping, batched undo, per-edit fold/wrap invalidation,
/// indenting large selections, and edit ordering for edits sharing an offset.
@MainActor @Suite struct EditCorrectnessTests {
    // MARK: Sort lines

    @Test func sortWithSelectionsSharingALine() {
        // Two selections both touch line 1 ("cxx"): their line ranges merge into one.
        let e = make("[d\nc]x[x\nb\na]")
        e.sortLines()
        #expect(e.buffer.string == "a\nb\ncxx\nd")
        e.undo()
        #expect(e.buffer.string == "d\ncxx\nb\na")
    }

    @Test func sortWholeFileKeepsTrailingNewline() {
        let e = make("|b\nc\na\n")
        e.sortLines()
        #expect(e.buffer.string == "a\nb\nc\n")
        let r = make("|b\nc\na\n")
        r.sortLines(reverse: true)
        #expect(r.buffer.string == "c\nb\na\n")
    }

    @Test func sortRawCRLFLinesKeepsBreaks() {
        let e = make("[b\r\nc\r\na]\r\nz")
        e.sortLines()
        #expect(e.buffer.string == "a\r\nb\r\nc\r\nz")
    }

    // MARK: Bracket wrap

    @Test func wrapTouchingSelectionsIndependently() {
        let e = make("[abc][de]")
        e.insertText("(")
        #expect(render(e) == "([abc])([de])")
        e.undo()
        #expect(e.buffer.string == "abcde")
        e.redo()
        #expect(e.buffer.string == "(abc)(de)")
    }

    @Test func wrapReversedSelectionsKeepDirection() {
        var e = make("x abc y")
        e.setSelections(SelectionSet([Selection(anchor: 5, head: 2)]))
        e.insertText("[")
        #expect(e.buffer.string == "x [abc] y")
        #expect(e.selections.primary == Selection(anchor: 6, head: 3))
        e = make("[ab]c[de]")
        e.insertText("\"")
        #expect(e.buffer.string == "\"ab\"c\"de\"")
    }

    // MARK: Edits sharing an offset

    /// Random batches (including several insertions at one offset and an insertion next to a
    /// replacement) give the same text as a reference, and undo/redo round-trip exactly.
    @Test func randomBatchesRoundTripThroughUndo() {
        var rng = SplitMix(state: 7)
        for _ in 0..<300 {
            let original = String((0..<Int.random(in: 0...24, using: &rng)).map { _ in "ab\nc".randomElement(using: &rng)! })
            let e = Editor(buffer: TextBuffer(original))
            let bytes = Array(original.utf8)
            var cuts = (0..<Int.random(in: 1...8, using: &rng)).map { _ in Int.random(in: 0...bytes.count, using: &rng) }
            cuts.sort()
            var edits: [TextEdit] = []
            var i = 0
            while i < cuts.count {
                let lo = cuts[i]
                let hi = (i + 1 < cuts.count && Bool.random(using: &rng)) ? cuts[i + 1] : lo
                if hi > lo { i += 1 }
                let text = ["", "X", "YZ", "\n", "Q\nR"].randomElement(using: &rng)!
                edits.append(TextEdit(range: lo..<hi, string: text))
                i += 1
            }
            edits.shuffle(using: &rng)
            // Reference: ascending (lo, hi, given order); insertions at a replacement's start precede it.
            let order = edits.indices.sorted { a, b in
                let ra = edits[a].range, rb = edits[b].range
                if ra.lowerBound != rb.lowerBound { return ra.lowerBound < rb.lowerBound }
                if ra.upperBound != rb.upperBound { return ra.upperBound < rb.upperBound }
                return a < b
            }
            var expected: [UInt8] = []
            var cursor = 0
            for k in order {
                let ed = edits[k]
                expected += bytes[cursor..<ed.range.lowerBound]
                expected += ed.text
                cursor = ed.range.upperBound
            }
            expected += bytes[cursor...]
            e.transact(edits)
            #expect(e.buffer.bytes(in: 0..<e.buffer.length) == expected, "\(original.debugDescription) \(edits)")
            e.undo()
            #expect(e.buffer.string == original)
            e.redo()
            #expect(e.buffer.bytes(in: 0..<e.buffer.length) == expected)
        }
    }

    @Test func offsetMapperMatchesEditorMap() {
        var rng = SplitMix(state: 11)
        for _ in 0..<300 {
            let len = Int.random(in: 0...30, using: &rng)
            var cuts = (0..<Int.random(in: 0...8, using: &rng)).map { _ in Int.random(in: 0...len, using: &rng) }
            cuts.sort()
            var edits: [TextEdit] = []
            var i = 0
            while i < cuts.count {
                let lo = cuts[i]
                let hi = (i + 1 < cuts.count && Bool.random(using: &rng)) ? cuts[i + 1] : lo
                if hi > lo { i += 1 }
                edits.append(TextEdit(range: lo..<hi, string: String(repeating: "x", count: Int.random(in: 0...3, using: &rng))))
                i += 1
            }
            edits.shuffle(using: &rng)
            let m = OffsetMapper(edits)
            for o in 0...len {
                for stick in [true, false] {
                    #expect(m.map(o, stickToEnd: stick) == Editor.map(o, through: edits, stickToEnd: stick), "\(o) \(stick) \(edits)")
                }
            }
        }
    }

    // MARK: Undo batching

    @Test func undoAppliesEachBatchAsOneChange() {
        let e = make("a|\nb|\nc|")
        e.insertText("X")
        var notifications: [EditorChange] = []
        e.observeChanges { notifications.append($0) }
        e.undo()
        #expect(e.buffer.string == "a\nb\nc")
        #expect(render(e) == "a|\nb|\nc|")
        #expect(notifications.count == 1)
        #expect(notifications.first?.changes.count == 3)
        #expect(notifications.first?.isUndoRedo == true)
        notifications.removeAll()
        e.redo()
        #expect(render(e) == "aX|\nbX|\ncX|")
        #expect(notifications.count == 1)
    }

    @Test func undoMultiCursorDeleteAndIndent() {
        let e = make("ab|c\nde|f\ngh|i")
        e.deleteBackward()
        #expect(e.buffer.string == "ac\ndf\ngi")
        e.undo()
        #expect(render(e) == "ab|c\nde|f\ngh|i")
        let i = make("[a\nb\nc]")
        i.indentLines()
        #expect(i.buffer.string == "    a\n    b\n    c")
        i.undo()
        #expect(render(i) == "[a\nb\nc]")
    }

    // MARK: Indent

    @Test func indentLargeSelectionIsLinear() {
        let n = 40_000
        let text = (0..<n).map { "line \($0)" }.joined(separator: "\n")
        let e = Editor(buffer: TextBuffer(text))
        e.selectAll()
        let start = Date()
        e.indentLines()
        let elapsed = Date().timeIntervalSince(start)
        #expect(e.buffer.lineString(0) == "    line 0")
        #expect(e.buffer.lineString(n - 1) == "    line \(n - 1)")
        #expect(e.selections.primary.upper == e.buffer.length)
        // Was ~30 s here (O(n²) line collection plus a degenerate piece treap); ~1.5 s in debug now.
        #expect(elapsed < 5, "indent took \(elapsed)s")
        e.undo()
        #expect(e.buffer.string == text)
    }

    // MARK: Per-edit fold / wrap invalidation

    @Test func distantCaretsKeepFoldsBetweenThem() {
        let lines = (0..<100).map { "line \($0)" }
        let e = Editor(buffer: TextBuffer(lines.joined(separator: "\n")))
        e.display.fold(Fold(header: 40, end: 50))
        e.setSelections(SelectionSet([Selection(caret: e.buffer.lineStart(1)), Selection(caret: e.buffer.lineEnd(99))]))
        e.insertText("x")
        #expect(e.display.folds == [Fold(header: 40, end: 50)])
        // Line-count changes above and below shift the fold correctly.
        e.setSelections(SelectionSet([Selection(caret: e.buffer.lineStart(1)), Selection(caret: e.buffer.lineEnd(99))]))
        e.transact(e.selections.all.map { TextEdit(range: $0.range, string: "\n\n") })
        #expect(e.display.folds == [Fold(header: 42, end: 52)])
        #expect(e.display.rowCount == e.buffer.lineCount - 10)
        // An edit inside the fold body keeps the fold and extends it.
        e.transact([TextEdit(range: e.buffer.lineStart(43)..<e.buffer.lineStart(43), string: "\n")])
        #expect(e.display.folds == [Fold(header: 42, end: 53)])
    }

    /// Random multi-edit batches (several per line, newlines, deletions across lines) keep the
    /// display map equivalent to a fresh layout of the same text and folds.
    @Test func multiEditBatchesMatchFreshLayout() {
        var rng = SplitMix(state: 99)
        let e = Editor(buffer: TextBuffer(DisplayMapTests.sampleText(lines: 80, rng: &rng)))
        e.display.configure(buffer: e.buffer, wrapWidth: 20, tabSize: 4)
        var compared = 0
        for step in 0..<150 {
            if step % 5 == 0, e.buffer.lineCount > 4 {
                let h = Int.random(in: 0..<(e.buffer.lineCount - 2), using: &rng)
                e.display.fold(Fold(header: h, end: min(e.buffer.lineCount - 1, h + Int.random(in: 1...6, using: &rng))))
            }
            if step % 37 == 0 { e.display.unfoldAll() }
            let bytes = e.buffer.bytes(in: 0..<e.buffer.length)
            // ASCII-boundary offsets only.
            var cuts = (0..<Int.random(in: 1...8, using: &rng)).map { _ in Int.random(in: 0...bytes.count, using: &rng) }
                .map { o -> Int in var o = o; while o > 0 && o < bytes.count && bytes[o] & 0xC0 == 0x80 { o -= 1 }; return o }
            cuts.sort()
            var edits: [TextEdit] = []
            var i = 0
            while i < cuts.count {
                let lo = cuts[i]
                let hi = (i + 1 < cuts.count && Bool.random(using: &rng)) ? cuts[i + 1] : lo
                if hi > lo { i += 1 }
                edits.append(TextEdit(range: lo..<hi, string: ["x", "\n", "", "a long run of words to wrap", "\n\n"].randomElement(using: &rng)!))
                i += 1
            }
            e.transact(edits)
            if DisplayMapTests().expectMatchesFresh(e.display, e.buffer, wrap: 20) { compared += 1 }
        }
        #expect(compared > 50)
    }

    @Test func distantCaretsOnlyRewrapEditedLines() {
        let lines = (0..<400).map { "line number \($0) with some words" }
        let e = Editor(buffer: TextBuffer(lines.joined(separator: "\n")))
        e.display.configure(buffer: e.buffer, wrapWidth: 16, tabSize: 4)
        e.display.fold(Fold(header: 100, end: 120))
        e.setSelections(SelectionSet([Selection(caret: 0), Selection(caret: e.buffer.length)]))
        let before = e.display.wrapComputeCount
        e.insertText("y")
        #expect(e.display.wrapComputeCount - before <= 4, "re-wrapped \(e.display.wrapComputeCount - before) lines")
        #expect(e.display.folds == [Fold(header: 100, end: 120)])
        // Still equivalent to a fresh layout.
        let fresh = DisplayMap(tabSize: 4)
        fresh.configure(buffer: e.buffer, wrapWidth: 16, tabSize: 4)
        fresh.fold(Fold(header: 100, end: 120))
        #expect(fresh.rowCount == e.display.rowCount)
        for l in stride(from: 0, to: e.buffer.lineCount, by: 7) {
            #expect(fresh.row(forLine: l) == e.display.row(forLine: l))
        }
        // Newlines at both ends (line counts change): still consistent.
        e.transact(e.selections.all.map { TextEdit(range: $0.range, string: "\n") })
        let fresh2 = DisplayMap(tabSize: 4)
        fresh2.configure(buffer: e.buffer, wrapWidth: 16, tabSize: 4)
        fresh2.fold(Fold(header: 101, end: 121))
        #expect(e.display.folds == [Fold(header: 101, end: 121)])
        #expect(fresh2.rowCount == e.display.rowCount)
        for l in stride(from: 0, to: e.buffer.lineCount, by: 5) {
            #expect(fresh2.row(forLine: l) == e.display.row(forLine: l))
        }
    }
}
