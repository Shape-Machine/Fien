import Foundation
import Testing
@testable import FienSearch

@Suite struct MultiRootSearchTests {
    @Test func searchesEveryRootAndPrefixesFolderNames() throws {
        let a = try TempTree(["src/one.txt": "needle here\n"])
        let b = try TempTree(["lib/two.txt": "another needle\n", "skip.txt": "nothing\n"])
        let results = try MultiRootSearch(roots: [a.url, b.url], options: SearchOptions(pattern: "needle")).search()
        let paths = Set(results.map(\.relativePath))
        #expect(paths == [a.url.lastPathComponent + "/src/one.txt", b.url.lastPathComponent + "/lib/two.txt"])
    }

    @Test func singleRootKeepsPlainRelativePaths() throws {
        let a = try TempTree(["src/one.txt": "needle\n"])
        let results = try MultiRootSearch(roots: [a.url], options: SearchOptions(pattern: "needle")).search()
        #expect(results.map(\.relativePath) == ["src/one.txt"])
    }

    @Test func missingSecondaryRootIsSkipped() throws {
        let a = try TempTree(["x.txt": "needle\n"])
        let gone = a.url.deletingLastPathComponent().appending(path: "fien-missing-\(UUID().uuidString)")
        let results = try MultiRootSearch(roots: [a.url, gone], options: SearchOptions(pattern: "needle")).search()
        #expect(results.count == 1)
    }

    @Test func streamYieldsResultsFromAllRoots() async throws {
        let a = try TempTree(["a.txt": "needle\n"])
        let b = try TempTree(["b.txt": "needle\n"])
        var count = 0
        for try await _ in MultiRootSearch(roots: [a.url, b.url], options: SearchOptions(pattern: "needle")).run() { count += 1 }
        #expect(count == 2)
    }
}
