import Testing
import AppKit
import FienBuffer
import FienEditor
import FienEditorView
import FienLSP
import FienTheme
@testable import FienIntelUI

/// Regression tests for completion filtering cost: one filter pass per edit, narrowing, and width caching.
@MainActor
@Suite struct CompletionPerformanceTests {
    func makeView(_ text: String, caret: Int) -> (EditorView, NSWindow) {
        let editor = Editor(buffer: TextBuffer(text))
        editor.setSelections(SelectionSet(caret: caret))
        let view = EditorView(editor: editor, theme: ThemeLibrary.builtInDark, style: EditorStyle())
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderFront(nil)
        return (view, window)
    }

    func key(_ code: UInt16, _ chars: String) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    func type(_ s: String, in view: EditorView) {
        let head = view.editor.selections.primary.head
        view.editor.transact([FienEditor.TextEdit(range: head..<head, string: s)], kind: .typing)
    }

    static let words = ["print", "private", "precondition", "preconditionFailure", "prefix", "present", "pressure",
                        "primary", "prime", "priority", "process", "produce", "profile", "program", "progress"]

    @Test func oneFilterPassPerKeystrokeEvenWhenAllTriggersFire() {
        let (view, window) = makeView("x p", caret: 3)
        defer { window.orderOut(nil) }
        let c = CompletionController(editorView: view)
        c.show(items: Self.words.map { CompletionItem(label: $0) }, anchor: 2, encoding: .utf16)
        #expect(c.isVisible)
        var passes = c.filterPassCount
        for ch in ["r", "i", "v"] {
            type(ch, in: view)      // fires the controller's own selection observer
            c.refilter()            // WindowController.selectionChanged
            c.refilter()            // WindowController.textTyped
            #expect(c.filterPassCount == passes + 1)
            passes = c.filterPassCount
        }
        #expect(c.selectedItem?.label == "private")
        // Caret movement without a query change (e.g. a no-op selection set) does not refilter.
        view.editor.setSelections(SelectionSet(caret: view.editor.selections.primary.head))
        c.refilter()
        #expect(c.filterPassCount == passes)
    }

    @Test func narrowingMatchesFullFilter() {
        var rng = SystemRandomNumberGenerator()
        let alphabet = Array("abcdeABCDE_xyz")
        for _ in 0..<40 {
            let items = (0..<120).map { i -> CompletionItem in
                let len = Int.random(in: 1...10, using: &rng)
                let label = String((0..<len).map { _ in alphabet.randomElement(using: &rng)! })
                var item = CompletionItem(label: label)
                if i % 5 == 0 { item.filterText = label.lowercased() + "q" }
                if i % 7 == 0 { item.sortText = String(format: "%03d", Int.random(in: 0..<50, using: &rng)) }
                return item
            }
            var incremental = CompletionModel(items: items)
            var query = ""
            for _ in 0..<12 {
                // Mostly extend the query (narrowing path), sometimes delete (full path).
                if !query.isEmpty && Int.random(in: 0..<4, using: &rng) == 0 { query.removeLast() }
                else { query.append(alphabet.randomElement(using: &rng)!) }
                incremental.filter(query)
                var full = CompletionModel(items: items)
                full.filter(query)
                #expect(incremental.filtered == full.filtered, "query \(query)")
            }
        }
    }

    @Test func narrowingOnlyExaminesPreviousMatches() {
        var m = CompletionModel(items: Self.words.map { CompletionItem(label: $0) } + (0..<500).map { CompletionItem(label: "zz\($0)") })
        m.filter("p")
        #expect(m.lastCandidateCount == Self.words.count + 500)
        let afterP = m.filtered.count
        m.filter("pr")
        #expect(m.lastCandidateCount == afterP)
        #expect(m.filter("pr") == .unchanged)
        m.filter("p")  // deletion: full pass
        #expect(m.lastCandidateCount == Self.words.count + 500)
    }

    @Test func filterReportsHighlightOnlyChanges() {
        var m = CompletionModel(items: [CompletionItem(label: "alpha"), CompletionItem(label: "beta")])
        #expect(m.filter("a") == .changed)
        #expect(m.filter("al") == .highlightsOnly)
        #expect(m.filter("alz") == .changed)
    }

    @Test func rowWidthsAreMeasuredOnce() {
        let (view, window) = makeView("x p", caret: 3)
        defer { window.orderOut(nil) }
        let c = CompletionController(editorView: view)
        c.show(items: Self.words.map { CompletionItem(label: $0, documentation: MarkupContent(value: "Docs for \($0)")) },
               anchor: 2, encoding: .utf16)
        let measured = c.measuredRowCount
        #expect(measured == Self.words.count)
        type("r", in: view)
        type("e", in: view)
        #expect(c.isVisible)
        // Arrow keys re-layout the popup (doc pane) but must not re-measure rows.
        #expect(c.handleKey(key(125, "\u{F701}")))
        #expect(c.handleKey(key(125, "\u{F701}")))
        #expect(c.measuredRowCount == measured)
    }

    @Test func caretColumnUsesPrefixOnly() {
        let line = "\tab\u{00E9}c\u{4E2D}d" + String(repeating: "x", count: 10_000)
        let b = TextBuffer("first\n" + line + "\nlast")
        let ls = b.lineStart(1)
        for byteCol in [0, 1, 3, 5, 6, 9, 10, 500] {
            let off = ls + byteCol
            let got = CaretPosition.lineColumn(of: off, in: b, tabSize: 4)
            let expected = TextUnicode.displayColumn(ofByte: byteCol, in: b.lineBytes(1), tabSize: 4) + 1
            #expect(got.line == 2)
            #expect(got.column == expected, "byte \(byteCol)")
        }
        #expect(CaretPosition.lineColumn(of: 0, in: b, tabSize: 4) == (1, 1))
        #expect(CaretPosition.lineColumn(of: b.length, in: b, tabSize: 4) == (3, 5))
        #expect(CaretPosition.lineColumn(of: 0, in: TextBuffer(""), tabSize: 4) == (1, 1))
    }
}
