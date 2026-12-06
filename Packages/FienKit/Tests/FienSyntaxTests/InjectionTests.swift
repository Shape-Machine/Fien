import Foundation
import Testing
import FienBuffer
@testable import FienSyntax

@MainActor @Suite struct InjectionTests {
    @Test func injectionPredicatesAreChecked() throws {
        // Blade injects JS only into Livewire/Alpine attributes (`#any-of?`, `#match?`).
        let text = "<div class=\"foo bar\" x-data=\"open\"></div>\n"
        let buf = TextBuffer(text)
        let h = try #require(SyntaxHighlighter(grammarName: "blade", buffer: buf))
        let spans = h.highlights(in: 0..<buf.length)
        let classValue = 12..<19   // foo bar
        let inner = spans.filter { classValue.contains($0.range.lowerBound) && $0.range.upperBound <= classValue.upperBound && $0.range != classValue }
        #expect(!inner.contains { $0.capture.hasPrefix("variable") }, "\(spans.map { ($0.range, $0.capture) })")
    }

    @Test func emptyOverlapWithInjectionAddsNothing() throws {
        let text = "Intro\n\n```swift\nlet x = 1\n```\n"
        let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: TextBuffer(text)))
        // Ends exactly where the code content starts.
        let spans = h.highlights(in: 7..<16)
        #expect(!spans.contains { $0.range.lowerBound >= 16 }, "\(spans.map { ($0.range, $0.capture) })")
    }

    @Test func combinedInjectionsRefreshAfterInPlaceEdit() throws {
        let head = "{% if a %}\n"
        let tail = "<p class=\"x\">y</p>\n{% endif %}\n" + String(repeating: "{# pad #}\n", count: 20)
        let buf = TextBuffer(head + tail)
        let h = try #require(SyntaxHighlighter(grammarName: "htmldjango", buffer: buf))
        h.syncParseLimit = 64   // edits now reparse in the background, editing the tree in place
        _ = h.highlights(in: 0..<buf.length)
        let ins = "<b id=\"q\"></b>"
        let newBuf = TextBuffer(head + ins + tail)
        let o = head.utf8.count
        h.apply(edits: [SyntaxEdit(startByte: o, oldEndByte: o, newEndByte: o + ins.utf8.count,
                                   start: TextPosition(line: 1, column: 0), oldEnd: TextPosition(line: 1, column: 0),
                                   newEnd: TextPosition(line: 1, column: ins.utf8.count))],
                newBuffer: newBuf)
        let spans = h.highlights(in: 0..<newBuf.length)
        let s = newBuf.string
        let classAt = s.utf8.distance(from: s.utf8.startIndex, to: s.range(of: "class")!.lowerBound)
        #expect(spans.contains { $0.range.contains(classAt) && $0.capture.hasPrefix("attribute") },
                "\(spans.map { ($0.range, $0.capture) })")
    }
}
