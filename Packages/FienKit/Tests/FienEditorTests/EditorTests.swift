import Testing
import FienBuffer
@testable import FienEditor

@MainActor
func make(_ text: String, _ lang: Language = LanguageRegistry.language(id: "swift")!) -> Editor {
    // "|" marks carets; "[...]" marks a selection (anchor at '[').
    var bytes: [UInt8] = []
    var sels: [Selection] = []
    var anchor: Int?
    for c in text.utf8 {
        if c == UInt8(ascii: "|") { sels.append(Selection(caret: bytes.count)) }
        else if c == UInt8(ascii: "[") { anchor = bytes.count }
        else if c == UInt8(ascii: "]"), let a = anchor { sels.append(Selection(anchor: a, head: bytes.count)); anchor = nil }
        else { bytes.append(c) }
    }
    let e = Editor(buffer: TextBuffer(bytes: bytes), language: lang)
    if !sels.isEmpty { e.setSelections(SelectionSet(sels)) }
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

@MainActor @Suite struct EditingTests {
    @Test func typingAndUndo() {
        let e = make("|")
        for ch in "hello world" { e.insertText(String(ch)) }
        #expect(render(e) == "hello world|")
        e.undo()
        #expect(e.buffer.string == "hello ")
        e.undo()
        #expect(e.buffer.string == "")
        e.redo()
        #expect(e.buffer.string == "hello ")
        #expect(e.isDirty)
    }

    @Test func multiCursorTyping() {
        let e = make("a|\nb|\nc|")
        e.insertText("X")
        #expect(render(e) == "aX|\nbX|\ncX|")
        e.deleteBackward()
        #expect(render(e) == "a|\nb|\nc|")
    }

    @Test func autoClosePairsAndOvertype() {
        let e = make("|")
        e.insertText("(")
        #expect(render(e) == "(|)")
        e.insertText(")")
        #expect(render(e) == "()|")
        let e2 = make("|")
        e2.insertText("(")
        e2.deleteBackward()
        #expect(render(e2) == "|")
        let e3 = make("[foo]")
        e3.insertText("\"")
        #expect(render(e3) == "\"[foo]\"")
    }

    @Test func newlineAutoIndentSplitsBraces() {
        let e = make("    func x() {|}")
        e.insertNewline()
        #expect(render(e) == "    func x() {\n        |\n    }")
    }

    @Test func cmdD() {
        let e = make("foo bar fo|o foo")
        e.addNextOccurrence()
        #expect(render(e) == "foo bar [foo] foo")
        e.addNextOccurrence()
        #expect(render(e) == "foo bar [foo] [foo]")
        e.addNextOccurrence()
        #expect(render(e) == "[foo] bar [foo] [foo]")
        e.insertText("x")
        #expect(render(e) == "x| bar x| x|")
    }

    @Test func splitIntoLines() {
        let e = make("[ab\ncd\nef]")
        e.splitIntoLines()
        #expect(render(e) == "[ab]\n[cd]\n[ef]")
    }

    @Test func swapCaseWithMultiCharacterMappings() {
        let e = make("[Straße ﬁ]")
        e.transformCase(.swap)
        #expect(e.buffer.string == "sTRASSE FI")
    }

    @Test func toggleComment() {
        let e = make("  a|\n  b")
        e.selectAll()
        e.toggleLineComment()
        #expect(e.buffer.string == "  // a\n  // b")
        e.toggleLineComment()
        #expect(e.buffer.string == "  a\n  b")
    }

    @Test func moveAndDuplicateLines() {
        let e = make("one\ntw|o\nthree")
        e.moveLines(up: true)
        #expect(render(e) == "tw|o\none\nthree")
        e.duplicate()
        #expect(e.buffer.string == "two\ntwo\none\nthree")
        e.deleteLines()
        #expect(e.buffer.string == "two\none\nthree")
    }

    @Test func verticalMovementKeepsGoal() {
        let e = make("abcdef|\nab\nabcdefgh")
        e.move(.down, extend: false)
        #expect(render(e) == "abcdef\nab|\nabcdefgh")
        e.move(.down, extend: false)
        #expect(render(e) == "abcdef\nab\nabcdef|gh")
    }

    @Test func wordMotion() {
        let e = make("|foo.bar  baz")
        e.move(.wordRight, extend: false)
        #expect(render(e) == "foo|.bar  baz")
        e.move(.wordRight, extend: false)
        e.move(.wordRight, extend: false)
        #expect(render(e) == "foo.bar|  baz")
        e.move(.subwordLeft, extend: false)
        #expect(render(e) == "foo.|bar  baz")
    }

    @Test func copyLineModeAndPaste() {
        let e = make("a|\nb")
        let c = e.copyContent()
        #expect(c.isLineMode && c.text == "a\n")
        e.move(.down, extend: false)
        e.paste(c)
        #expect(e.buffer.string == "a\na\nb")
    }

    @Test func indentOutdent() {
        let e = make("[a\nb]")
        e.indentLines()
        #expect(e.buffer.string == "    a\n    b")
        e.outdentLines()
        #expect(e.buffer.string == "a\nb")
    }

    @Test func sortAndJoin() {
        let e = make("c\na\nb|")
        e.sortLines()
        #expect(e.buffer.string == "a\nb\nc")
        let j = make("a|\n   b")
        j.joinLines()
        #expect(j.buffer.string == "a b")
    }
}

@MainActor @Suite struct DisplayTests {
    @Test func wrapRowsAndFolds() {
        let e = make("|" + String(repeating: "word ", count: 20) + "\nshort\n  body\n  body\nnext")
        e.display.configure(buffer: e.buffer, wrapWidth: 30, tabSize: 4)
        let rows0 = e.display.rows(inLine: 0)
        #expect(rows0 >= 3)
        #expect(e.display.rowCount == rows0 + 4)
        #expect(e.display.location(ofRow: rows0).line == 1)
        let f = e.foldRange(at: 1)
        #expect(f == Fold(header: 1, end: 3))
        e.display.fold(f!)
        #expect(e.display.rowCount == rows0 + 2)
        #expect(e.display.location(ofRow: rows0 + 1).line == 4)
        e.display.unfoldAll()
        e.display.configure(buffer: e.buffer, wrapWidth: nil, tabSize: 4)
        e.display.fold(f!)
        #expect(e.display.rowCount == 3)
        #expect(e.display.location(ofRow: 2).line == 4)
        #expect(e.display.row(forLine: 4) == 2)
    }

    @Test func findQueries() throws {
        let b = TextBuffer("Foo foo FOO food")
        #expect(try InBufferSearch.findAll(FindQuery(pattern: "foo"), in: b).count == 4)
        #expect(try InBufferSearch.findAll(FindQuery(pattern: "foo", caseSensitive: true), in: b).count == 2)
        #expect(try InBufferSearch.findAll(FindQuery(pattern: "foo", wholeWord: true), in: b).count == 3)
        #expect(try InBufferSearch.findAll(FindQuery(pattern: "f(o+)d", isRegex: true), in: b) == [12..<16])
        let u = TextBuffer("héllo HÉLLO")
        #expect(try InBufferSearch.findAll(FindQuery(pattern: "héllo"), in: u).count == 2)
    }

    @Test func languageDetection() {
        #expect(LanguageRegistry.detect(fileName: "main.swift").id == "swift")
        #expect(LanguageRegistry.detect(fileName: "Makefile").id == "makefile")
        #expect(LanguageRegistry.detect(fileName: "run", firstLine: "#!/usr/bin/env python3").id == "python")
    }
}
