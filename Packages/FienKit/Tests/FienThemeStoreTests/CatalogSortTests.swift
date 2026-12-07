import Testing
@testable import FienThemeStore

@Suite struct CatalogSortTests {
    /// Open VSX answers HTTP 400 for any other `sortBy` (it rejected the old "averageRating").
    @Test(arguments: CatalogSort.allCases)
    func sortValueIsOneTheAPIAccepts(_ sort: CatalogSort) {
        #expect(["relevance", "timestamp", "rating", "downloadCount"].contains(sort.apiValue))
    }
}
