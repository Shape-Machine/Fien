import Foundation
import Testing
import FienBuffer
@testable import FienSyntax
import SwiftTreeSitter

@MainActor @Suite struct InjectionCacheTests {
    static func markdown(blocks: Int, body: (Int) -> String) -> String {
        (0..<blocks).map { "Block \($0)\n\n```swift\n\(body($0))\n```\n" }.joined(separator: "\n")
    }

    static func insertion(_ text: String, at offset: Int, in old: TextBuffer) -> (SyntaxEdit, TextBuffer) {
        var b = old
        b.insert(text, at: offset)
        let e = SyntaxEdit(startByte: offset, oldEndByte: offset, newEndByte: offset + text.utf8.count,
                           start: old.position(of: offset), oldEnd: old.position(of: offset),
                           newEnd: b.position(of: offset + text.utf8.count))
        return (e, b)
    }

    @Test func cacheStaysBoundedByEntries() throws {
        let buf = TextBuffer(Self.markdown(blocks: 60) { "let v\($0) = \($0)" })
        let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: buf))
        h.injectionCacheMaxEntries = 8
        let spans = h.highlights(in: 0..<buf.length)
        #expect(h.injectionCacheUsage.entries <= 8)
        // Highlighting still covers every block even though most entries were evicted.
        let keywords = spans.filter { $0.capture.hasPrefix("keyword") && buf.string(in: $0.range) == "let" }
        #expect(keywords.count == 60)
        // Repeated passes (as while scrolling/typing) never grow it.
        for _ in 0..<5 { _ = h.highlights(in: 0..<buf.length) }
        #expect(h.injectionCacheUsage.entries <= 8)
    }

    @Test func cacheStaysBoundedByBytes() throws {
        let buf = TextBuffer(Self.markdown(blocks: 40) { i in (0..<20).map { "let a\(i)_\($0) = \($0)" }.joined(separator: "\n") })
        let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: buf))
        h.injectionCacheMaxBytes = 4096
        _ = h.highlights(in: 0..<buf.length)
        let usage = h.injectionCacheUsage
        #expect(usage.bytes <= 4096, "\(usage)")
        #expect(usage.entries >= 1)
    }

    @Test func editedInjectionIsReparsedIncrementally() throws {
        let body = (0..<200).map { "let value\($0) = compute(\($0))" }.joined(separator: "\n")
        let text = "Intro\n\n```swift\n" + body + "\n```\n\nOther\n\n```swift\nlet other = 1\n```\n"
        let buf = TextBuffer(text)
        let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: buf))
        _ = h.highlights(in: 0..<buf.length)
        let fullBefore = h.injectionFullParses
        #expect(fullBefore >= 2)   // both code blocks (plus inline markdown paragraphs)
        // Type inside the first (big) block.
        let at = buf.string.utf8.count - buf.string.drop(while: { $0 != "=" }).utf8.count   // first "="
        let (edit, newBuf) = Self.insertion("func f() {}; ", at: at - "value0 ".utf8.count - "let ".utf8.count, in: buf)
        h.apply(edits: [edit], newBuffer: newBuf)
        let spans = h.highlights(in: 0..<newBuf.length)
        #expect(h.injectionFullParses == fullBefore, "the edited block was reparsed from scratch")
        #expect(h.injectionIncrementalParses == 1)
        let s = newBuf.string
        let funcAt = s.utf8.distance(from: s.utf8.startIndex, to: s.range(of: "func f")!.lowerBound)
        #expect(spans.contains { $0.range.lowerBound == funcAt && $0.capture.hasPrefix("keyword") },
                "\(spans.filter { $0.range.lowerBound < funcAt + 20 && $0.range.lowerBound > funcAt - 5 })")
        // The untouched block was a cache hit (no parse at all).
        #expect(h.injectionFullParses + h.injectionIncrementalParses == fullBefore + 1)
    }

    /// Combined injections (HTML between template tags) reuse the previous trees, edited along
    /// with the document; highlights stay correct over several edits.
    @Test func combinedInjectionsStayCorrectAcrossEdits() throws {
        var buf = TextBuffer("{% if a %}\n<p class=\"x\">y</p>\n{% endif %}\n")
        let h = try #require(SyntaxHighlighter(grammarName: "htmldjango", buffer: buf))
        _ = h.highlights(in: 0..<buf.length)
        for ins in ["<b id=\"q\"></b>", "<i title=\"t\">", "</i>"] {
            let at = buf.string.utf8.count - "{% endif %}\n".utf8.count
            let (edit, nb) = Self.insertion(ins, at: at, in: buf)
            h.apply(edits: [edit], newBuffer: nb)
            buf = nb
            _ = h.highlights(in: 0..<buf.length)   // not every edit is followed by a highlight
        }
        let spans = h.highlights(in: 0..<buf.length)
        let s = buf.string
        for attr in ["class", "id", "title"] {
            let at = s.utf8.distance(from: s.utf8.startIndex, to: s.range(of: attr + "=")!.lowerBound)
            #expect(spans.contains { $0.range.lowerBound == at && $0.capture.hasPrefix("attribute") }, "\(attr)")
        }
    }

    @Test func lruKeepsRecentlyUsedEntries() {
        var c = InjectionCache()
        c.maxEntries = 4
        let parser = Parser()
        let g = GrammarRegistry.grammar(named: "json")!
        try? parser.setLanguage(g.language)
        let tree = parser.parse("{}")!
        for k in 0..<4 { c.insert(k, InjectionCache.Entry(tree: tree, grammar: g, text: [1])) }
        _ = c.get(0)   // most recently used now
        c.insert(4, InjectionCache.Entry(tree: tree, grammar: g, text: [1]))
        #expect(c.entries.count <= 4)
        #expect(c.peek(0) != nil)
        #expect(c.peek(4) != nil)
        #expect(c.peek(1) == nil)
    }
}
