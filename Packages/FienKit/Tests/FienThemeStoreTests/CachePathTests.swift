import Foundation
import Testing
@testable import FienTheme
@testable import FienThemeStore

/// Registry responses name the cache file, so hostile namespace/name/version values must be refused.
@Suite struct CachePathTests {
    private func registryJSON(namespace: String, name: String, version: String) -> [String: Any] {
        ["namespace": namespace, "name": name, "version": version,
         "files": ["download": "https://open-vsx.org/api/x/y/1.0.0/file/x.y-1.0.0.vsix"]]
    }

    private func entry(_ ns: String, _ name: String, _ version: String) -> CatalogEntry {
        CatalogEntry(namespace: ns, name: name, displayName: name, description: "", version: version,
                     downloads: 0, rating: nil, updated: nil, iconURL: nil,
                     downloadURL: URL(string: "https://open-vsx.org/x.vsix")!)
    }

    @Test func wellFormedEntriesAreAccepted() throws {
        let e = try #require(OpenVSXClient.entry(registryJSON(namespace: "dracula-theme", name: "theme-dracula", version: "2.25.1")))
        #expect(e.id == "dracula-theme.theme-dracula")
        let cache = URL(fileURLWithPath: "/tmp/fien-cache-test", isDirectory: true)
        let file = try ThemeStore.cacheFile(for: e, in: cache)
        #expect(file.path == "/tmp/fien-cache-test/dracula-theme.theme-dracula-2.25.1.vsix")
    }

    @Test func traversingRegistryValuesAreDropped() {
        let bad: [(String, String, String)] = [
            ("..", "x", "1.0.0"),
            ("a", "../../../../Library/LaunchAgents/evil", "1.0.0"),
            ("a", "b", "../../../evil"),
            ("a", "b", "1.0/../../x"),
            ("a/b", "c", "1.0.0"),
            ("a", "b", ""),
            (".hidden", "b", "1.0.0"),
            ("a", "b", "1.0.0\u{0}"),
        ]
        for (ns, name, v) in bad {
            #expect(OpenVSXClient.entry(registryJSON(namespace: ns, name: name, version: v)) == nil, "\(ns)/\(name)/\(v)")
            #expect(throws: StoreError.self, "\(ns)/\(name)/\(v)") {
                try ThemeStore.cacheFile(for: entry(ns, name, v), in: URL(fileURLWithPath: "/tmp/fien-cache-test"))
            }
        }
    }

    @Test func cacheFileStaysInsideTheCacheDirectory() throws {
        let cache = URL(fileURLWithPath: "/tmp/fien-cache-test/../fien-cache-2/", isDirectory: true)
        let file = try ThemeStore.cacheFile(for: entry("acme", "cool", "1.0.0-beta+5"), in: cache)
        #expect(file.deletingLastPathComponent().path == cache.standardizedFileURL.path)
        #expect(file.lastPathComponent == "acme.cool-1.0.0-beta+5.vsix")
    }
}
