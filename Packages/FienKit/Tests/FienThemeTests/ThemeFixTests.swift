import Foundation
import Testing
@testable import FienTheme

private let red = ThemeColor(hex: "#FF0000")
private let green = ThemeColor(hex: "#00FF00")
private let blue = ThemeColor(hex: "#0000FF")
private let gray = ThemeColor(hex: "#808080")

/// TextMate scope selectors: comma = OR, space = descendant, `-` = exclusion, specificity ranking.
@Suite struct ScopeSelectorTests {
    private func matches(_ selector: String, _ stack: [String]) -> Bool {
        ScopeSelector.parse(selector)?.match(stack) != nil
    }

    @Test func prefixMatchingOnDotSegments() {
        #expect(matches("string", ["string.quoted.double"]))
        #expect(matches("string.quoted", ["string.quoted.double"]))
        #expect(!matches("string.quo", ["string.quoted.double"]))
        #expect(!matches("string.quoted.double.x", ["string.quoted.double"]))
    }

    @Test func descendantNeedsAncestorsInOrder() {
        #expect(matches("source.python string", ["source.python", "string.quoted"]))
        #expect(!matches("source.python string", ["source.swift", "string.quoted"]))
        #expect(!matches("source.python string", ["string.quoted"]))
        #expect(matches("source meta.tag entity", ["source.js", "meta.tag.jsx", "entity.name.tag"]))
        // Order matters.
        #expect(!matches("meta.tag source", ["source.js", "meta.tag"]))
        // Elements may skip intermediate scopes.
        #expect(matches("source entity", ["source.js", "meta.tag", "entity.name.tag"]))
    }

    @Test func exclusions() {
        #expect(matches("string - string.quoted", ["string.unquoted.heredoc"]))
        #expect(!matches("string - string.quoted", ["string.quoted.double"]))
        #expect(matches("source.js -comment", ["source.js", "string"]))
        #expect(!matches("source.js -comment", ["source.js", "comment.line"]))
        #expect(!matches("source -(comment | string)", ["source.js", "string.quoted"]))
        #expect(matches("source -(comment | string)", ["source.js", "keyword"]))
    }

    @Test func commaAndBarAreOr() {
        #expect(matches("comment, string", ["string.quoted"]))
        #expect(matches("comment | string", ["comment.line"]))
        #expect(!matches("comment, string", ["keyword"]))
        #expect(matches("(comment, string) - string.quoted", ["comment.block"]))
        #expect(!matches("(comment, string) - string.quoted", ["string.quoted"]))
    }

    @Test func anchorsAndChildCombinatorAreTolerated() {
        #expect(matches("L:source.python string", ["source.python", "string"]))
        #expect(matches("source.python > string", ["source.python", "string"]))
    }

    @Test func malformedOrHostileSelectorsDoNotParse() {
        #expect(ScopeSelector.parse("") == nil)
        #expect(ScopeSelector.parse("(a") == nil)
        #expect(ScopeSelector.parse("a)") == nil)
        #expect(ScopeSelector.parse(",") == nil)
        // Deep nesting is refused instead of overflowing the stack.
        #expect(ScopeSelector.parse(String(repeating: "(", count: 50_000) + "a" + String(repeating: ")", count: 50_000)) == nil)
        #expect(ScopeSelector.parse(String(repeating: "-", count: 50_000) + "a") == nil)
        #expect(ScopeSelector.parse("((a))") != nil)
    }

    @Test func deeperAndLongerMatchesWin() {
        let rules = [
            ThemeRule(scope: "source.python string", foreground: red),
            ThemeRule(scope: "string", foreground: green),   // later, but less specific
            ThemeRule(scope: "source", foreground: gray),
        ]
        // The descendant rule adds an ancestor match, so it beats the plain one.
        #expect(ScopeMatcher.style(forScopes: ["source.python", "string.quoted"], rules: rules)?.foreground == red)
        #expect(ScopeMatcher.style(forScopes: ["source.swift", "string.quoted"], rules: rules)?.foreground == green)
        // A match on the token's own scope beats one on the root only.
        #expect(ScopeMatcher.style(forScopes: ["source.swift", "keyword"], rules: rules)?.foreground == gray)
        // Longer element on the same scope wins over the ancestor bonus.
        let r2 = [
            ThemeRule(scope: "source string", foreground: red),
            ThemeRule(scope: "string.quoted", foreground: green),
        ]
        #expect(ScopeMatcher.style(forScopes: ["source.js", "string.quoted.double"], rules: r2)?.foreground == green)
        // Full tie: the later rule wins.
        let r3 = [ThemeRule(scope: "string", foreground: red), ThemeRule(scope: "string", foreground: green)]
        #expect(ScopeMatcher.style(forScopes: ["source.js", "string"], rules: r3)?.foreground == green)
    }

    @Test func exclusionRuleDoesNotLeakIntoExcludedScopes() {
        let rules = [ThemeRule(scope: "string - string.quoted", foreground: red)]
        #expect(ScopeMatcher.style(forScope: "string.quoted.double", rules: rules) == nil)
        #expect(ScopeMatcher.style(forScope: "string.unquoted", rules: rules)?.foreground == red)
    }

    @Test func languageSpecificRulesStayInTheirLanguage() {
        let t = Theme(name: "T", colors: [.background: ThemeColor(hex: "#000000")], rules: [
            ThemeRule(scope: "string", foreground: green),
            ThemeRule(scope: "source.python string, source.ruby string", foreground: red),
            ThemeRule(scope: "source.go keyword", foreground: blue),
            ThemeRule(scope: "source.js -comment", fontStyle: "bold"),
        ])
        #expect(t.style(forCapture: "string", languageID: "python")?.foreground == red)
        #expect(t.style(forCapture: "string", languageID: "ruby")?.foreground == red)
        #expect(t.style(forCapture: "string", languageID: "swift")?.foreground == green)
        #expect(t.style(forCapture: "string")?.foreground == green)
        #expect(t.style(forCapture: "keyword", languageID: "go")?.foreground == blue)
        #expect(t.style(forCapture: "keyword", languageID: "rust") == nil)
        #expect(t.style(forCapture: "keyword") == nil)
        #expect(t.style(forCapture: "keyword", languageID: "javascript")?.bold == true)
        #expect(t.style(forCapture: "comment", languageID: "javascript") == nil)
        // Memoized per language: repeated lookups agree.
        #expect(t.style(forCapture: "string", languageID: "python") == t.style(forCapture: "string", languageID: "python"))
        #expect(t.style(forCapture: "string", languageScope: "source.python")?.foreground == red)
    }

    @Test func languageScopes() {
        #expect(ScopeMatcher.languageScope(forLanguageID: "python") == "source.python")
        #expect(ScopeMatcher.languageScope(forLanguageID: "javascript") == "source.js")
        #expect(ScopeMatcher.languageScope(forLanguageID: "markdown") == "text.html.markdown")
        #expect(ScopeMatcher.languageScope(forLanguageID: "elixir") == "source.elixir")
        #expect(ScopeMatcher.languageScope(forLanguageID: "a b") == nil)
    }

    @Test func loadersKeepDescendantSelectors() throws {
        let json = ##"""
        { "colors": { "editor.background": "#000000" }, "tokenColors": [
          { "scope": "string", "settings": { "foreground": "#00FF00" } },
          { "scope": ["source.python string", "keyword - keyword.operator"], "settings": { "foreground": "#FF0000" } } ] }
        """##
        let t = try Theme.load(vscodeJSON: Data(json.utf8), fallbackName: "x")
        #expect(t.style(forCapture: "string")?.foreground == green)
        #expect(t.style(forCapture: "string", languageID: "python")?.foreground == red)
        #expect(t.style(forCapture: "string", languageID: "go")?.foreground == green)
        #expect(t.style(forCapture: "keyword.conditional")?.foreground == red)
        #expect(t.style(forCapture: "operator") == nil)
    }
}

/// Hostile and unusual Sublime color schemes.
@Suite struct SublimeColorHardeningTests {
    private func scheme(variables: [String: String], background: String) throws -> Theme {
        let root: [String: Any] = ["variables": variables, "globals": ["background": background, "foreground": "#FFFFFF"]]
        return try Theme.load(sublimeColorScheme: JSONSerialization.data(withJSONObject: root), fallbackName: "s")
    }

    @Test(.timeLimit(.minutes(1)))
    func exponentialVariableExpansionIsMemoized() throws {
        // Each level refers to the previous one 8 times: 8^14 expansions without memoization.
        var vars = ["v0": "#204060"]
        for i in 1...14 {
            let p = "var(v\(i - 1))"
            vars["v\(i)"] = "color(\(p) " + Array(repeating: "blend(\(p) 50%)", count: 7).joined(separator: " ") + ")"
        }
        let start = Date()
        let t = try scheme(variables: vars, background: "var(v14)")
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(t.background.hexString == "#204060")
    }

    @Test func cyclesResolveToNothing() throws {
        let c = SublimeColor(variables: ["a": "var(b)", "b": "color(var(a) alpha(0.5))", "self": "var(self)"])
        #expect(c.parse("var(a)") == nil)
        #expect(c.parse("var(self)") == nil)
        #expect(c.parse("var(missing)") == nil)
        #expect(c.parse("#FF0000") == red)
    }

    @Test func longVariableChainsAreCut() {
        var vars = ["v0": "#FF0000"]
        for i in 1...200 { vars["v\(i)"] = "var(v\(i - 1))" }
        let c = SublimeColor(variables: vars)
        #expect(c.parse("var(v5)") == red)
        #expect(c.parse("var(v200)") == nil)
    }

    @Test func deepColorNestingIsCut() {
        let c = SublimeColor(variables: [:])
        func nested(_ n: Int) -> String {
            String(repeating: "color(", count: n) + "#FF0000" + String(repeating: " alpha(1))", count: n)
        }
        #expect(c.parse(nested(5)) == red)
        #expect(c.parse(nested(200)) == nil)   // under the length cap: cut by the nesting limit
        #expect(c.parse(nested(100_000)) == nil)   // over the length cap: refused before parsing
        let blends = String(repeating: "color(#000000 blend(", count: 200) + "#FF0000"
        #expect(c.parse(blends) == nil)
    }

    @Test func deeplyNestedJSONDoesNotCrash() {
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        let data = Data(("{ \"variables\": {}, \"rules\": " + deep + " }").utf8)
        #expect(throws: (any Error).self) { try Theme.load(sublimeColorScheme: data, fallbackName: "x") }
    }

    @Test func percentagesInRGB() {
        let c = SublimeColor(variables: [:])
        #expect(c.parse("rgb(100%, 50%, 0%)") == ThemeColor(r: 1, g: 0.5, b: 0, a: 1))
        #expect(c.parse("rgba(255, 0, 0, 50%)") == ThemeColor(r: 1, g: 0, b: 0, a: 0.5))
        #expect(c.parse("rgba(255, 0, 0, 0.25)") == ThemeColor(r: 1, g: 0, b: 0, a: 0.25))
        #expect(c.parse("rgb(255 0 0 / 50%)") == ThemeColor(r: 1, g: 0, b: 0, a: 0.5))
        #expect(c.parse("rgb(0, 0, 255)") == blue)
        #expect(c.parse("hsla(0, 100%, 50%, 50%)") == ThemeColor(r: 1, g: 0, b: 0, a: 0.5))
    }
}

/// Importing, listing and reinstalling user themes.
@Suite struct ThemeLibraryFixTests {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("fien-theme-fix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func write(_ text: String, _ path: String, in dir: URL) throws {
        let u = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    private func visibleItems(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    @Test func importInlinesIncludedFiles() throws {
        let src = try tempDir(), themes = try tempDir()
        defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: themes) }
        try write(##"{ "type": "dark", "colors": { "editor.background": "#101010" }, "tokenColors": [ { "scope": "string", "settings": { "foreground": "#00FF00" } } ] }"##, "base/base.json", in: src)
        try write(##"[ { "scope": "comment", "settings": { "foreground": "#0000FF" } } ]"##, "tokens.json", in: src)
        try write(##"{ "name": "Child", "include": "./base/base.json", "tokenColors": "./tokens.json", "colors": { "editor.foreground": "#EEEEEE" } }"##, "child.json", in: src)
        let lib = ThemeLibrary(userThemesDirectory: themes)
        #expect(try lib.importTheme(from: src.appendingPathComponent("child.json")) == "Child")
        lib.reload()
        let t = try #require(lib.theme(named: "Child"))
        #expect(t.background.hexString == "#101010")
        #expect(t.foreground.hexString == "#EEEEEE")
        #expect(t.style(forCapture: "string")?.foreground == green)
        #expect(t.style(forCapture: "comment")?.foreground == blue)
        #expect(lib.loadErrors.isEmpty)
        #expect(visibleItems(themes) == ["child.json"])
        let stored = try String(contentsOf: themes.appendingPathComponent("child.json"), encoding: .utf8)
        #expect(!stored.contains("\"include\""))
    }

    @Test func importWithMissingIncludeFailsUpFront() throws {
        let src = try tempDir(), themes = try tempDir()
        defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: themes) }
        try write(##"{ "name": "Orphan", "include": "./gone.json", "colors": { "editor.background": "#000000" } }"##, "orphan.json", in: src)
        let lib = ThemeLibrary(userThemesDirectory: themes)
        #expect(throws: ThemeError.self) { try lib.importTheme(from: src.appendingPathComponent("orphan.json")) }
        #expect(visibleItems(themes).isEmpty)
        #expect(lib.theme(named: "Orphan") == nil)
    }

    @Test func duplicateNamesAreDisambiguated() throws {
        let themes = try tempDir()
        defer { try? FileManager.default.removeItem(at: themes) }
        try write(##"{ "name": "Dracula", "colors": { "editor.background": "#111111" } }"##, "a.json", in: themes)
        try write(##"{ "name": "Dracula", "colors": { "editor.background": "#222222" } }"##, "b.json", in: themes)
        try write(##"{ "name": "GitHub Dark Default", "colors": { "editor.background": "#333333" } }"##, "c.json", in: themes)
        let lib = ThemeLibrary(userThemesDirectory: themes)

        func makeExt(publisher: String, bg: String) throws -> ThemeExtension {
            let dir = try tempDir()
            try write(##"{ "name": "dracula", "publisher": "\##(publisher)", "version": "1.0.0", "contributes": { "themes": [ { "label": "Dracula", "uiTheme": "vs-dark", "path": "./t.json" } ] } }"##, "package.json", in: dir)
            try write(##"{ "colors": { "editor.background": "\##(bg)" } }"##, "t.json", in: dir)
            return try ThemeExtension.open(directory: dir)
        }
        try lib.install(try makeExt(publisher: "zeta", bg: "#444444"), source: "file")
        try lib.install(try makeExt(publisher: "alpha", bg: "#555555"), source: "file")

        let names = lib.availableThemeNames
        for n in ["Dracula", "Dracula (b.json)", "GitHub Dark Default (c.json)", "Dracula (zeta)", "Dracula (alpha)"] {
            #expect(names.contains(n), "\(n) in \(names)")
        }
        #expect(Set(names).count == names.count)
        #expect(lib.theme(named: "Dracula")?.background.hexString == "#111111")
        #expect(lib.theme(named: "Dracula (b.json)")?.background.hexString == "#222222")
        #expect(lib.theme(named: "GitHub Dark Default")?.isSameInstance(as: ThemeLibrary.builtInDark) == true)
        #expect(lib.theme(named: "Dracula (zeta)")?.background.hexString == "#444444")
        #expect(lib.theme(named: "Dracula (alpha)")?.background.hexString == "#555555")
        #expect(lib.themeNames(inPackage: "alpha.dracula") == ["Dracula (alpha)"])
        #expect(lib.themes(inPackage: "zeta.dracula").map(\.background.hexString) == ["#444444"])
        #expect(lib.looseThemeFiles.map(\.name).sorted() == ["Dracula", "Dracula (b.json)", "GitHub Dark Default (c.json)"])
        // Disambiguated themes are stable across rescans.
        let a = try #require(lib.theme(named: "Dracula (alpha)"))
        lib.reload()
        #expect(lib.theme(named: "Dracula (alpha)")?.isSameInstance(as: a) == true)
    }

    @Test func reinstallSwapsInTheNewCopy() throws {
        let themes = try tempDir()
        defer { try? FileManager.default.removeItem(at: themes) }
        let lib = ThemeLibrary(userThemesDirectory: themes)
        func makeExt(version: String, bg: String) throws -> ThemeExtension {
            let dir = try tempDir()
            try write(##"{ "name": "x", "publisher": "acme", "version": "\##(version)", "contributes": { "themes": [ { "label": "X", "path": "./t.json" } ] } }"##, "package.json", in: dir)
            try write(##"{ "colors": { "editor.background": "\##(bg)" } }"##, "t.json", in: dir)
            return try ThemeExtension.open(directory: dir)
        }
        try lib.install(try makeExt(version: "1.0.0", bg: "#111111"), source: "file")
        #expect(lib.theme(named: "X")?.background.hexString == "#111111")
        try lib.install(try makeExt(version: "2.0.0", bg: "#222222"), source: "file")
        #expect(lib.installedPackages.map(\.version) == ["2.0.0"])
        #expect(lib.theme(named: "X")?.background.hexString == "#222222")
        // No staging or old copies are left behind.
        #expect(visibleItems(themes) == ["acme.x"])
    }

    @Test func swapInReplacesAnExistingFolder() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("old", "pkg/file", in: root)
        try write("new", "staging/file", in: root)
        try ThemeLibrary.swapIn(root.appendingPathComponent("staging"), at: root.appendingPathComponent("pkg"))
        #expect(try String(contentsOf: root.appendingPathComponent("pkg/file"), encoding: .utf8) == "new")
        // The old copy is left at the staging path for the caller to delete.
        #expect(try String(contentsOf: root.appendingPathComponent("staging/file"), encoding: .utf8) == "old")
        // Fresh install: plain move.
        try write("fresh", "s2/file", in: root)
        try ThemeLibrary.swapIn(root.appendingPathComponent("s2"), at: root.appendingPathComponent("pkg2"))
        #expect(try String(contentsOf: root.appendingPathComponent("pkg2/file"), encoding: .utf8) == "fresh")
    }

    @Test func reloadKeepsTheParseCache() throws {
        let themes = try tempDir()
        defer { try? FileManager.default.removeItem(at: themes) }
        try write(##"{ "name": "Keep", "colors": { "editor.background": "#111111" } }"##, "k.json", in: themes)
        let lib = ThemeLibrary(userThemesDirectory: themes)
        let first = try #require(lib.theme(named: "Keep"))
        lib.reload()
        #expect(lib.theme(named: "Keep")?.isSameInstance(as: first) == true)
        // An edit on disk is still picked up.
        Thread.sleep(forTimeInterval: 0.01)
        try write(##"{ "name": "Keep", "colors": { "editor.background": "#222222" } }"##, "k.json", in: themes)
        lib.reload()
        #expect(lib.theme(named: "Keep")?.background.hexString == "#222222")
    }
}
