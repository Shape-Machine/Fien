import AppKit
import Testing
import FienBuffer
import FienEditor
import FienSyntax
import FienTheme
@testable import FienEditorView

@MainActor
func makeView(lines: Int = 40, wrap: Bool = false) -> EditorView {
    let text = (0..<lines).map { "    let value\($0) = compute(\($0), \"string\") // comment" }.joined(separator: "\n")
    let editor = Editor(buffer: TextBuffer(text))
    let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")],
                      rules: [ThemeRule(scope: "keyword", foreground: ThemeColor(hex: "#ff0000"), fontStyle: "bold")])
    var style = EditorStyle()
    style.wordWrap = wrap
    style.cursorBlink = false
    let view = EditorView(editor: editor, theme: theme, style: style)
    view.setFrameSize(NSSize(width: 800, height: CGFloat(lines + 4) * view.lineHeight))
    return view
}

@MainActor
func makeHighlightedView(lines: Int = 40) throws -> EditorView {
    let v = makeView(lines: lines)
    let h = try #require(SyntaxHighlighter(grammarName: "swift", buffer: v.editor.buffer))
    v.highlighter = h
    // Like Document: keep the highlighter in sync from the change observer (runs before selection observers).
    v.editor.observeChanges { [weak h] change in h?.reset(buffer: change.newBuffer) }
    #expect(!v.spansForVisible(0..<v.editor.buffer.length).isEmpty)
    return v
}

@MainActor
func typeText(_ v: EditorView, _ text: String, at offset: Int) {
    v.editor.setSelection(Selection(caret: offset))
    v.editor.insertText(text)
}

@MainActor @Suite struct RowLayoutCacheTests {
    @Test func typingOnFirstLineReusesLaterHighlightedRows() throws {
        let v = try makeHighlightedView()
        _ = v.collectVisibleRows()
        let built = v.layoutCache.buildCount
        typeText(v, "x", at: 2)   // shifts every later span by one byte
        let rows = v.collectVisibleRows()
        #expect(rows.count >= 40)
        #expect(v.layoutCache.buildCount - built == 1)
    }

    @Test func insertingLineAboveDoesNotRebuildHighlightedRows() throws {
        let v = try makeHighlightedView()
        _ = v.collectVisibleRows()
        let built = v.layoutCache.buildCount
        typeText(v, "\n", at: 0)
        _ = v.collectVisibleRows()
        #expect(v.layoutCache.buildCount - built <= 1)
    }

    @Test func drawCaretDrawCycleBuildsCaretLineOnce() throws {
        let v = try makeHighlightedView()
        let offset = v.editor.buffer.lineStart(7) + 6
        _ = v.collectVisibleRows()
        let built = v.layoutCache.buildCount
        for _ in 0..<4 {   // frames: caret blink lookup + redraw
            _ = v.rowAndX(forOffset: offset)
            _ = v.collectVisibleRows()
        }
        #expect(v.layoutCache.buildCount == built)
    }

    @Test func typingOnFirstLineReusesLaterRows() {
        let v = makeView()
        let rows = v.collectVisibleRows()
        #expect(rows.count >= 40)
        let built = v.layoutCache.buildCount
        v.editor.setSelection(Selection(caret: 2))
        v.editor.insertText("x")
        _ = v.collectVisibleRows()
        #expect(v.layoutCache.buildCount - built == 1)
    }

    @Test func insertingLineAboveDoesNotRebuildRowsBelow() {
        let v = makeView()
        _ = v.collectVisibleRows()
        let built = v.layoutCache.buildCount
        v.editor.setSelection(Selection(caret: 0))
        v.editor.insertText("\n")
        _ = v.collectVisibleRows()
        // Only the new (empty) first line needs a layout.
        #expect(v.layoutCache.buildCount - built <= 1)
    }

    @Test func spansShiftedByEditElsewhereHit() {
        let v = makeView()
        let line = 5
        let bytes = v.editor.buffer.lineBytes(line)
        let br = DisplayMap.WrapBreaks(starts: [0], indent: 0)
        let start = v.editor.buffer.lineStart(line)
        let spans = [HighlightSpan(range: (start + 4)..<(start + 7), capture: "keyword"),
                     HighlightSpan(range: (start + 30)..<(start + 38), capture: "string")]
        let a = v.rowLayout(subrow: 0, bytes: bytes, breaks: br, lineStart: start, spans: spans)
        let built = v.layoutCache.buildCount
        // Same line content, everything shifted by 1 byte (a char typed on an earlier line).
        let shifted = spans.map { HighlightSpan(range: ($0.range.lowerBound + 1)..<($0.range.upperBound + 1), capture: $0.capture) }
        let b = v.rowLayout(subrow: 0, bytes: bytes, breaks: br, lineStart: start + 1, spans: shifted)
        #expect(a === b)
        #expect(v.layoutCache.buildCount == built)
        // Different relative spans do rebuild.
        _ = v.rowLayout(subrow: 0, bytes: bytes, breaks: br, lineStart: start, spans: [spans[0]])
        #expect(v.layoutCache.buildCount == built + 1)
    }

    @Test func caretLookupReusesDrawnLayout() {
        let v = makeView()
        let rows = v.collectVisibleRows()
        let built = v.layoutCache.buildCount
        let offset = v.editor.buffer.lineStart(3) + 6
        for _ in 0..<5 { _ = v.rowAndX(forOffset: offset) }   // e.g. caret blinks
        _ = v.collectVisibleRows()
        #expect(v.layoutCache.buildCount == built)
        // Geometry comes from the drawn layout.
        let (row, x) = v.rowAndX(forOffset: offset)
        #expect(row == 3)
        #expect(x == rows[3].layout.x(forByte: 6))
    }

    @Test func caretLookupThenDrawBuildsOnce() {
        let v = makeView()
        let offset = v.editor.buffer.lineStart(7) + 3
        _ = v.rowAndX(forOffset: offset)
        _ = v.rowAndX(forOffset: offset)
        let built = v.layoutCache.buildCount
        #expect(built == 1)
        let rows = v.collectVisibleRows()
        // Line 7 (no highlighter → no spans) is reused; the others are new.
        #expect(v.layoutCache.buildCount - built == rows.count - 1)
    }

    @Test func spannedLayoutUsedForGeometryWhenPresent() {
        let v = makeView()
        let line = 2
        let bytes = v.editor.buffer.lineBytes(line)
        let start = v.editor.buffer.lineStart(line)
        let br = DisplayMap.WrapBreaks(starts: [0], indent: 0)
        let drawn = v.rowLayout(subrow: 0, bytes: bytes, breaks: br, lineStart: start,
                                spans: [HighlightSpan(range: (start + 4)..<(start + 7), capture: "keyword")])
        let geo = v.geometryLayout(subrow: 0, bytes: bytes, breaks: br, lineStart: start)
        #expect(drawn === geo)
    }

    @Test func wrappedRowsSurviveEdits() {
        let v = makeView(lines: 30, wrap: true)
        v.setFrameSize(NSSize(width: 300, height: 2000))
        let rows = v.collectVisibleRows()
        #expect(rows.contains { $0.subrow > 0 })
        let built = v.layoutCache.buildCount
        v.editor.setSelection(Selection(caret: 0))
        v.editor.insertText("\n")
        _ = v.collectVisibleRows()
        #expect(v.layoutCache.buildCount - built <= 1)
    }

    @Test func cacheIsBounded() {
        let v = makeView(lines: 1)
        let br = DisplayMap.WrapBreaks(starts: [0], indent: 0)
        for i in 0..<(RowLayoutCache.generationCapacity * 3) {
            _ = v.rowLayout(subrow: 0, bytes: Array("row \(i)".utf8), breaks: br, lineStart: 0, spans: [])
        }
        #expect(v.layoutCache.count <= RowLayoutCache.generationCapacity * 2)
    }
}

@MainActor @Suite struct DrawCacheTests {
    @Test func rowIndicesIntersectingRect() {
        // 10 rows, 20pt each, starting at y = 6.
        #expect(EditorView.rowIndices(intersecting: 0, 1000, count: 10, firstTop: 6, lineHeight: 20) == 0..<10)
        #expect(EditorView.rowIndices(intersecting: 26, 46, count: 10, firstTop: 6, lineHeight: 20) == 1..<2)
        #expect(EditorView.rowIndices(intersecting: 30, 50, count: 10, firstTop: 6, lineHeight: 20) == 1..<3)
        #expect(EditorView.rowIndices(intersecting: 500, 600, count: 10, firstTop: 6, lineHeight: 20) == 0..<0)
        #expect(EditorView.rowIndices(intersecting: -50, 7, count: 10, firstTop: 6, lineHeight: 20) == 0..<1)
        #expect(EditorView.rowIndices(intersecting: 10, 10, count: 10, firstTop: 6, lineHeight: 20) == 0..<0)
        #expect(EditorView.rowIndices(intersecting: 0, 100, count: 0, firstTop: 6, lineHeight: 20) == 0..<0)
    }

    @Test func visibleRowsReusedUntilTextOrViewportChanges() {
        let v = makeView()
        let a = v.cachedVisibleRows()
        v.editor.setSelection(Selection(caret: 10))   // selection change / blink / hover: same rows
        let b = v.cachedVisibleRows()
        #expect(a.count == b.count && zip(a, b).allSatisfy { $0.layout === $1.layout && $0.top == $1.top })
        #expect(v.visibleRowsCacheKey == v.visibleRowsKey)
        v.editor.insertText("y")
        #expect(v.visibleRowsCacheKey != v.visibleRowsKey)
        let c = v.cachedVisibleRows()
        #expect(c[0].layout !== a[0].layout)
        #expect(c[1].layout === a[1].layout)
    }

    @Test func gutterNumbersCached() {
        let v = makeView()
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let a = v.gutterNumberLine(12, active: false, font: font)
        let b = v.gutterNumberLine(12, active: false, font: font)
        #expect(a.line === b.line)
        #expect(v.gutterNumberLine(12, active: true, font: font).line !== a.line)
    }

    @Test func drawRunsWithPartialDirtyRect() throws {
        let v = makeView()
        let rep = try #require(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: NSRect(x: 0, y: 40, width: 800, height: 30), to: rep)
        v.cacheDisplay(in: v.bounds, to: rep)
        #expect(v.visibleRowsCacheKey == v.visibleRowsKey)
    }
}

@MainActor @Suite struct RowIndicesEdgeCases {
    @Test func hugeAndInfiniteRects() {
        #expect(EditorView.rowIndices(intersecting: -.greatestFiniteMagnitude, .greatestFiniteMagnitude, count: 10, firstTop: 6, lineHeight: 20) == 0..<10)
        #expect(EditorView.rowIndices(intersecting: -.infinity, .infinity, count: 10, firstTop: 6, lineHeight: 20) == 0..<10)
        #expect(EditorView.rowIndices(intersecting: .nan, 10, count: 10, firstTop: 6, lineHeight: 20) == 0..<0)
    }
}
