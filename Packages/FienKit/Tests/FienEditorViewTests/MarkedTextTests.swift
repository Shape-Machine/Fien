import AppKit
import Testing
import FienBuffer
import FienEditor
import FienTheme
@testable import FienEditorView

@MainActor @Suite struct MarkedTextTests {
    func view(_ text: String) -> (EditorView, Editor) {
        let editor = Editor(buffer: TextBuffer(text))
        let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")], rules: [])
        var style = EditorStyle()
        style.cursorBlink = false
        let v = EditorView(editor: editor, theme: theme, style: style)
        v.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        return (v, editor)
    }

    @Test func undoDuringCompositionEndsIt() {
        let (v, e) = view("foo(bar)")
        e.setSelections(SelectionSet(caret: 4))
        v.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        v.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(v.hasMarkedText())
        e.undo()
        #expect(!v.hasMarkedText())
        // The next composition starts fresh at the caret instead of overwriting "ba".
        v.setMarkedText("nih", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(e.buffer.string.contains("bar)"))
    }

    @Test func otherEditsEndTheComposition() {
        let (v, e) = view("hello")
        e.setSelections(SelectionSet(caret: 5))
        v.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        e.transact([TextEdit(range: 0..<0, string: "// ")], kind: .other)   // e.g. an edit from the other pane
        #expect(!v.hasMarkedText())
    }
}

/// IME coordinates on very long lines: the UTF-16 window is anchored on the caret, so press-and-hold
/// accent replacement (`insertText` with a replacement range ending at the caret) hits the right
/// character even far past the old 256 KiB cap from the line start.
@MainActor @Suite struct LongLineInputTests {
    func view(_ text: String) -> (EditorView, Editor) {
        let editor = Editor(buffer: TextBuffer(text))
        let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")], rules: [])
        var style = EditorStyle()
        style.cursorBlink = false
        let v = EditorView(editor: editor, theme: theme, style: style)
        v.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        return (v, editor)
    }

    static let none = NSRange(location: NSNotFound, length: 0)

    @Test func accentReplacementFarIntoALongLine() {
        // 600 KB line with a multi-byte character mixed in before the caret.
        let prefix = String(repeating: "a", count: 450_000) + "ü" + String(repeating: "b", count: 49_999) + "e"
        let (v, e) = view(prefix + String(repeating: "c", count: 100_000) + "\nnext")
        let caret = prefix.utf8.count
        e.setSelections(SelectionSet(caret: caret))
        let sel = v.selectedRange()
        #expect(sel.length == 0)
        #expect(sel.location > 0 && sel.location <= EditorView.inputWindowRadius)
        // Press-and-hold "e" → "é": replace the character before the caret.
        v.insertText("é", replacementRange: NSRange(location: sel.location - 1, length: 1))
        let s = e.buffer.string
        let u = Array(s.utf8)
        #expect(String(decoding: u[(caret - 1)..<(caret + 1)], as: UTF8.self) == "é")
        #expect(String(decoding: u[(caret - 2)..<(caret - 1)], as: UTF8.self) == "b")
        #expect(s.hasSuffix(String(repeating: "c", count: 100_000) + "\nnext"))
        #expect(e.selections.primary.head == caret + 1)
    }

    @Test func rangesAgreeAcrossQueries() {
        let line = String(repeating: "x", count: 400_000)
        let (v, e) = view(line)
        e.setSelections(SelectionSet(caret: 300_000))
        v.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: Self.none)
        let marked = v.markedRange()
        let sel = v.selectedRange()
        #expect(marked.length == 2)
        #expect(sel.location == marked.location + 2)
        #expect(v.attributedSubstring(forProposedRange: marked, actualRange: nil)?.string == "ni")
        v.insertText("你", replacementRange: Self.none)
        #expect(Array(e.buffer.string.utf8)[300_000..<300_003] == Array("你".utf8)[...])
    }

    @Test func replacementOutsideTheWindowIsIgnored() {
        let (v, e) = view(String(repeating: "a", count: 500_000))
        e.setSelections(SelectionSet(caret: 400_000))
        // Far past the window's end: inserted at the caret instead of clamping onto other text.
        v.insertText("Z", replacementRange: NSRange(location: 10_000_000, length: 1))
        let u = Array(e.buffer.string.utf8)
        #expect(u.count == 500_001)
        #expect(u[400_000] == UInt8(ascii: "Z"))
    }

    @Test func shortLinesStillStartAtTheLineStart() {
        let (v, e) = view("first\nhello world")
        e.setSelections(SelectionSet(caret: 6 + 5))
        #expect(v.selectedRange() == NSRange(location: 5, length: 0))
        v.insertText("O", replacementRange: NSRange(location: 4, length: 1))
        #expect(e.buffer.string == "first\nhellO world")
    }
}
