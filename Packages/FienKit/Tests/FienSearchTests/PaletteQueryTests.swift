import Testing
@testable import FienSearch

@Suite struct PaletteQueryTests {
    @Test func commandTitlesMatchPlainWordQueries() {
        let titles = ["File: New File", "Terminal: Open Terminal", "Terminal: New Terminal", "Preferences: Settings"]
        for q in ["terminal", "Terminal", "term", "new term"] {
            let hits = FuzzyMatcher.rank(query: q, candidates: titles, limit: 10).map { titles[$0.index] }
            #expect(hits.contains("Terminal: New Terminal"), "query \(q) → \(hits)")
        }
        let open = FuzzyMatcher.rank(query: "open terminal", candidates: titles, limit: 10).map { titles[$0.index] }
        #expect(open.first == "Terminal: Open Terminal", "\(open)")
    }
}
