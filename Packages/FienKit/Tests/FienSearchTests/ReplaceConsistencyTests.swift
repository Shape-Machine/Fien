import Foundation
import Testing
@testable import FienSearch

/// Total match ranges project search reports for `text` (what the results panel shows).
private func searchCount(_ text: String, _ o: SearchOptions) throws -> Int {
    try ProjectSearch.matches(in: text, options: o).reduce(0) { $0 + $1.byteRanges.count }
}

@Suite struct UTF8BOMSearchTests {
    static let bom = Data([0xEF, 0xBB, 0xBF])

    @Test func offsetsIgnoreTheBOMLikeTheEditor() throws {
        let t = try TempTree()
        try t.write("a.txt", Self.bom + Data("foo bar\nbar\n".utf8))
        // Literal, prefiltered regex, and whole-text regex (no prefilter) paths.
        for o in [SearchOptions(pattern: "bar"), SearchOptions(pattern: "b\\w+", isRegex: true),
                  SearchOptions(pattern: "(?:bar)", isRegex: true), SearchOptions(pattern: "^foo", isRegex: true)] {
            let r = try #require(try ProjectSearch(root: t.url, options: o).search().first, "\(o.pattern)")
            let m = r.matches[0]
            #expect(m.lineNumber == 0)
            #expect(m.lineText == "foo bar", "\(o.pattern)")
            let expected = o.pattern == "^foo" ? 0..<3 : 4..<7
            #expect(m.byteRanges == [expected], "\(o.pattern)")
            #expect(m.utf16Ranges == [expected], "\(o.pattern)")
        }
    }

    @Test func inMemoryTextWithLeadingBOMIsNotShifted() throws {
        // NSString's UTF-8 decoding drops a leading BOM; offsets must still map to the bytes.
        let m = try ProjectSearch.matches(in: "\u{FEFF}x foo", options: SearchOptions(pattern: "(?:foo)", isRegex: true))
        #expect(m.first?.byteRanges == [5..<8])
    }
}

@Suite struct DiskReplaceTests {
    @Test func symlinkIsWrittenThroughAndBOMAndPermissionsKept() throws {
        let t = try TempTree()
        try t.write("real.txt", UTF8BOMSearchTests.bom + Data("old old\n".utf8))
        let real = t.url.appending(path: "real.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: real.path)
        let link = t.url.appending(path: "link.txt")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.txt")

        let s = try SearchReplace.replaceFiles([link], options: SearchOptions(pattern: "old"), with: "new", roots: [t.url])
        #expect(s.replacements == 2 && s.failures.isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "real.txt")
        #expect(try Data(contentsOf: real) == UTF8BOMSearchTests.bom + Data("new new\n".utf8))
        let perms = try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int
        #expect(perms == 0o750)
    }

    @Test func linkAndTargetAreReplacedOnce() throws {
        let t = try TempTree(["real.txt": "a\n"])
        try FileManager.default.createSymbolicLink(atPath: t.url.appending(path: "l.txt").path, withDestinationPath: "real.txt")
        let urls = [t.url.appending(path: "real.txt"), t.url.appending(path: "l.txt")]
        let s = try SearchReplace.replaceFiles(urls, options: SearchOptions(pattern: "a"), with: "aa")
        #expect(s.replacements == 1)
        #expect(try t.read("real.txt") == "aa\n")
    }

    @Test func symlinkOutsideProjectIsReportedNotWritten() throws {
        let project = try TempTree()
        let outside = try TempTree(["secret.txt": "old\n"])
        let link = project.url.appending(path: "ext.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.url.appending(path: "secret.txt"))
        let s = try SearchReplace.replaceFiles([link], options: SearchOptions(pattern: "old"), with: "new", roots: [project.url])
        #expect(s.replacements == 0)
        #expect(s.failures.count == 1)
        #expect(s.failures.first?.reason.contains("outside the project") == true)
        #expect(try outside.read("secret.txt") == "old\n")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
    }

    @Test func failuresDoNotStopTheBulkReplace() throws {
        let t = try TempTree(["a.txt": "x\n", "locked.txt": "x\n", "readonly.txt": "x\n", "z.txt": "x x\n"])
        let fm = FileManager.default
        let locked = t.url.appending(path: "locked.txt").path
        let readonly = t.url.appending(path: "readonly.txt").path
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readonly)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked)
            try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readonly)
        }
        let urls = ["a.txt", "locked.txt", "readonly.txt", "missing.txt", "z.txt"].map { t.url.appending(path: $0) }
        let s = try SearchReplace.replaceFiles(urls, options: SearchOptions(pattern: "x"), with: "y")
        #expect(s.replacements == 3)
        #expect(s.replacedFiles.map(\.url.lastPathComponent) == ["a.txt", "z.txt"])
        #expect(Set(s.failures.map(\.url.lastPathComponent)) == ["locked.txt", "readonly.txt", "missing.txt"])
        #expect(s.failures.first { $0.url.lastPathComponent == "readonly.txt" }?.reason == "is read-only")
        #expect(try t.read("z.txt") == "y y\n")
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readonly)
        #expect(try t.read("readonly.txt") == "x\n")
    }

    @Test func invalidPatternStillThrowsBeforeTouchingFiles() throws {
        let t = try TempTree(["a.txt": "x\n"])
        #expect(throws: SearchError.self) {
            try SearchReplace.replaceFiles([t.url.appending(path: "a.txt")], options: SearchOptions(pattern: "(", isRegex: true), with: "y")
        }
    }
}

@Suite struct ReplaceMatchesSearchTests {
    /// Cases where the old NSRegularExpression-only replace disagreed with search.
    static let cases: [(String, SearchOptions)] = [
        // Whole word next to a non-ASCII non-letter: search treats it as a word byte.
        ("foo— foo bar", SearchOptions(pattern: "foo", wholeWord: true)),
        ("éfoo foo", SearchOptions(pattern: "foo", wholeWord: true)),
        // Case-insensitive ASCII pattern vs non-ASCII case variants (KELVIN SIGN, long s).
        ("\u{212A}elvin kelvin", SearchOptions(pattern: "kelvin")),
        ("ſtop stop", SearchOptions(pattern: "stop")),
        // Anchors, CRLF, lone CR.
        ("foo\r\nfoo\rfoo\nxfoo", SearchOptions(pattern: "^foo", isRegex: true)),
        ("foo\r\nfoo\rfoo\nfoox", SearchOptions(pattern: "foo$", isRegex: true)),
        // Case-insensitive non-ASCII.
        ("ÄRGER ärger Ärger", SearchOptions(pattern: "ärger")),
        ("ÄRGER ärger", SearchOptions(pattern: "Ä", caseSensitive: true)),
        // Zero-length matches (#67): neither shown nor replaced.
        ("abc", SearchOptions(pattern: "x*", isRegex: true)),
        ("a\nb", SearchOptions(pattern: "^", isRegex: true)),
        ("ab12cd", SearchOptions(pattern: "\\d*", isRegex: true)),
    ]

    @Test func replaceCountEqualsSearchCount() throws {
        for (text, o) in Self.cases {
            let shown = try searchCount(text, o)
            let (_, replaced) = SearchReplace.replace(in: text, options: o, with: "#")
            #expect(shown == replaced, "\(o.pattern) in \(text.debugDescription): shown \(shown), replaced \(replaced)")
        }
    }

    @Test func specificOutcomes() {
        #expect(SearchReplace.replace(in: "foo— foo", options: SearchOptions(pattern: "foo", wholeWord: true), with: "X").text == "foo— X")
        #expect(SearchReplace.replace(in: "\u{212A}elvin kelvin", options: SearchOptions(pattern: "kelvin"), with: "X").text == "\u{212A}elvin X")
        #expect(SearchReplace.replace(in: "abc", options: SearchOptions(pattern: "x*", isRegex: true), with: "-") == ("abc", 0))
        #expect(SearchReplace.replace(in: "ÄRGER ärger", options: SearchOptions(pattern: "ärger"), with: "x").text == "x x")
    }

    @Test func diskReplaceMatchesSearchResults() throws {
        let t = try TempTree(["a.txt": "foo— foo\n\u{212A} k\n"])
        for o in [SearchOptions(pattern: "foo", wholeWord: true), SearchOptions(pattern: "k")] {
            let shown = try ProjectSearch(root: t.url, options: o).search().flatMap(\.matches).reduce(0) { $0 + $1.byteRanges.count }
            let s = try SearchReplace.replaceFiles([t.url.appending(path: "a.txt")], options: o, with: "foo")
            #expect(s.replacements == shown, "\(o.pattern)")
        }
    }

    @Test func templatesExpand() {
        let re = SearchOptions(pattern: "(\\w+)@(\\w+)", isRegex: true)
        #expect(SearchReplace.replace(in: "a@b c@d", options: re, with: "$2@$1").text == "b@a d@c")
        // Regex mode, plain-literal pattern (byte-level matcher): `$0` and `\$` still expand.
        #expect(SearchReplace.replace(in: "cat", options: SearchOptions(pattern: "cat", isRegex: true), with: "[$0] \\$").text == "[cat] $")
        // Literal mode: verbatim.
        #expect(SearchReplace.replace(in: "cat", options: SearchOptions(pattern: "cat"), with: "$0").text == "$0")
        // Lookbehind in a prefiltered and an unprefiltered regex.
        #expect(SearchReplace.replace(in: "$10 and 20", options: SearchOptions(pattern: "(?<=\\$)(\\d+)", isRegex: true), with: "<$1>").text == "$<10> and 20")
        // Non-ASCII literal needing ICU: replacement verbatim even with `$`.
        #expect(SearchReplace.replace(in: "Ä", options: SearchOptions(pattern: "ä"), with: "$1").text == "$1")
    }
}

@Suite struct RegexTemplateTests {
    @Test func lookbehindMatchExpandsInContext() throws {
        let re = try NSRegularExpression(pattern: "(?<=price: )(\\d+)(?= USD)")
        let text = Array("price: 42 USD, price: 7 USD".utf8)
        let matches = [7..<9, 22..<23]
        let out = RegexTemplate.expansions(regex: re, text: text, matches: matches, template: "[$1]")
        #expect(out == ["[42]", "[7]"])
    }

    @Test func anchorsAndWordBoundariesSeeContext() throws {
        let re = try NSRegularExpression(pattern: "\\b(o)$", options: [.anchorsMatchLines])
        let text = Array("é o\nxo".utf8)   // "o" at byte 3 is a match; the "o" of "xo" (byte 6) is not.
        #expect(RegexTemplate.expansions(regex: re, text: text, matches: [3..<4], template: "<$1>") == ["<o>"])
        #expect(RegexTemplate.expansions(regex: re, text: text, matches: [6..<7], template: "<$1>") == [nil])
    }
}
