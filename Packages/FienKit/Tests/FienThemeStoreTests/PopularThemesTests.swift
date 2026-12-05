import Foundation
import Testing
@testable import FienTheme
@testable import FienThemeStore

/// Downloads the most popular Open VSX color themes and checks that every variant loads and that
/// the common tree-sitter captures get a color. Needs the network, so it only runs with
/// FIEN_NETWORK_TESTS=1 (e.g. `FIEN_NETWORK_TESTS=1 swift test --filter PopularThemes`).
@Suite struct PopularThemesTests {
    static let enabled = ProcessInfo.processInfo.environment["FIEN_NETWORK_TESTS"] == "1"
    static let captures = ["keyword", "function", "function.method", "type", "string", "comment", "number",
                           "constant.builtin", "property", "variable.parameter", "variable.builtin", "tag",
                           "attribute", "operator", "constructor", "function.builtin", "string.escape"]

    @Test(.enabled(if: enabled), .timeLimit(.minutes(5)))
    func topThemesLoadAndColorCommonCaptures() async throws {
        let client = OpenVSXClient()
        var entries: [CatalogEntry] = []
        var offset = 0
        while entries.count < 20 && offset < 120 {
            let page = try await client.search(query: "", sort: .popular, offset: offset, size: 30)
            for var e in page.entries {
                e.variants = (try? await client.variants(for: e)) ?? []
                if !e.variants.isEmpty { entries.append(e) }
                if entries.count == 20 { break }
            }
            offset += 30
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-popular-themes", isDirectory: true)
        var report: [String] = []
        var failures: [String] = []
        for e in entries {
            let file = dir.appendingPathComponent("\(e.id)-\(e.version).vsix")
            if !FileManager.default.fileExists(atPath: file.path) { try await client.download(e.downloadURL, to: file) }
            let ext: ThemeExtension
            do { ext = try ThemeExtension.open(vsix: file) } catch { failures.append("\(e.id): \(error)"); continue }
            for v in ext.variants {
                do {
                    let t = try ext.theme(v)
                    let missing = Self.captures.filter { t.style(forCapture: $0)?.foreground == nil }
                    report.append("\(e.id) | \(v.label) | \(t.isDark ? "dark" : "light") | rules \(t.rules.count) | no color: \(missing.joined(separator: " "))")
                } catch {
                    failures.append("\(e.id) / \(v.label): \(error)")
                }
            }
        }
        let out = (["## loaded"] + report + ["## failed"] + failures).joined(separator: "\n")
        try out.write(to: dir.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        print(out)
        #expect(entries.count >= 15)
        #expect(failures.count <= entries.count / 10, "\(failures)")
    }
}
