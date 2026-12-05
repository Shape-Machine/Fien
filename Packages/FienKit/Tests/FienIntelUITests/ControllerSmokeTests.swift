import Testing
import AppKit
import FienBuffer
import FienEditor
import FienEditorView
import FienLSP
import FienTheme
@testable import FienIntelUI

/// Exercises the popup controllers in an offscreen window (no assertions on pixels).
@MainActor
@Suite struct ControllerSmokeTests {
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

    @Test func completionShowNavigateCommit() {
        let (view, window) = makeView("let pr", caret: 6)
        defer { window.orderOut(nil) }
        let c = CompletionController(editorView: view)
        var committed: CompletionItem?
        c.onCommitted = { committed = $0 }
        c.show(items: [
            CompletionItem(label: "print", kind: .function, detail: "(Any...) -> Void"),
            CompletionItem(label: "precondition", kind: .function, documentation: MarkupContent(value: "Checks a **condition**.\n\n```swift\nprecondition(x)\n```")),
            CompletionItem(label: "zzz"),
        ], anchor: 4, encoding: .utf16)
        #expect(c.isVisible)
        #expect(c.selectedItem?.label == "precondition" || c.selectedItem?.label == "print")
        let first = c.selectedItem?.label
        #expect(c.handleKey(key(125, "\u{F701}")))  // Down
        #expect(c.selectedItem?.label != first)
        #expect(c.handleKey(key(126, "\u{F700}")))  // Up
        #expect(c.selectedItem?.label == first)
        #expect(c.handleKey(key(36, "\r")))
        #expect(!c.isVisible)
        #expect(committed?.label == first)
        #expect(view.editor.buffer.string == "let " + first!)
    }

    @Test func completionRefilterHides() {
        let (view, window) = makeView("x pr", caret: 4)
        defer { window.orderOut(nil) }
        let c = CompletionController(editorView: view)
        c.show(items: [CompletionItem(label: "print"), CompletionItem(label: "private")], anchor: 2, encoding: .utf16)
        #expect(c.isVisible)
        view.editor.transact([FienEditor.TextEdit(range: 4..<4, string: "iv")], kind: .typing)
        c.refilter()
        #expect(c.isVisible)
        #expect(c.selectedItem?.label == "private")
        view.editor.transact([FienEditor.TextEdit(range: 6..<6, string: "q")], kind: .typing)
        c.refilter()
        #expect(!c.isVisible)
        #expect(!c.handleKey(key(125, "\u{F701}")))
    }

    @Test func hoverAndSignature() throws {
        let (view, window) = makeView("foo(a, b)", caret: 4)
        defer { window.orderOut(nil) }
        let h = HoverController()
        h.show(markdown: "# Title\n\nSome `code` and **bold**.\n\n```swift\nfunc foo(a: Int, b: Int)\n```\n- item", at: view.caretRect(for: 0), in: view)
        #expect(h.isVisible)
        h.hide()
        h.showDiagnostics(["error one", "warning two"], at: view.caretRect(for: 0), in: view)
        #expect(h.isVisible)
        h.hide()

        let json = #"{"signatures":[{"label":"foo(a: Int, b: Int)","parameters":[{"label":"a: Int"},{"label":[11,17]}]},{"label":"foo()"}],"activeSignature":0,"activeParameter":1}"#
        let help = try JSONDecoder().decode(SignatureHelp.self, from: Data(json.utf8))
        let s = SignatureHelpController()
        s.show(help, at: view.caretRect(for: 4), in: view)
        #expect(s.isVisible)
        #expect(s.handleKey(key(125, "\u{F701}")))
        #expect(s.handleKey(key(53, "\u{1B}")))
        #expect(!s.isVisible)
    }
}
