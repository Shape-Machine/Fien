import AppKit
import Testing
import FienBuffer
import FienEditor
import FienSyntax
import FienTheme
@testable import FienEditorView

/// Split panes: several EditorViews on one shared Editor.
@MainActor @Suite struct SplitPaneTests {
    static let theme = Theme(name: "Test", isDark: true, colors: [.background: ThemeColor(hex: "#101010"), .foreground: ThemeColor(hex: "#e0e0e0")], rules: [])

    func view(_ editor: Editor, width: CGFloat, wrap: Bool = true) -> EditorView {
        var style = EditorStyle()
        style.cursorBlink = false
        style.wordWrap = wrap
        let v = EditorView(editor: editor, theme: Self.theme, style: style)
        v.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        return v
    }

    static let longText = (0..<40).map { i in "line \(i) " + String(repeating: "word ", count: 60) }.joined(separator: "\n")

    @Test func wrapWidthIsPerView() {
        let editor = Editor(buffer: TextBuffer(Self.longText))
        let wide = view(editor, width: 1400)
        let narrow = view(editor, width: 400)
        #expect(wide.display.wrapWidth != nil && narrow.display.wrapWidth != nil)
        #expect(wide.display.wrapWidth! > narrow.display.wrapWidth!)
        #expect(narrow.display.rowCount > wide.display.rowCount)
        // Resizing one pane doesn't re-wrap the other.
        let wideRows = wide.display.rowCount
        narrow.setFrameSize(NSSize(width: 300, height: 300))
        #expect(wide.display.rowCount == wideRows)
    }

    @Test func editsKeepEachPaneDisplayInSync() {
        let editor = Editor(buffer: TextBuffer(Self.longText))
        let a = view(editor, width: 1400)
        let b = view(editor, width: 400)
        editor.setSelections(SelectionSet(caret: 0))
        editor.transact([TextEdit(range: 0..<0, string: String(repeating: "x ", count: 400) + "\nnew line\n")])
        for v in [a, b] {
            let fresh = DisplayMap(tabSize: editor.config.tabSize)
            fresh.configure(buffer: editor.buffer, wrapWidth: v.display.wrapWidth, tabSize: editor.config.tabSize)
            #expect(v.display.rowCount == fresh.rowCount)
        }
        // Folds are per document: both panes mirror them.
        editor.display.fold(Fold(header: 3, end: 6))
        a.displayDidChange(); b.displayDidChange()
        #expect(a.display.folds == editor.display.folds)
        #expect(b.display.isHidden(5))
    }

    @Test func focusedPaneDrivesSharedDisplay() {
        let editor = Editor(buffer: TextBuffer(Self.longText))
        let wide = view(editor, width: 1400)
        let narrow = view(editor, width: 400)
        _ = narrow.becomeFirstResponder()
        #expect(editor.display.wrapWidth == narrow.display.wrapWidth)
        _ = narrow.resignFirstResponder()
        _ = wide.becomeFirstResponder()
        #expect(editor.display.wrapWidth == wide.display.wrapWidth)
    }

    @Test func onlyActivePaneFollowsCaret() {
        let text = (0..<500).map { "line \($0)" }.joined(separator: "\n")
        let editor = Editor(buffer: TextBuffer(text))
        let a = view(editor, width: 600, wrap: false)
        let b = view(editor, width: 600, wrap: false)
        _ = a.becomeFirstResponder()
        editor.setSelections(SelectionSet(caret: editor.buffer.lineStart(400)))
        #expect(a.firstVisibleLine > 300)
        #expect(b.firstVisibleLine == 0)  // the other pane keeps its scroll position
        editor.transact([TextEdit(range: editor.buffer.lineStart(400)..<editor.buffer.lineStart(400), string: "x")], kind: .typing)
        #expect(b.firstVisibleLine == 0)
    }

    @Test func reparseNotifiesEveryPane() throws {
        let editor = Editor(buffer: TextBuffer("let x = 1\n"))
        let h = try #require(SyntaxHighlighter(grammarName: "swift", buffer: editor.buffer))
        let a = view(editor, width: 600)
        let b = view(editor, width: 600)
        a.highlighter = h
        b.highlighter = h
        #expect(ReparseObservers.observerCount(for: h) == 2)
        a.highlightCacheKey = (editor.version, 0..<1)
        b.highlightCacheKey = (editor.version, 0..<1)
        h.onReparse?()
        #expect(a.highlightCacheKey == nil)
        #expect(b.highlightCacheKey == nil)
        b.highlighter = nil
        #expect(ReparseObservers.observerCount(for: h) == 1)
    }

    @Test func scrollRestoreDoesNotCreep() {
        let text = (0..<500).map { "line \($0) " + String(repeating: "abc ", count: 30) }.joined(separator: "\n")
        let editor = Editor(buffer: TextBuffer(text))
        let v = view(editor, width: 900)
        v.setScrollPosition(topLine: 120)
        #expect(v.firstVisibleLine == 120)
        // Repeated resizes that re-wrap keep the same top line (no upward creep).
        for w in [700.0, 900, 650, 1000, 900] {
            v.setFrameSize(NSSize(width: w, height: 300))
            #expect(v.firstVisibleLine == 120)
        }
    }

    @Test func diagnosticIndexMatchesLinearScan() {
        var marks: [DiagnosticMark] = []
        for i in 0..<300 {
            let lo = (i * 37) % 5000
            marks.append(DiagnosticMark(range: lo..<(lo + (i % 7 == 0 ? 400 : i % 5)), severity: .warning, message: "m\(i)"))
        }
        let idx = DiagnosticIndex(marks)
        for (lo, hi) in [(0, 10), (100, 900), (4990, 6000), (2500, 2500), (6000, 7000)] {
            let expected = Set(marks.filter { $0.range.lowerBound <= hi && $0.range.upperBound >= lo })
            #expect(Set(idx.visible(lo, hi)) == expected)
        }
    }

    @Test func blinkOnlyInFocusedPane() {
        let editor = Editor(buffer: TextBuffer("abc"))
        var style = EditorStyle()
        style.cursorBlink = true
        let v = EditorView(editor: editor, theme: Self.theme, style: style)
        #expect(v.blinkTimer == nil)  // not first responder, no key window
        _ = v.resignFirstResponder()
        #expect(v.blinkTimer == nil)
    }
}

@MainActor @Suite struct CaretFollowViewportTests {
    @Test func typingWithoutScrollingDoesNotReportViewportChange() {
        let editor = Editor(buffer: TextBuffer((0..<200).map { "line \($0)" }.joined(separator: "\n")))
        var style = EditorStyle()
        style.cursorBlink = false
        let v = EditorView(editor: editor, theme: SplitPaneTests.theme, style: style)
        v.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        var changes = 0
        var followed = 0
        v.onViewportChange = { changes += 1; if v.isFollowingCaret { followed += 1 } }
        editor.setSelections(SelectionSet(caret: 2))
        editor.transact([TextEdit(range: 2..<2, string: "x")], kind: .typing)
        #expect(changes == 0)  // listeners close completion/signature popups on viewport changes
        editor.setSelections(SelectionSet(caret: editor.buffer.lineStart(150)))
        #expect(changes == 1 && followed == 1)
        #expect(!v.isFollowingCaret)
    }
}
