import Foundation
import Testing
@testable import FienSearch

@Suite struct NestedRootsTests {
    @Test func nestedRootsReportEachFileOnce() throws {
        let t = try TempTree(["top.txt": "log\n", "web/app.txt": "log here\n"])
        let outer = t.url
        let inner = t.url.appending(path: "web")
        for roots in [[outer, inner], [inner, outer]] {
            let results = try MultiRootSearch(roots: roots, options: SearchOptions(pattern: "log")).search()
            let files = results.map { $0.url.standardizedFileURL.path(percentEncoded: false) }
            #expect(files.count == 2, "\(results.map(\.relativePath))")
            #expect(Set(files).count == files.count)
        }
    }

    @Test func nestedRootsStreamEachFileOnce() async throws {
        let t = try TempTree(["a.txt": "log\n", "web/b.txt": "log\n", "web/deep/c.txt": "log\n"])
        var paths: [String] = []
        for try await r in MultiRootSearch(roots: [t.url, t.url.appending(path: "web")], options: SearchOptions(pattern: "log")).run() {
            paths.append(r.url.lastPathComponent)
        }
        #expect(paths.sorted() == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func sameRootThroughSymlinkIsDeduplicated() throws {
        let t = try TempTree(["real/x.txt": "log\n"])
        let link = t.url.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: t.url.appending(path: "real"))
        let results = try MultiRootSearch(roots: [t.url.appending(path: "real"), link], options: SearchOptions(pattern: "log")).search()
        #expect(results.count == 1)
    }

    @Test func replaceAfterNestedSearchReplacesOnce() throws {
        let t = try TempTree(["web/app.js": "log(1)\nlog(2)\n"])
        let options = SearchOptions(pattern: "log")
        let found = try MultiRootSearch(roots: [t.url, t.url.appending(path: "web")], options: options).search()
        // Even if a caller passes duplicates, every file is replaced once.
        let urls = found.map(\.url) + found.map(\.url)
        let n = try SearchReplace.replaceInFiles(urls, options: options, with: "logger", skip: [])
        #expect(n == 2)
        #expect(try t.read("web/app.js") == "logger(1)\nlogger(2)\n")
    }

    @Test func deduplicatedDropsRepeatedFiles() throws {
        let t = try TempTree(["a.txt": "x\n"])
        let url = t.url.appending(path: "a.txt")
        let dup = t.url.appending(path: "sub/../a.txt")
        let r = [
            FileSearchResult(url: url, relativePath: "a.txt", matches: []),
            FileSearchResult(url: dup, relativePath: "root/a.txt", matches: []),
        ]
        #expect(MultiRootSearch.deduplicated(r).map(\.relativePath) == ["a.txt"])
    }
}

@Suite struct MultilineRegexTests {
    @Test func patternsThatCanMatchNewlineHaveNoLinePrefilter() {
        for p in ["foo\\nbar", "foo\\r\\nbar", "foo\\sbar", "foo\\Rbar", "foo\\vbar", "foo\\Wbar", "foo\\Dbar",
                  "foo[^x]bar", "foo[\\s]bar", "foo\\x0abar", "(?s)foo.bar", "foo[[:space:]]bar", "foo\nbar",
                  "foo(a\\sb)bar"] {
            #expect(CompiledMatcher.requiredLiteral(p) == nil, "\(p)")
        }
        // Still prefiltered: these can't span lines.
        #expect(CompiledMatcher.requiredLiteral("foo\\Sbar") == "foo")
        #expect(CompiledMatcher.requiredLiteral("foo.bar") == "foo")
        #expect(CompiledMatcher.requiredLiteral("foo\\dbar") == "foo")
    }

    @Test func regexAcrossLinesFindsMatch() throws {
        let t = try TempTree(["a.txt": "x\nfoo\nbar\ny\n", "b.txt": "foo bar\n"])
        for p in ["foo\\nbar", "foo\\sbar", "foo[^z]bar", "foo\\Rbar"] {
            let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: p, isRegex: true)).search()
            #expect(r.map(\.relativePath).contains("a.txt"), "\(p)")
            let a = try #require(r.first { $0.relativePath == "a.txt" })
            #expect(a.matches.first?.lineNumber == 1)
        }
    }
}

@Suite struct UTF16SearchTests {
    func utf16(_ s: String, bigEndian: Bool, bom: Bool) -> Data {
        var d = Data()
        if bom { d.append(contentsOf: bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]) }
        d.append(s.data(using: bigEndian ? .utf16BigEndian : .utf16LittleEndian)!)
        return d
    }

    @Test func utf16FilesAreSearched() throws {
        let t = try TempTree()
        try t.write("le-bom.txt", utf16("first\nsay héllo needle\n", bigEndian: false, bom: true))
        try t.write("be-bom.txt", utf16("needle\n", bigEndian: true, bom: true))
        try t.write("le-nobom.txt", utf16("aaa\nbbb needle\n", bigEndian: false, bom: false))
        try t.write("utf8.txt", Data("needle\n".utf8))
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle")).search()
        #expect(r.map(\.relativePath) == ["be-bom.txt", "le-bom.txt", "le-nobom.txt", "utf8.txt"])
        let le = try #require(r.first { $0.relativePath == "le-bom.txt" })
        #expect(le.isTranscodedUTF16)
        #expect(le.matches.count == 1)
        let m = le.matches[0]
        #expect(m.lineNumber == 1)
        #expect(m.lineText == "say héllo needle")
        #expect((m.lineText as NSString).substring(with: NSRange(m.utf16Ranges[0])) == "needle")
        // Byte offsets refer to the transcoded UTF-8 line ("é" is 2 bytes).
        #expect(m.byteRanges == [11..<17])
        let nobom = try #require(r.first { $0.relativePath == "le-nobom.txt" })
        #expect(nobom.isTranscodedUTF16 && nobom.matches[0].lineNumber == 1)
        #expect(r.first { $0.relativePath == "utf8.txt" }?.isTranscodedUTF16 == false)
    }

    @Test func utf16RegexSearch() throws {
        let t = try TempTree()
        try t.write("a.txt", utf16("one\nfoo123\n", bigEndian: false, bom: true))
        let r = try ProjectSearch(root: t.url, options: SearchOptions(pattern: "foo\\d+", isRegex: true)).search()
        #expect(r.count == 1)
        #expect(r.first?.matches.first?.lineText == "foo123")
    }

    @Test func binaryFilesAreStillSkipped() throws {
        let t = try TempTree()
        var bin = Data("needle".utf8)
        bin.append(contentsOf: [0, 1, 2, 0, 0, 0, 0xFF])
        bin.append(contentsOf: Array("needle".utf8))
        try t.write("bin.dat", bin)
        #expect(try ProjectSearch(root: t.url, options: SearchOptions(pattern: "needle")).search().isEmpty)
    }

    @Test func bulkReplaceLeavesUTF16FilesUntouched() throws {
        let t = try TempTree()
        let bom = utf16("needle\n", bigEndian: false, bom: true)
        let nobom = utf16("needle needle\n", bigEndian: false, bom: false)
        try t.write("a.txt", bom)
        try t.write("b.txt", nobom)
        let urls = [t.url.appending(path: "a.txt"), t.url.appending(path: "b.txt")]
        let n = try SearchReplace.replaceInFiles(urls, options: SearchOptions(pattern: "needle"), with: "pin", skip: [])
        #expect(n == 0)
        #expect(try Data(contentsOf: urls[0]) == bom)
        #expect(try Data(contentsOf: urls[1]) == nobom)
    }
}
