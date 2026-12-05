import Testing
import FienBuffer
import FienEditor
import FienLSP
@testable import FienIntelUI

/// Builds an editor from text where "|" marks carets and "[...]" a selection.
@MainActor
func makeEditor(_ text: String) -> Editor {
    var bytes: [UInt8] = []
    var sels: [Selection] = []
    var anchor: Int?
    for c in text.utf8 {
        if c == UInt8(ascii: "|") { sels.append(Selection(caret: bytes.count)) }
        else if c == UInt8(ascii: "[") { anchor = bytes.count }
        else if c == UInt8(ascii: "]"), let a = anchor { sels.append(Selection(anchor: a, head: bytes.count)); anchor = nil }
        else { bytes.append(c) }
    }
    let e = Editor(buffer: TextBuffer(bytes: bytes))
    if !sels.isEmpty { e.setSelections(SelectionSet(sels, primary: 0)) }
    return e
}

@MainActor
func render(_ e: Editor) -> String {
    var b = Array(e.buffer.bytes(in: 0..<e.buffer.length))
    for s in e.selections.all.reversed() {
        if s.isEmpty { b.insert(UInt8(ascii: "|"), at: s.head) }
        else { b.insert(UInt8(ascii: "]"), at: s.upper); b.insert(UInt8(ascii: "["), at: s.lower) }
    }
    return String(decoding: b, as: UTF8.self)
}

func lspRange(_ l1: Int, _ c1: Int, _ l2: Int, _ c2: Int) -> LSPRange {
    LSPRange(start: Position(line: l1, character: c1), end: Position(line: l2, character: c2))
}

@MainActor
@Suite struct CompletionApplierTests {
    @Test func plainInsertReplacesTypedPrefix() {
        let e = makeEditor("let x = pri|")
        CompletionApplier.apply(CompletionItem(label: "print"), to: e, anchor: 8, encoding: .utf16)
        #expect(render(e) == "let x = print|")
    }

    @Test func insertTextPreferredOverLabel() {
        let e = makeEditor("fo|")
        CompletionApplier.apply(CompletionItem(label: "foo(bar)", insertText: "foo"), to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "foo|")
    }

    @Test func undoIsOneStep() {
        let e = makeEditor("import Fo|")
        let item = CompletionItem(label: "Foundation", additionalTextEdits: [
            FienLSP.TextEdit(range: lspRange(0, 0, 0, 0), newText: "// header\n"),
        ])
        CompletionApplier.apply(item, to: e, anchor: 7, encoding: .utf16)
        #expect(render(e) == "// header\nimport Foundation|")
        e.undo()
        #expect(render(e) == "import Fo|")
    }

    @Test func textEditReplaceRange() {
        // Server range covers "obj.fo" + the rest of the word "oBar" in replace mode.
        let e = makeEditor("x = obj.fo|oBar;")
        let te = CompletionTextEdit.insertReplace(InsertReplaceEdit(newText: "fooBaz", insert: lspRange(0, 8, 0, 10), replace: lspRange(0, 8, 0, 14)))
        let item = CompletionItem(label: "fooBaz", textEdit: te)
        CompletionApplier.apply(item, to: e, anchor: 8, encoding: .utf16, preferReplace: true)
        #expect(render(e) == "x = obj.fooBaz|;")
    }

    @Test func textEditInsertRange() {
        let e = makeEditor("x = obj.fo|oBar;")
        let te = CompletionTextEdit.insertReplace(InsertReplaceEdit(newText: "fooBaz", insert: lspRange(0, 8, 0, 10), replace: lspRange(0, 8, 0, 14)))
        CompletionApplier.apply(CompletionItem(label: "fooBaz", textEdit: te), to: e, anchor: 8, encoding: .utf16)
        #expect(render(e) == "x = obj.fooBaz|oBar;")
    }

    @Test func plainTextEditWithUTF16Columns() {
        // "é" is 2 UTF-8 bytes but 1 UTF-16 unit; "😀" is 4 bytes / 2 units.
        let e = makeEditor("é😀 ab|")
        let te = CompletionTextEdit.edit(FienLSP.TextEdit(range: lspRange(0, 4, 0, 6), newText: "abc"))
        CompletionApplier.apply(CompletionItem(label: "abc", textEdit: te), to: e, anchor: 7, encoding: .utf16)
        #expect(render(e) == "é😀 abc|")
    }

    @Test func textEditExtendedToCaretWhenUserTypedMore() {
        // The server's range ends where the caret was at request time ("fo"); the user has since typed "o".
        let e = makeEditor("foo|")
        let te = CompletionTextEdit.edit(FienLSP.TextEdit(range: lspRange(0, 0, 0, 2), newText: "foobar"))
        CompletionApplier.apply(CompletionItem(label: "foobar", textEdit: te), to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "foobar|")
    }

    @Test func snippetSelectsFirstPlaceholder() {
        let e = makeEditor("fo|")
        let item = CompletionItem(label: "for", insertText: "for ${1:item} in ${2:items} {\n\t$0\n}", insertTextFormat: .snippet)
        CompletionApplier.apply(item, to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "for [item] in items {\n\t\n}")
    }

    @Test func snippetCaretAtFirstTabStop() {
        let e = makeEditor("pr|")
        let item = CompletionItem(label: "print", insertText: "print($1)$0", insertTextFormat: .snippet)
        let result = CompletionApplier.apply(item, to: e, anchor: 0, encoding: .utf16, preferReplace: false)
        #expect(render(e) == "print(|)")
        #expect(result?.tabStops == [[6..<6], [7..<7]])
    }

    @Test func snippetWithOnlyFinalTabStop() {
        let e = makeEditor("x = ret|;")
        let item = CompletionItem(label: "return", insertText: "return $0 // done", insertTextFormat: .snippet)
        CompletionApplier.apply(item, to: e, anchor: 4, encoding: .utf16)
        #expect(render(e) == "x = return | // done;")
    }

    @Test func snippetPlaceholderNumbering() {
        let e = makeEditor("f|")
        let item = CompletionItem(label: "func", insertText: "func(${2:b}, ${1:a})", insertTextFormat: .snippet)
        let r = CompletionApplier.apply(item, to: e, anchor: 0, encoding: .utf16, preferReplace: false)
        #expect(render(e) == "func(b, [a])")
        #expect(r?.tabStops.count == 3)
        #expect(r?.tabStops[1] == [5..<6])
    }

    @Test func snippetTextEdit() {
        let e = makeEditor("    con|")
        let te = CompletionTextEdit.edit(FienLSP.TextEdit(range: lspRange(0, 4, 0, 7), newText: "console.log(${1:msg});"))
        let item = CompletionItem(label: "console.log", insertTextFormat: .snippet, textEdit: te)
        CompletionApplier.apply(item, to: e, anchor: 4, encoding: .utf16)
        #expect(render(e) == "    console.log([msg]);")
    }

    @Test func multiLineSnippetAdjustsIndentation() {
        let e = makeEditor("    if|")
        let item = CompletionItem(label: "if", insertText: "if ${1:cond} {\n\t$0\n}", insertTextFormat: .snippet)
        CompletionApplier.apply(item, to: e, anchor: 4, encoding: .utf16)
        #expect(render(e) == "    if [cond] {\n    \t\n    }")
    }

    @Test func additionalTextEditsImportAtTop() {
        let e = makeEditor("package main\n\nfunc main() {\n\tfmt.Pr|\n}\n")
        let anchor = e.selections.primary.head - 2
        let item = CompletionItem(label: "Println", additionalTextEdits: [
            FienLSP.TextEdit(range: lspRange(1, 0, 1, 0), newText: "\nimport \"fmt\"\n"),
        ])
        CompletionApplier.apply(item, to: e, anchor: anchor, encoding: .utf16)
        #expect(render(e) == "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println|\n}\n")
    }

    @Test func additionalEditsWithSnippet() {
        let e = makeEditor("x = use|")
        let item = CompletionItem(label: "useState", insertText: "useState(${1:init})", insertTextFormat: .snippet,
                                  additionalTextEdits: [FienLSP.TextEdit(range: lspRange(0, 0, 0, 0), newText: "import { useState } from 'react';\n")])
        CompletionApplier.apply(item, to: e, anchor: 4, encoding: .utf16)
        #expect(render(e) == "import { useState } from 'react';\nx = useState([init])")
    }

    @Test func overlappingAdditionalEditIsSkipped() {
        let e = makeEditor("ab|")
        let item = CompletionItem(label: "abc", additionalTextEdits: [FienLSP.TextEdit(range: lspRange(0, 1, 0, 2), newText: "Z")])
        CompletionApplier.apply(item, to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "abc|")
    }

    @Test func multiCaretMirroring() {
        let e = makeEditor("a.pri|\nb.pri|\nc.xyz|")
        CompletionApplier.apply(CompletionItem(label: "print"), to: e, anchor: 2, encoding: .utf16)
        // Third caret has a different prefix: left alone.
        #expect(render(e) == "a.print|\nb.print|\nc.xyz|")
        #expect(e.selections.primary.head == 7)
    }

    @Test func multiCaretMirroringSnippet() {
        let e = makeEditor("lo|\nlo|")
        let item = CompletionItem(label: "log", insertText: "log(${1:x})", insertTextFormat: .snippet)
        CompletionApplier.apply(item, to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "log([x])\nlog([x])")
    }

    @Test func multiCaretMirroringTextEdit() {
        let e = makeEditor("fo|\nfo|")
        let te = CompletionTextEdit.edit(FienLSP.TextEdit(range: lspRange(0, 0, 0, 2), newText: "foo"))
        CompletionApplier.apply(CompletionItem(label: "foo", textEdit: te), to: e, anchor: 0, encoding: .utf16)
        #expect(render(e) == "foo|\nfoo|")
    }
}

@MainActor
@Suite struct CompletionModelTests {
    @Test func prefixBeforeFuzzyThenSortText() {
        var m = CompletionModel(items: [
            CompletionItem(label: "aFooBar"),
            CompletionItem(label: "fooBar", sortText: "2"),
            CompletionItem(label: "foo", sortText: "3"),
            CompletionItem(label: "Food", sortText: "1"),
            CompletionItem(label: "fizzOxOx"),
            CompletionItem(label: "bar"),
        ])
        m.filter("foo")
        let labels = m.filtered.map { m.items[$0.index].label }
        // exact-case prefix (by sortText), then case-insensitive prefix, then fuzzy; "bar" excluded.
        #expect(labels == ["fooBar", "foo", "Food", "aFooBar"] || labels == ["fooBar", "foo", "Food", "aFooBar", "fizzOxOx"])
        #expect(!labels.contains("bar"))
    }

    @Test func fuzzyMatchPositions() {
        let m = FuzzyMatch.match("fb", in: "fooBar")
        #expect(m?.positions == [0, 3])
        #expect(m?.tier == .fuzzy)
        #expect(FuzzyMatch.match("xyz", in: "fooBar") == nil)
        #expect(FuzzyMatch.match("Foo", in: "fooBar")?.tier == .prefixInsensitive)
    }

    @Test func filterTextUsedForMatching() {
        var m = CompletionModel(items: [CompletionItem(label: "• printf", filterText: "printf")])
        m.filter("pri")
        #expect(m.filtered.count == 1)
    }
}
