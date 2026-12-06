import AppKit
import Testing
import FienBuffer
import FienEditor
import FienTheme
@testable import FienEditorView

@MainActor @Suite struct FoldPlaceholderClickTests {
    func foldedView() -> (EditorView, NSWindow) {
        let editor = Editor(buffer: TextBuffer("struct A {\n    func f() {\n        x()\n    }\n}\nlet y = 1\n"))
        let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")], rules: [])
        var style = EditorStyle()
        style.cursorBlink = false
        let v = EditorView(editor: editor, theme: theme, style: style)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        v.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        w.contentView = v
        editor.toggleFold(line: 1)   // fold f()
        #expect(editor.display.folds == [Fold(header: 1, end: 3)])
        return (v, w)
    }

    func placeholderRect(_ v: EditorView) throws -> NSRect {
        let row = try #require(v.cachedVisibleRows().first { $0.line == 1 })
        return try #require(v.foldPlaceholder(for: row, textX: v.textOriginX - v.scrollX)).rect
    }

    func click(_ v: EditorView, _ w: NSWindow, at p: NSPoint, flags: NSEvent.ModifierFlags = []) throws {
        let e = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: v.convert(p, to: nil), modifierFlags: flags,
                                                timestamp: 0, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        v.mouseDown(with: e)
    }

    @Test func hitTestFindsThePlaceholderOnly() throws {
        let (v, _) = foldedView()
        let r = try placeholderRect(v)
        #expect(v.foldPlaceholder(at: NSPoint(x: r.midX, y: r.midY)) == Fold(header: 1, end: 3))
        #expect(v.foldPlaceholder(at: NSPoint(x: r.minX - 40, y: r.midY)) == nil)   // the header text itself
        #expect(v.foldPlaceholder(at: NSPoint(x: r.midX, y: r.midY + v.lineHeight * 2)) == nil)
    }

    @Test func clickingThePlaceholderUnfoldsAndPutsTheCaretAtTheHeaderEnd() throws {
        let (v, w) = foldedView()
        let r = try placeholderRect(v)
        try click(v, w, at: NSPoint(x: r.midX, y: r.midY))
        #expect(v.editor.display.folds.isEmpty)
        #expect(v.editor.selections.primary == Selection(caret: v.editor.buffer.lineRange(1).upperBound))
    }

    @Test func clickingTheHeaderTextDoesNotUnfold() throws {
        let (v, w) = foldedView()
        let r = try placeholderRect(v)
        try click(v, w, at: NSPoint(x: r.minX - 40, y: r.midY))
        #expect(v.editor.display.folds == [Fold(header: 1, end: 3)])
    }
}
