import Foundation
import Testing
import FienBuffer
@testable import FienSyntax

@MainActor @Suite struct HighlighterSafetyTests {
    @Test func smallEditWhileBackgroundParseRunsWaitsForIt() async throws {
        let h = try #require(SyntaxHighlighter(grammarName: "swift", buffer: TextBuffer("let a = 1\n")))
        h.syncParseLimit = 64   // anything larger parses in the background
        var reparsed = 0
        h.onReparse = { reparsed += 1 }
        h.reset(buffer: TextBuffer(String(repeating: "let value = 12345\n", count: 400)))
        // A small buffer arrives while that parse runs: it must not use the parser concurrently.
        h.reset(buffer: TextBuffer("func f() {}\n"))
        let deadline = Date().addingTimeInterval(5)
        while reparsed < 1 && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(50))
        // The latest text wins.
        let spans = h.highlights(in: 0..<12)
        #expect(spans.contains { $0.range == 0..<4 && $0.capture.hasPrefix("keyword") })
    }

    @Test func injectionsOutsideTheRequestedRangeDontCrash() throws {
        let text = "Intro\n\n```swift\nlet x = 1\n```\n"
        let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: TextBuffer(text)))
        // Ranges that end before, or start after, the fenced code's content.
        for r in [0..<1, 0..<7, 7..<10, 7..<16, 26..<30] {
            _ = h.highlights(in: r)
        }
        let inside = h.highlights(in: 16..<25)
        #expect(inside.contains { $0.capture.hasPrefix("keyword") })
    }
}
