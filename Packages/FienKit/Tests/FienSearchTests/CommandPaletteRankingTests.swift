import Testing
@testable import FienSearch

/// Command palette ranking over Fien's real command titles (a snapshot of the palette list).
@Suite struct CommandPaletteRankingTests {
    static let titles = [
        "File: New File",
        "File: New Window",
        "File: Open…",
        "File: Open Folder…",
        "File: Add Folder to Project…",
        "File: Save",
        "File: Save As…",
        "File: Save All",
        "File: Close Tab",
        "File: Close Other Tabs",
        "File: Close All Tabs",
        "File: Close Window",
        "File: Reopen Closed Tab",
        "File: Revert File",
        "File: Reveal in Finder",
        "File: Reveal in Side Bar",
        "File: Copy File Path",
        "File: Copy Relative Path",
        "Preferences: Settings",
        "Preferences: Open settings.json",
        "Preferences: Open keymap.json",
        "Preferences: Key Bindings",
        "Language Servers: Manage…",
        "Preferences: Open Themes Folder",
        "Theme: Select or Browse Themes…",
        "Theme: Open Theme Gallery",
        "Preferences: Install ‘fien’ Command Line Tool",
        "Go: Command Palette",
        "Go: Goto Anything",
        "Go: Goto Symbol in File",
        "Go: Goto Symbol in Project",
        "Go: Goto Line",
        "Go: Jump Back",
        "Go: Jump Forward",
        "Go: Goto Definition",
        "Go: Find References",
        "View: Next Tab",
        "View: Previous Tab",
        "Selection: Quick Add Next",
        "Selection: Quick Skip Next",
        "Selection: Quick Find All",
        "Selection: Select All",
        "Selection: Expand Selection to Line",
        "Selection: Split Selection into Lines",
        "Selection: Add Cursor Above",
        "Selection: Add Cursor Below",
        "Selection: Single Selection",
        "Selection: Expand Selection to Brackets",
        "Go: Jump to Matching Bracket",
        "Selection: Expand Selection to Scope",
        "Selection: Expand Selection to Indentation",
        "Edit: Undo",
        "Edit: Redo",
        "Edit: Duplicate Line",
        "Edit: Delete Line",
        "Edit: Swap Line Up",
        "Edit: Swap Line Down",
        "Edit: Insert Line After",
        "Edit: Insert Line Before",
        "Edit: Join Lines",
        "Edit: Toggle Comment",
        "Edit: Toggle Block Comment",
        "Edit: Indent",
        "Edit: Unindent",
        "Convert Case: Upper Case",
        "Convert Case: Lower Case",
        "Convert Case: Title Case",
        "Convert Case: Swap Case",
        "Edit: Transpose",
        "Edit: Sort Lines",
        "Edit: Sort Lines (Case Sensitive)",
        "Edit: Reverse Lines",
        "Edit: Sort Lines, Remove Duplicates",
        "Edit: Delete to Line Start",
        "Edit: Delete to Line End",
        "Edit: Trim Trailing Whitespace",
        "Edit: Paste and Indent",
        "Edit: Trigger Completion",
        "Code Folding: Fold",
        "Code Folding: Unfold",
        "Code Folding: Unfold All",
        "Code Folding: Fold All",
        "Find: Find…",
        "Find: Replace…",
        "Find: Find Next",
        "Find: Find Previous",
        "Find: Use Selection for Find",
        "Find: Find in Files…",
        "Code: Rename Symbol…",
        "Code: Code Actions…",
        "Code: Format Document",
        "Code: Show Hover Info",
        "Code: Show Signature Help",
        "Code: Next Problem",
        "Code: Previous Problem",
        "Language Servers: Restart",
        "Language Servers: Show Log",
        "View: Toggle Side Bar",
        "View: Focus Side Bar",
        "Terminal: Open Terminal",
        "Terminal: New Terminal",
        "View: Toggle Problems",
        "View: Toggle Find in Files Panel",
        "View: Hide Panel",
        "Markdown: Toggle Preview",
        "Layout: Single",
        "Layout: Two Columns",
        "Layout: Three Columns",
        "Layout: Two Rows",
        "View: Split Editor Right",
        "View: Split Editor Down",
        "Font: Increase Size",
        "Font: Decrease Size",
        "Font: Reset Size",
        "View: Toggle Word Wrap",
        "View: Toggle Full Screen",
        "View: Set Syntax…",
        "File: Reopen with Encoding…",
        "File: Set Line Endings…",
        "View: Indentation…",
        "Indentation: Convert to Spaces",
        "Indentation: Convert to Tabs"
    ]

    func top(_ q: String, _ n: Int = 3) -> [String] {
        FuzzyMatcher.rankTitles(query: q, titles: Self.titles, limit: 300).prefix(n).map { Self.titles[$0.index] }
    }

    func all(_ q: String) -> [String] {
        FuzzyMatcher.rankTitles(query: q, titles: Self.titles, limit: 300).map { Self.titles[$0.index] }
    }

    @Test(arguments: [
        ("sort", "Edit: Sort Lines"),
        ("new file", "File: New File"),
        ("toggle side", "View: Toggle Side Bar"),
        ("cl tab", "File: Close Tab"),
        ("go to line", "Go: Goto Line"),
        ("selall", "Selection: Select All"),
        ("lower case", "Convert Case: Lower Case"),
        ("upper", "Convert Case: Upper Case"),
        ("comment", "Edit: Toggle Comment"),
        ("replace", "Find: Replace…"),
        ("rename", "Code: Rename Symbol…"),
        ("preview", "Markdown: Toggle Preview"),
        ("wrap", "View: Toggle Word Wrap"),
        ("spaces", "Indentation: Convert to Spaces"),
        ("settings", "Preferences: Settings"),
    ])
    func bestMatchComesFirst(_ q: String, _ expected: String) {
        #expect(top(q, 1) == [expected], "\(q) → \(top(q, 5))")
    }

    @Test func scatteredLettersInsideWordsAreDropped() {
        let r = all("sort")
        #expect(Array(r.prefix(3)) == ["Edit: Sort Lines", "Edit: Sort Lines (Case Sensitive)", "Edit: Sort Lines, Remove Duplicates"])
        #expect(!r.contains("File: Close Other Tabs"))
        #expect(!r.contains("View: Split Editor Right"))
        #expect(!all("dup").contains("Code: Show Signature Help"))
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
        #expect(try ww("sort", "Edit: Sort Lines"))
        #expect(try ww("tsb", "View: Toggle Side Bar"))
        #expect(try ww("gsym", "goToSymbol"))          // camelCase boundaries count as word starts
        #expect(try !ww("sort", "File: Close Other Tabs"))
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
