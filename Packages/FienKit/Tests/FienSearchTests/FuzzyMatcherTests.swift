import Testing
@testable import FienSearch

@Suite struct FuzzyMatcherTests {
    @Test func subsequenceCaseInsensitive() {
        #expect(FuzzyMatcher.match(query: "FBR", candidate: "src/foo/bar.swift") != nil)
        #expect(FuzzyMatcher.match(query: "xyz", candidate: "src/foo/bar.swift") == nil)
        #expect(FuzzyMatcher.match(query: "barfoo", candidate: "src/foo/bar.swift") == nil)
    }

    @Test func indicesAreCharacterOffsets() throws {
        let m = try #require(FuzzyMatcher.match(query: "fbar", candidate: "src/foo/bar.swift"))
        #expect(m.matchedIndices == [4, 8, 9, 10])
        let u = try #require(FuzzyMatcher.match(query: "éb", candidate: "café/bé.txt"))
        let chars = Array("café/bé.txt")
        #expect(u.matchedIndices.map { chars[$0] } == ["é", "b"])
        #expect(u.matchedIndices == [3, 5])
    }

    @Test func spacesInQueryIgnored() {
        let a = FuzzyMatcher.match(query: "foo bar", candidate: "src/foo/bar.swift")
        let b = FuzzyMatcher.match(query: "foobar", candidate: "src/foo/bar.swift")
        #expect(a != nil && a == b)
    }

    @Test func emptyQueryReturnsFirstInOrder() {
        let r = FuzzyMatcher.rank(query: "  ", candidates: ["c", "b", "a"], limit: 2)
        #expect(r.map(\.index) == [0, 1])
    }

    @Test func fbarRanksFooBarSensibly() {
        let candidates = [
            "docs/fabricate_bar.md",
            "src/foo/bar.swift",
            "Fixtures/big/archive/rar.txt",
            "src/foobar.swift",
            "lib/f/b/a/r.c",
        ]
        let r = FuzzyMatcher.rank(query: "fbar", candidates: candidates, limit: 10)
        let order = r.map { candidates[$0.index] }
        #expect(order.first == "src/foo/bar.swift" || order.first == "src/foobar.swift")
        #expect(order.firstIndex(of: "src/foo/bar.swift")! < order.firstIndex(of: "Fixtures/big/archive/rar.txt")!)
        #expect(order.firstIndex(of: "src/foo/bar.swift")! < order.firstIndex(of: "docs/fabricate_bar.md")!)
    }

    @Test func basenamePreferred() {
        let candidates = ["bar/zzz/qq/x.swift", "src/bar.swift", "src/foo/abar.txt"]
        let r = FuzzyMatcher.rank(query: "bar", candidates: candidates, limit: 10)
        #expect(candidates[r[0].index] == "src/bar.swift")
    }

    @Test func exactBasenameBeatsLongerPath() {
        let candidates = ["Sources/App/ViewControllerHelpers.swift", "Sources/App/ViewController.swift", "Tests/ViewControllerTests.swift"]
        let r = FuzzyMatcher.rank(query: "viewcontroller", candidates: candidates, limit: 10)
        #expect(candidates[r[0].index] == "Sources/App/ViewController.swift")
    }

    @Test func boundaryBeatsMidWord() {
        let candidates = ["src/models/user.rb", "src/rumours.rb"]
        let r = FuzzyMatcher.rank(query: "mu", candidates: candidates, limit: 10)
        #expect(candidates[r[0].index] == "src/models/user.rb")
    }

    @Test func camelCase() {
        let candidates = ["src/something_view_coordinator.swift", "src/SomeViewController.swift", "src/savvyc.swift"]
        let r = FuzzyMatcher.rank(query: "svc", candidates: candidates, limit: 10)
        #expect(candidates[r[0].index] != "src/savvyc.swift" || r.count == 1)
        #expect(Set(r.prefix(2).map { candidates[$0.index] }) == ["src/something_view_coordinator.swift", "src/SomeViewController.swift"])
    }

    @Test func consecutiveBeatsScattered() {
        let candidates = ["a/c/t/i/o/n.txt", "action.txt"]
        let r = FuzzyMatcher.rank(query: "action", candidates: candidates, limit: 10)
        #expect(candidates[r[0].index] == "action.txt")
    }

    @Test func shorterWinsTies() {
        let r = FuzzyMatcher.rank(query: "main", candidates: ["src/deep/path/main.swift", "src/main.swift"], limit: 10)
        #expect(r[0].index == 1)
    }

    @Test func limitRespected() {
        let cands = (0..<10_000).map { "dir\($0 % 37)/file\($0).swift" }
        let r = FuzzyMatcher.rank(query: "f1", candidates: cands, limit: 25)
        #expect(r.count == 25)
        for i in 1..<r.count { #expect(r[i - 1].match.score >= r[i].match.score) }
        for x in r { #expect(FuzzyMatcher.match(query: "f1", candidate: cands[x.index]) == x.match) }
    }

    @Test func longCandidatesUseFallbackSafely() {
        let long = String(repeating: "ab/", count: 30_000) + "target.txt"
        let m = FuzzyMatcher.match(query: "target", candidate: long)
        #expect(m != nil)
        #expect(m!.matchedIndices.count == 6)
    }

    @Test func rankPerformance100k() {
        let words = ["src", "lib", "core", "view", "model", "controller", "util", "test", "net", "ui", "data", "store"]
        var cands: [String] = []
        cands.reserveCapacity(100_000)
        var x: UInt64 = 42
        for i in 0..<100_000 {
            var p = ""
            for _ in 0..<4 {
                x = x &* 6364136223846793005 &+ 1442695040888963407
                p += words[Int(x >> 33) % words.count] + "/"
            }
            cands.append(p + "File\(i).swift")
        }
        _ = FuzzyMatcher.rank(query: "vcf", candidates: cands, limit: 50)  // warm-up
        let clock = ContinuousClock()
        let d = clock.measure { _ = FuzzyMatcher.rank(query: "modctrlfile12", candidates: cands, limit: 50) }
        let d2 = clock.measure { _ = FuzzyMatcher.rank(query: "f", candidates: cands, limit: 50) }
        print("fuzzy rank 100k: long query \(d), 1-char query \(d2)")
        #if DEBUG
        // Unoptimized builds are ~100x slower; just guard against pathological behaviour.
        #expect(d < .seconds(20))
        #else
        #expect(d < .milliseconds(50))
        #expect(d2 < .milliseconds(50))
        #endif
    }
}
