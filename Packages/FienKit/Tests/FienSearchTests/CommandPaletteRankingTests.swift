import Testing
@testable import FienSearch

/// Command palette ranking over Fien's real command titles (a snapshot of the palette list).
@Suite struct CommandPaletteRankingTests {
    static let titles = [
        "File: New file",
        "File: New window",
        "File: Open…",
        "File: Open folder…",
        "File: Add folder to project…",
        "File: Save",
        "File: Save as…",
        "File: Save all",
        "File: Close tab",
        "File: Close other tabs",
        "File: Close all tabs",
        "File: Close window",
        "File: Reopen closed tab",
        "File: Revert file",
        "File: Reveal in Finder",
        "File: Reveal in sidebar",
        "File: Copy file path",
        "File: Copy relative path",
        "Settings…",
        "Settings: Open settings.json",
        "Settings: Open keymap.json",
        "Settings: Key bindings",
        "Language servers: Manage",
        "Settings: Open themes folder",
        "Theme: Select or browse themes…",
        "Theme: Open theme gallery",
        "Settings: Install fien command-line tool",
        "Go: Command palette",
        "Go: Go to file…",
        "Go: Go to symbol in file…",
        "Go: Go to symbol in project…",
        "Go: Go to line…",
        "Go: Jump back",
        "Go: Jump forward",
        "Go: Go to definition",
        "Go: Find references",
        "View: Next tab",
        "View: Previous tab",
        "Selection: Quick add next",
        "Selection: Quick skip next",
        "Selection: Quick find all",
        "Selection: Select all",
        "Selection: Expand selection to line",
        "Selection: Split selection into lines",
        "Selection: Add cursor above",
        "Selection: Add cursor below",
        "Selection: Single selection",
        "Selection: Expand selection to brackets",
        "Go: Jump to matching bracket",
        "Selection: Expand selection to scope",
        "Selection: Expand selection to indentation",
        "Edit: Undo",
        "Edit: Redo",
        "Edit: Duplicate line",
        "Edit: Delete line",
        "Edit: Swap line up",
        "Edit: Swap line down",
        "Edit: Insert line after",
        "Edit: Insert line before",
        "Edit: Join lines",
        "Edit: Toggle comment",
        "Edit: Toggle block comment",
        "Edit: Indent",
        "Edit: Unindent",
        "Convert case: Uppercase",
        "Convert case: Lowercase",
        "Convert case: Title case",
        "Convert case: Swap case",
        "Edit: Transpose",
        "Edit: Sort lines",
        "Edit: Sort lines (case sensitive)",
        "Edit: Reverse lines",
        "Edit: Sort lines, remove duplicates",
        "Edit: Delete to line start",
        "Edit: Delete to line end",
        "Edit: Trim trailing whitespace",
        "Edit: Paste and indent",
        "Edit: Trigger completion",
        "Code folding: Fold",
        "Code folding: Unfold",
        "Code folding: Unfold all",
        "Code folding: Fold all",
        "Find: Find…",
        "Find: Replace…",
        "Find: Find next",
        "Find: Find previous",
        "Find: Use selection for find",
        "Find: Find in files…",
        "Code: Rename symbol…",
        "Code: Code actions…",
        "Code: Format document",
        "Code: Show hover info",
        "Code: Show signature help",
        "Code: Next problem",
        "Code: Previous problem",
        "Language servers: Restart",
        "Language servers: Show log",
        "Git: Show changes",
        "Git: Show files",
        "Git: Switch branch…",
        "Git: Create branch…",
        "Git: Fetch",
        "Git: Pull",
        "Git: Push",
        "Git: Open changes",
        "Git: File history…",
        "Diff: Toggle unified or side-by-side layout",
        "Git: Stage file",
        "Git: Unstage file",
        "View: Toggle sidebar",
        "View: Focus sidebar",
        "Terminal: Open terminal",
        "Terminal: New terminal",
        "View: Toggle problems",
        "View: Toggle find in files panel",
        "View: Hide panel",
        "Layout: Single",
        "Layout: Two columns",
        "Layout: Three columns",
        "Layout: Two rows",
        "View: Split editor right",
        "View: Split editor down",
        "Font: Increase size",
        "Font: Decrease size",
        "Font: Reset size",
        "View: Toggle word wrap",
        "View: Toggle full screen",
        "View: Set syntax…",
        "File: Reopen with encoding…",
        "File: Set line endings…",
        "View: Indentation…",
        "Indentation: Convert to spaces",
        "Indentation: Convert to tabs"
    ]

    func top(_ q: String, _ n: Int = 3) -> [String] {
        FuzzyMatcher.rankTitles(query: q, titles: Self.titles, limit: 300).prefix(n).map { Self.titles[$0.index] }
    }

    func all(_ q: String) -> [String] {
        FuzzyMatcher.rankTitles(query: q, titles: Self.titles, limit: 300).map { Self.titles[$0.index] }
    }

    @Test(arguments: [
        ("sort", "Edit: Sort lines"),
        ("new file", "File: New file"),
        ("toggle side", "View: Toggle sidebar"),
        ("cl tab", "File: Close tab"),
        ("go to line", "Go: Go to line…"),
        ("selall", "Selection: Select all"),
        ("lower", "Convert case: Lowercase"),
        ("upper", "Convert case: Uppercase"),
        ("comment", "Edit: Toggle comment"),
        ("replace", "Find: Replace…"),
        ("rename", "Code: Rename symbol…"),
        ("history", "Git: File history…"),
        ("wrap", "View: Toggle word wrap"),
        ("spaces", "Indentation: Convert to spaces"),
        ("settings", "Settings…"),
        // Sublime users type "goto"; the Go to commands must still come first.
        ("goto", "Go: Go to file…"),
        ("goto line", "Go: Go to line…"),
        ("goto def", "Go: Go to definition"),
        ("goto sym", "Go: Go to symbol in file…"),
    ])
    func bestMatchComesFirst(_ q: String, _ expected: String) {
        #expect(top(q, 1) == [expected], "\(q) → \(top(q, 5))")
    }

    @Test func scatteredLettersInsideWordsAreDropped() {
        let r = all("sort")
        #expect(Array(r.prefix(3)) == ["Edit: Sort lines", "Edit: Sort lines (case sensitive)", "Edit: Sort lines, remove duplicates"])
        #expect(!r.contains("File: Close other tabs"))
        #expect(!r.contains("View: Split editor right"))
        #expect(!all("dup").contains("Code: Show signature help"))
    }

    @Test func sloppyQueriesStillFindSomething() {
        // No word-wise match: fall back to plain fuzzy results instead of an empty list.
        #expect(!all("srtln").isEmpty)
    }

    @Test func emptyQueryListsEverythingInOrder() {
        #expect(all("") == Self.titles)
    }

    @Test func wordwiseRule() throws {
        func ww(_ q: String, _ c: String) throws -> Bool {
            let m = try #require(FuzzyMatcher.match(query: q, candidate: c))
            return FuzzyMatcher.isWordwise(m, in: c)
        }
        #expect(try ww("sort", "Edit: Sort lines"))
        #expect(try ww("tsi", "View: Toggle sidebar"))
        #expect(try ww("gsym", "goToSymbol"))          // camelCase boundaries count as word starts
        #expect(try !ww("sort", "File: Close other tabs"))
    }

    @Test func wordwiseMatchesBeyondTheLimitAreKept() {
        // Many scattered matches that outscore the one word-wise title must not push it out.
        var titles = (0..<50).map { "gxxxs\($0)" }
        titles.append("Go to the Symbol")
        // Precondition: plain fuzzy ranking puts it outside the top 5.
        let fuzzyTop = FuzzyMatcher.rank(query: "gs", candidates: titles, limit: 5).map { titles[$0.index] }
        #expect(!fuzzyTop.contains("Go to the Symbol"))
        let ranked = FuzzyMatcher.rankTitles(query: "gs", titles: titles, limit: 5)
        #expect(ranked.map { titles[$0.index] } == ["Go to the Symbol"])
        #expect(FuzzyMatcher.rankTitles(query: "x", titles: titles, limit: 5).count == 5)
    }
}
