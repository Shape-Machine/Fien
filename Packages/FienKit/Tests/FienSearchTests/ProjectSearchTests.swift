import Foundation
import Testing
@testable import FienSearch

@Suite struct ProjectSearchTests {
    func lines(_ text: String, _ o: SearchOptions) throws -> [LineMatch] {
        try ProjectSearch.matches(in: text, options: o)
    }

    @Test func literalCaseSensitive() throws {
        let r = try lines("foo bar\nFoo foo\nnone\nxfoo", SearchOptions(pattern: "foo", caseSensitive: true))
        #expect(r.map(\.lineNumber) == [0, 1, 3])
        #expect(r[1].byteRanges == [4..<7])
        #expect(r[1].utf16Ranges == [4..<7])
        #expect(r[1].lineText == "Foo foo")
        #expect(r[2].byteRanges == [1..<4])
    }

    @Test func matchesOnCRLFTerminatorsFinish() throws {
        // A match starting on the "\n" of "\r\n" used to loop forever.
        let r = try lines("a\r\nb\r\nc", SearchOptions(pattern: "\\n", isRegex: true))
        #expect(r.map(\.lineNumber) == [0, 1])
        #expect(r[0].byteRanges == [1..<1])
        #expect(r[0].lineText == "a")
        let both = try lines("a\r\nb", SearchOptions(pattern: "\\r\\n", isRegex: true))
        #expect(both.map(\.lineNumber) == [0])
        let crOnly = try lines("x\r\ny", SearchOptions(pattern: "[\\r]", isRegex: true))
        #expect(crOnly.map(\.lineNumber) == [0])
    }

    @Test func literalCaseInsensitive() throws {
        let r = try lines("foo bar\nFOO foo\nnone", SearchOptions(pattern: "fOo", caseSensitive: false))
        #expect(r.map(\.lineNumber) == [0, 1])
        #expect(r[1].byteRanges == [0..<3, 4..<7])
    }

    @Test func caseInsensitiveNonLetterAnchor() throws {
        let r = try lines("A_B\na_b\nab", SearchOptions(pattern: "a_b"))
        #expect(r.map(\.lineNumber) == [0, 1])
    }

    @Test func caseInsensitiveNonASCII() throws {
        let r = try lines("ÉCOLE\nécole\nother", SearchOptions(pattern: "école"))
        #expect(r.map(\.lineNumber) == [0, 1])
        #expect(r[0].byteRanges == [0..<6])
        #expect(r[0].utf16Ranges == [0..<5])
    }

    @Test func wholeWord() throws {
        let o = SearchOptions(pattern: "cat", caseSensitive: true, wholeWord: true)
        let r = try lines("cat\nconcat\ncat_s\nthe cat sat\n(cat)", o)
        #expect(r.map(\.lineNumber) == [0, 3, 4])
        // Non-word edges are not constrained.
        let r2 = try lines("a->b\nx->y", SearchOptions(pattern: "->", wholeWord: true))
        #expect(r2.count == 2)
    }

    @Test func wholeWordRegex() throws {
        let r = try lines("foo1 foo12 foo", SearchOptions(pattern: "foo\\d?", isRegex: true, wholeWord: true))
        #expect(r.count == 1)
        #expect(r[0].byteRanges == [0..<4, 11..<14])
    }

    @Test func regexBasics() throws {
        let r = try lines("let x = 42\nvar y = 7\nlet z = foo", SearchOptions(pattern: "let \\w+ = \\d+", isRegex: true))
        #expect(r.map(\.lineNumber) == [0])
        #expect(r[0].byteRanges == [0..<10])
        let anchors = try lines("abc\n abc\nabc", SearchOptions(pattern: "^abc$", isRegex: true))
        #expect(anchors.map(\.lineNumber) == [0, 2])
    }

    @Test func regexWithoutLiteralWholeFilePath() throws {
        let text = "a1\nbb\nc22 d333\n\u{00E9}4"
        let r = try lines(text, SearchOptions(pattern: "\\d+", isRegex: true))
        #expect(r.map(\.lineNumber) == [0, 2, 3])
        #expect(r[1].byteRanges == [1..<3, 5..<8])
        #expect(r[2].byteRanges == [2..<3])  // é is 2 bytes
        #expect(r[2].utf16Ranges == [1..<2])
    }

    @Test func regexCaseInsensitive() throws {
        let r = try lines("Hello\nHELLO\nhelp", SearchOptions(pattern: "hel+o", isRegex: true))
        #expect(r.count == 2)
        let cs = try lines("Hello\nHELLO\nhello", SearchOptions(pattern: "hel+o", isRegex: true, caseSensitive: true))
        #expect(cs.map(\.lineNumber) == [2])
    }

    @Test func regexWithPlainLiteralUsesFastPath() throws {
        let r = try lines("abc\nxabcx", SearchOptions(pattern: "abc", isRegex: true))
        #expect(r.count == 2)
    }

    @Test func invalidRegexThrows() {
        #expect(throws: SearchError.self) {
            _ = try ProjectSearch.matches(in: "x", options: SearchOptions(pattern: "a(b", isRegex: true))
        }
    }

    @Test func requiredLiteralExtraction() {
        #expect(CompiledMatcher.requiredLiteral("foo\\w+bar") == "foo")
        #expect(CompiledMatcher.requiredLiteral("ab?cdef") == "cdef")
        #expect(CompiledMatcher.requiredLiteral("a|b") == nil)
        #expect(CompiledMatcher.requiredLiteral("x(abc)*yyyy") == "yyyy")
        #expect(CompiledMatcher.requiredLiteral("\\d+") == nil)
        #expect(CompiledMatcher.requiredLiteral("[abc]+hello\\.world") == "hello.world")
        #expect(CompiledMatcher.requiredLiteral("(?i)abc") == nil)
        #expect(CompiledMatcher.requiredLiteral("abc{0,2}") == "ab")
    }

    @Test func crlfAndUnicodeRanges() throws {
        let r = try lines("naïve foo\r\nfoo", SearchOptions(pattern: "foo"))
        #expect(r[0].lineText == "naïve foo")
        #expect(r[0].byteRanges == [7..<10])
        #expect(r[0].utf16Ranges == [6..<9])
        #expect(r[1].lineNumber == 1)
    }

    @Test func emojiUTF16Ranges() throws {
        let r = try lines("😀 x", SearchOptions(pattern: "x"))
        #expect(r[0].byteRanges == [5..<6])
        #expect(r[0].utf16Ranges == [3..<4])
    }

    @Test func invalidUTF8MapsExactly() throws {
        // Mac Roman "©" (0xA9) and a truncated sequence, followed by matches.
        let bytes: [UInt8] = Array("a".utf8) + [0xA9] + Array(" 12345 ".utf8) + [0xE2, 0x82] + Array("x 67890\nnext 11111".utf8)
        let t = try TempTree()
        try t.write("legacy.h", Data(bytes))
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "\\d{5}", isRegex: true)).search()
        #expect(r.count == 1)
        let m = r[0].matches
        #expect(m.map(\.lineNumber) == [0, 1])
        #expect(m[0].byteRanges == [3..<8, 13..<18])
        #expect(m[0].lineText == "a\u{A9} 12345 \u{E2}\u{82}x 67890")
        let ns = m[0].lineText as NSString
        #expect(m[0].utf16Ranges.map { ns.substring(with: NSRange($0)) } == ["12345", "67890"])
        // Literal path agrees.
        let lit = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "67890")).search()
        #expect(lit[0].matches[0].byteRanges == [13..<18])
        #expect(lit[0].matches[0].utf16Ranges == [13..<18])
    }

    @Test func nulAfterFirst8KBStillSearched() throws {
        var d = Data(String(repeating: "x", count: 9000).utf8)
        d.append(0)
        d.append(contentsOf: Array("\nneedle".utf8))
        let t = try TempTree()
        try t.write("late-nul.bin", d)
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle")).search()
        #expect(r.count == 1)
    }

    @Test func veryLongLineTrimmed() throws {
        let text = String(repeating: "a", count: 5000) + "NEEDLE" + String(repeating: "b", count: 5000)
        let r = try lines(text, SearchOptions(pattern: "needle"))
        #expect(r.count == 1)
        let m = r[0]
        #expect(m.byteRanges == [5000..<5006])
        #expect(m.lineText.utf8.count <= LineMatch.maxDisplayBytes)
        let ns = m.lineText as NSString
        #expect(ns.substring(with: NSRange(m.utf16Ranges[0])) == "NEEDLE")
        #expect(m.lineTextByteOffset + m.utf16Ranges[0].lowerBound == 5000)
    }

    @Test func manyMatchesLineNumbers() throws {
        var s = ""
        for i in 0..<1000 { s += i % 7 == 0 ? "hit \(i)\n" : "miss\n" }
        let r = try lines(s, SearchOptions(pattern: "hit"))
        #expect(r.map(\.lineNumber) == stride(from: 0, to: 1000, by: 7).map { $0 })
    }

    @Test func projectSearchStreamsFilesWithGlobsAndBinarySkip() async throws {
        var bin = Data("needle".utf8)
        bin.append(0)
        bin.append(contentsOf: Array("needle".utf8))
        let t = try TempTree([
            ".gitignore": "ignored/\n",
            "a.swift": "let needle = 1\n",
            "b.txt": "no match here\n",
            "c.md": "Needle in md\n",
            "ignored/d.swift": "needle\n",
            "sub/e.swift": "x\nneedle needle\n",
            "node_modules/f.js": "needle\n",
        ])
        try t.write("bin.dat", bin)
        let search = ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle", excludeGlobs: ["node_modules"]))
        var results: [FileSearchResult] = []
        for try await r in search.run() { results.append(r) }
        results.sort { $0.relativePath < $1.relativePath }
        #expect(results.map(\.relativePath) == ["a.swift", "c.md", "sub/e.swift"])
        let e = results[2]
        #expect(e.matches.count == 1)
        #expect(e.matches[0].lineNumber == 1)
        #expect(e.matches[0].byteRanges == [0..<6, 7..<13])
        #expect(e.url.lastPathComponent == "e.swift")

        let swiftOnly = ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle", includeGlobs: ["*.swift"], excludeGlobs: ["node_modules"]))
        #expect(try swiftOnly.search().map(\.relativePath) == ["a.swift", "sub/e.swift"])
        let subOnly = ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle", includeGlobs: ["sub/"]))
        #expect(try subOnly.search().map(\.relativePath) == ["sub/e.swift"])
    }

    @Test func maxFileSizeSkipsLargeFiles() throws {
        let t = try TempTree(["small.txt": "needle", "big.txt": String(repeating: "x", count: 2000) + "needle"])
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle", maxFileSizeBytes: 1000)).search()
        #expect(r.map(\.relativePath) == ["small.txt"])
    }

    @Test func overridesReplaceDiskContents() throws {
        let t = try TempTree(["a.txt": "old needle\n", "b.txt": "nothing\n"])
        let overrides: [URL: String] = [
            t.url.appending(path: "a.txt"): "nothing now\n",
            t.url.appending(path: "b.txt"): "\n\nneedle added\n",
            t.url.appending(path: "new/unsaved.txt"): "needle\n",
            URL(filePath: "/elsewhere/x.txt"): "needle\n",
        ]
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle")).search(overrides: overrides)
        #expect(r.map(\.relativePath) == ["b.txt", "new/unsaved.txt"])
        #expect(r[0].matches[0].lineNumber == 2)
    }

    @Test func cancellationStopsPromptly() async throws {
        let t = try TempTree()
        for i in 0..<300 { try t.write("f\(i).txt", String(repeating: "needle\n", count: 50)) }
        let stream = ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle")).run()
        var count = 0
        for try await _ in stream {
            count += 1
            if count == 3 { break }
        }
        #expect(count == 3)
    }

    @Test func emptyPatternYieldsNothing() async throws {
        let t = try TempTree(["a.txt": "x"])
        var n = 0
        for try await _ in ProjectSearch(root: t.url, options: SearchOptions(pattern: "")).run() { n += 1 }
        #expect(n == 0)
    }

    @Test func missingRootThrows() async {
        let s = ProjectSearch(root: URL(filePath: "/nonexistent/fien/\(UUID())"), options: SearchOptions(pattern: "x"))
        await #expect(throws: SearchError.self) {
            for try await _ in s.run() {}
        }
    }
}

@Suite struct SearchReplaceTests {
    @Test func literalReplace() {
        let (t, n) = SearchReplace.replace(in: "a.b a.b axb", options: SearchOptions(pattern: "a.b", caseSensitive: true), with: "$1\\x")
        #expect(t == "$1\\x $1\\x axb")
        #expect(n == 2)
    }

    @Test func caseInsensitiveWholeWord() {
        let (t, n) = SearchReplace.replace(in: "Cat concat CAT", options: SearchOptions(pattern: "cat", wholeWord: true), with: "dog")
        #expect(t == "dog concat dog")
        #expect(n == 2)
    }

    @Test func regexCaptures() {
        let o = SearchOptions(pattern: "(\\w+)@(\\w+)", isRegex: true)
        let (t, n) = SearchReplace.replace(in: "alice@home bob@work", options: o, with: "$2:$1 [$0]")
        #expect(t == "home:alice [alice@home] work:bob [bob@work]")
        #expect(n == 2)
    }

    @Test func lineAnchors() {
        // Zero-length matches are neither shown by search nor replaced (same as the editor's
        // find bar), so a bare `^` replaces nothing; anchored non-empty matches are per line.
        let (t, n) = SearchReplace.replace(in: "a\nb\nc", options: SearchOptions(pattern: "^", isRegex: true), with: "> ")
        #expect(t == "a\nb\nc")
        #expect(n == 0)
        let (t2, n2) = SearchReplace.replace(in: "a\nb\nc", options: SearchOptions(pattern: "^(\\w)", isRegex: true), with: "> $1")
        #expect(t2 == "> a\n> b\n> c")
        #expect(n2 == 3)
    }

    @Test func noMatchAndInvalid() {
        #expect(SearchReplace.replace(in: "abc", options: SearchOptions(pattern: "z"), with: "y") == ("abc", 0))
        #expect(SearchReplace.replace(in: "abc", options: SearchOptions(pattern: "(", isRegex: true), with: "y") == ("abc", 0))
    }

    @Test func unicode() {
        let (t, n) = SearchReplace.replace(in: "😀 École école", options: SearchOptions(pattern: "école"), with: "x")
        #expect(t == "😀 x x")
        #expect(n == 2)
    }

    @Test func replaceInFiles() throws {
        let t = try TempTree(["a.txt": "foo foo\n", "b.txt": "foo\n", "c.txt": "bar\n"])
        let a = t.url.appending(path: "a.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: a.path)
        let files = ["a.txt", "b.txt", "c.txt"].map { t.url.appending(path: $0) }
        let n = try SearchReplace.replaceInFiles(files, options: SearchOptions(pattern: "foo"), with: "baz", skip: [t.url.appending(path: "b.txt")])
        #expect(n == 2)
        #expect(try t.read("a.txt") == "baz baz\n")
        #expect(try t.read("b.txt") == "foo\n")
        #expect(try t.read("c.txt") == "bar\n")
        let perms = try FileManager.default.attributesOfItem(atPath: a.path)[.posixPermissions] as? Int
        #expect(perms == 0o755)
    }
}
