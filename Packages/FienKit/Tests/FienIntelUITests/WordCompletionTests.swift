import Testing
import Foundation
import FienBuffer
@testable import FienIntelUI

@Suite struct WordCompletionTests {
    @Test func nearestFirstAndExclusions() {
        let text = "alphaFar xx alphaMid yy al zz alphaNear alp"
        let buffer = TextBuffer(text)
        let near = text.utf8.count  // caret after the "alp" being typed
        let words = WordCompletion.candidates(in: buffer, prefix: "alp", near: near)
        #expect(words == ["alphaNear", "alphaMid", "alphaFar"])
    }

    @Test func excludesPrefixShortWordsAndNumbers() {
        let text = "foo fo foobar 123foo foo_baz Foo"
        let buffer = TextBuffer(text + " foo")
        let words = WordCompletion.candidates(in: buffer, prefix: "foo", near: buffer.length)
        #expect(!words.contains("foo"))
        #expect(!words.contains("fo"))
        #expect(!words.contains("123foo"))
        #expect(words.contains("foobar"))
        #expect(words.contains("foo_baz"))
        #expect(words.contains("Foo"))
    }

    @Test func prefixMatchesBeforeFuzzy() {
        let text = "getValue gxtVxlue getter g"
        let buffer = TextBuffer(text)
        let words = WordCompletion.candidates(in: buffer, prefix: "gv", near: buffer.length)
        // "getValue" and "gxtVxlue" fuzzy-match "gv"; "getter" doesn't.
        #expect(Set(words) == ["getValue", "gxtVxlue"])
        let p = WordCompletion.candidates(in: buffer, prefix: "get", near: buffer.length)
        #expect(p == ["getter", "getValue"])
    }

    @Test func wordsAfterCaretCount() {
        let text = "xx ca| camelCase cache"
        let buffer = TextBuffer(text.replacingOccurrences(of: "|", with: ""))
        let words = WordCompletion.candidates(in: buffer, prefix: "ca", near: 5)
        #expect(words == ["camelCase", "cache"])
    }

    @Test func limitAndDedup() {
        var s = ""
        for i in 0..<100 { s += "item\(i) item\(i) " }
        let buffer = TextBuffer(s)
        let words = WordCompletion.candidates(in: buffer, prefix: "item", near: buffer.length, limit: 10)
        #expect(words.count == 10)
        #expect(Set(words).count == 10)
        #expect(words.first == "item99")
    }

    @Test func largeBufferIsBounded() {
        // ~8 MB buffer; only the window around `near` is scanned.
        let chunk = String(repeating: "lorem ipsum dolor ", count: 1000)
        var s = "farAwayWord "
        for _ in 0..<450 { s += chunk }
        s += "nearbyWord "
        let buffer = TextBuffer(s)
        let start = Date()
        let words = WordCompletion.candidates(in: buffer, prefix: "", near: buffer.length)
        #expect(Date().timeIntervalSince(start) < 2)
        #expect(words.first == "nearbyWord")
        #expect(!words.contains("farAwayWord"))
    }
}
