import Foundation
import Testing
@testable import FienTheme

@Suite struct ThemeColorTests {
    @Test func parsesHexForms() {
        #expect(ThemeColor.parse("#fff") == ThemeColor(r: 1, g: 1, b: 1, a: 1))
        #expect(ThemeColor.parse("#0000") == ThemeColor(r: 0, g: 0, b: 0, a: 0))
        let c = ThemeColor(hex: "#336699")
        #expect(abs(c.r - 0.2) < 0.001 && abs(c.g - 0.4) < 0.001 && abs(c.b - 0.6) < 0.001 && c.a == 1)
        let d = ThemeColor(hex: "FF000080")
        #expect(d.r == 1 && abs(d.a - 128.0 / 255) < 0.001)
        #expect(ThemeColor.parse("#12345") == nil)
        #expect(ThemeColor.parse("#GGGGGG") == nil)
        #expect(ThemeColor(hex: "nonsense") == ThemeColor(r: 1, g: 0, b: 1))
        #expect(ThemeColor(hex: "#1b1e24").hexString == "#1B1E24")
        #expect(ThemeColor(hex: "#1b1e2480").hexString == "#1B1E2480")
    }

    @Test func blendsAndAlpha() {
        let white = ThemeColor(hex: "#FFFFFF"), black = ThemeColor(hex: "#000000")
        let half = white.withAlpha(0.5).blended(over: black)
        #expect(abs(half.r - 0.5) < 0.001 && half.a == 1)
        #expect(white.blended(over: black) == white)
        #expect(white.luminance > 0.99 && black.luminance < 0.01)
        _ = half.cgColor
        _ = half.nsColor
    }
}

@Suite struct ScopeMatchingTests {
    @Test func prefixMatchingAndSpecificity() {
        #expect(ScopeMatcher.matchScore(selector: "keyword", scope: "keyword.control.import") == 1)
        #expect(ScopeMatcher.matchScore(selector: "keyword.control", scope: "keyword.control.import") == 2)
        #expect(ScopeMatcher.matchScore(selector: "keyword.con", scope: "keyword.control") == nil)
        #expect(ScopeMatcher.matchScore(selector: "keyword.control.import", scope: "keyword.control") == nil)
    }

    @Test func selectorListParsing() {
        #expect(ScopeMatcher.parseSelectorList("string, comment") == ["string", "comment"])
        // Descendant selectors and exclusions are kept whole (no longer flattened to their last element).
        #expect(ScopeMatcher.parseSelectorList("source.js meta.tag entity.name.tag") == ["source.js meta.tag entity.name.tag"])
        #expect(ScopeMatcher.parseSelectorList("source -comment") == ["source -comment"])
        #expect(ScopeMatcher.parseSelectorList("text.html.markdown markup.heading - meta.x, string") == ["text.html.markdown markup.heading - meta.x", "string"])
        #expect(ScopeMatcher.parseSelectorList("(a, b) c, d") == ["(a, b) c", "d"])
        #expect(ScopeMatcher.parseSelectorList(" , ((x") == [])
    }

    @Test func longerPrefixWinsLaterWinsTies() {
        let rules = [
            ThemeRule(scope: "keyword", foreground: ThemeColor(hex: "#111111")),
            ThemeRule(scope: "keyword.control", foreground: ThemeColor(hex: "#222222")),
            ThemeRule(scope: "keyword", foreground: ThemeColor(hex: "#333333"), fontStyle: "bold"),
        ]
        let s = ScopeMatcher.style(forScope: "keyword.control.if", rules: rules)
        #expect(s?.foreground == ThemeColor(hex: "#222222"))
        #expect(s?.bold == true) // font style merged from a less specific rule
        #expect(ScopeMatcher.style(forScope: "keyword.other", rules: rules)?.foreground == ThemeColor(hex: "#333333"))
        #expect(ScopeMatcher.style(forScope: "string", rules: rules) == nil)
    }

    @Test func captureFallbackToPrefix() {
        #expect(CaptureScopes.scopes(forCapture: "function.method.call.extra") == CaptureScopes.scopes(forCapture: "function.method.call"))
        #expect(CaptureScopes.scopes(forCapture: "function.whatever") == CaptureScopes.scopes(forCapture: "function"))
        #expect(CaptureScopes.scopes(forCapture: "@string") == ["string"])
        #expect(CaptureScopes.scopes(forCapture: "spell").isEmpty)
        #expect(CaptureScopes.scopes(forCapture: "totally.unknown").isEmpty)
        #expect(CaptureScopes.scopes(forCapture: "keyword.control.import").first == "keyword.control.import")
        #expect(CaptureScopes.scopes(forCapture: "markup.heading.1").first == "markup.heading.1")
    }
}

@Suite struct ThemeLoadingTests {
    static let vscode = """
    {
      // A comment
      "name": "Test VS",
      "type": "dark",
      "colors": {
        "editor.background": "#101010",
        "editor.foreground": "#E0E0E0",
        "editorCursor.foreground": "#FF0000",
        "editor.findMatchBackground": "#00FF00",
        "editor.findMatchHighlightBackground": "#0000FF",
        "editorIndentGuide.background": "#202020",
        "gitDecoration.modifiedResourceForeground": "#ABCDEF", /* trailing comma next */
      },
      "semanticTokenColors": { "variable": "#FFFFFF" },
      "tokenColors": [
        { "settings": { "foreground": "#E0E0E0", "background": "#101010" } },
        { "scope": "keyword", "settings": { "foreground": "#C678DD" } },
        { "scope": ["entity.name.function", "support.function"], "settings": { "foreground": "#61AFEF", "fontStyle": "italic bold" } },
        { "scope": "support.function", "settings": { "foreground": "#56B6C2" } },
        { "scope": "storage.type", "settings": { "foreground": "#E5C07B" } },
        { "scope": "comment, punctuation.definition.comment", "settings": { "foreground": "#5C6370", "fontStyle": "italic" } },
        { "scope": "variable.other.property", "settings": { "foreground": "#E06C75" } },
        { "scope": "markup.heading", "settings": { "fontStyle": "bold underline" } },
      ],
    }
    """

    @Test func loadsVSCodeTheme() throws {
        let t = try Theme.load(vscodeJSON: Data(Self.vscode.utf8), fallbackName: "fallback")
        #expect(t.name == "Test VS")
        #expect(t.isDark)
        #expect(t.background == ThemeColor(hex: "#101010"))
        #expect(t.caret == ThemeColor(hex: "#FF0000"))
        #expect(t.findMatchActive == ThemeColor(hex: "#00FF00"))
        #expect(t.findMatch == ThemeColor(hex: "#0000FF"))
        #expect(t.indentGuide == ThemeColor(hex: "#202020"))
        #expect(t.gitModified == ThemeColor(hex: "#ABCDEF"))
        // Derived fallbacks exist.
        #expect(t.gutterBackground == t.background)
        #expect(t.selection != t.background)

        #expect(t.style(forCapture: "keyword")?.foreground == ThemeColor(hex: "#C678DD"))
        let fn = t.style(forCapture: "function")
        #expect(fn?.foreground == ThemeColor(hex: "#61AFEF"))
        #expect(fn?.italic == true && fn?.bold == true)
        #expect(t.style(forCapture: "function.builtin")?.foreground == ThemeColor(hex: "#56B6C2"))
        #expect(t.style(forCapture: "function.method.call")?.foreground == ThemeColor(hex: "#61AFEF"))
        // type → entity.name.type (none) → support.type (none) → storage.type
        #expect(t.style(forCapture: "type")?.foreground == ThemeColor(hex: "#E5C07B"))
        #expect(t.style(forCapture: "comment.documentation")?.italic == true)
        #expect(t.style(forCapture: "property")?.foreground == ThemeColor(hex: "#E06C75"))
        let h = t.style(forCapture: "text.title")
        #expect(h?.bold == true && h?.underline == true && h?.foreground == nil)
        // Plain variables stay default unless a rule targets `variable`.
        #expect(t.style(forCapture: "variable") == nil)
        #expect(t.style(forCapture: "spell") == nil)
        // Cached lookups are stable.
        #expect(t.style(forCapture: "keyword") == t.style(forCapture: "keyword"))
    }

    @Test func variableRuleAppliesWhenExplicit() throws {
        let json = ##"{ "colors": { "editor.background": "#ffffff" }, "tokenColors": [ { "scope": "variable", "settings": { "foreground": "#123456" } }, { "scope": "support.variable.property", "settings": { "foreground": "#654321" } } ] }"##
        let t = try Theme.load(vscodeJSON: Data(json.utf8), fallbackName: "Light Guess")
        #expect(t.name == "Light Guess")
        #expect(!t.isDark) // inferred from luminance
        #expect(t.style(forCapture: "variable")?.foreground == ThemeColor(hex: "#123456"))
        // Strong match on a lower-priority candidate beats a weak generic `variable` match.
        #expect(t.style(forCapture: "property")?.foreground == ThemeColor(hex: "#654321"))
        // Weak match is still used when nothing better exists.
        #expect(t.style(forCapture: "variable.parameter")?.foreground == ThemeColor(hex: "#123456"))
    }

    @Test func rejectsGarbage() {
        #expect(throws: ThemeError.self) { try Theme.load(vscodeJSON: Data("not json".utf8), fallbackName: "x") }
        #expect(throws: ThemeError.self) { try Theme.load(vscodeJSON: Data("{}".utf8), fallbackName: "x") }
        #expect(throws: ThemeError.self) { try Theme.load(tmTheme: Data("<plist>".utf8), fallbackName: "x") }
    }

    static let tmTheme = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>name</key><string>Tiny TM</string>
      <key>settings</key>
      <array>
        <dict>
          <key>settings</key>
          <dict>
            <key>background</key><string>#FAFAFA</string>
            <key>foreground</key><string>#333333</string>
            <key>caret</key><string>#0000FF</string>
            <key>selection</key><string>#CCE0FF</string>
            <key>lineHighlight</key><string>#F0F0F0</string>
            <key>invisibles</key><string>#DDDDDD</string>
            <key>gutterForeground</key><string>#999999</string>
            <key>findHighlight</key><string>#FFE79280</string>
          </dict>
        </dict>
        <dict>
          <key>name</key><string>Comment</string>
          <key>scope</key><string>comment</string>
          <key>settings</key><dict><key>foreground</key><string>#A0A1A7</string><key>fontStyle</key><string>italic</string></dict>
        </dict>
        <dict>
          <key>scope</key><string>string, constant.character.escape</string>
          <key>settings</key><dict><key>foreground</key><string>#50A14F</string></dict>
        </dict>
        <dict>
          <key>scope</key><string>constant.character.escape</string>
          <key>settings</key><dict><key>foreground</key><string>#0184BC</string></dict>
        </dict>
        <dict>
          <key>scope</key><string>source.js entity.name.tag</string>
          <key>settings</key><dict><key>foreground</key><string>#E45649</string></dict>
        </dict>
      </array>
    </dict>
    </plist>
    """

    @Test func loadsTmTheme() throws {
        let t = try Theme.load(tmTheme: Data(Self.tmTheme.utf8), fallbackName: "fb")
        #expect(t.name == "Tiny TM")
        #expect(!t.isDark)
        #expect(t.background == ThemeColor(hex: "#FAFAFA"))
        #expect(t.caret == ThemeColor(hex: "#0000FF"))
        #expect(t.whitespace == ThemeColor(hex: "#DDDDDD"))
        #expect(t.gutterForeground == ThemeColor(hex: "#999999"))
        #expect(t.findMatch == ThemeColor(hex: "#FFE79280"))
        #expect(t.style(forCapture: "comment")?.italic == true)
        #expect(t.style(forCapture: "string")?.foreground == ThemeColor(hex: "#50A14F"))
        #expect(t.style(forCapture: "string.escape")?.foreground == ThemeColor(hex: "#0184BC"))
        // `source.js entity.name.tag` applies to JavaScript only.
        #expect(t.style(forCapture: "tag", languageID: "javascript")?.foreground == ThemeColor(hex: "#E45649"))
        #expect(t.style(forCapture: "tag", languageID: "html")?.foreground == nil)
        #expect(t.style(forCapture: "tag")?.foreground == nil)
    }
}

@Suite struct BuiltInThemeTests {
    @Test(arguments: [ThemeLibrary.builtInDark, ThemeLibrary.builtInLight])
    func builtInsAreComplete(_ t: Theme) {
        #expect(t.rules.count > 20)
        for key in ThemeColorKey.allCases {
            #expect(t.color(key).a > 0, "\(t.name) \(key)")
        }
        #expect(t.background.a == 1)
        let core = ["keyword", "string", "comment", "function", "type", "number", "constant.builtin",
                    "property", "tag", "attribute", "operator", "punctuation.bracket", "string.escape",
                    "variable.builtin", "text.title", "text.uri", "function.method", "keyword.return"]
        let missing = core.filter { t.style(forCapture: $0) == nil }
        #expect(missing.count <= 1, "\(t.name) missing \(missing)")
        // The common token colors keep reasonable contrast with the background. (GitHub's themes have a
        // few deliberately faint rules, e.g. for ignored markup, so only the common captures are checked.)
        for capture in core {
            guard let fg = t.style(forCapture: capture)?.foreground else { continue }
            let l1 = max(fg.luminance, t.background.luminance), l2 = min(fg.luminance, t.background.luminance)
            #expect((l1 + 0.05) / (l2 + 0.05) >= 3.5, "\(t.name) \(capture) contrast")
        }
    }

    @Test func darkAndLightFlags() {
        #expect(ThemeLibrary.builtInDark.isDark)
        #expect(!ThemeLibrary.builtInLight.isDark)
        #expect(ThemeLibrary.builtInDark.name == "GitHub Dark Default")
        #expect(ThemeLibrary.builtInLight.name == "GitHub Light Default")
    }

    @Test func builtInsDefineInterfaceColors() {
        // The window chrome (sidebar, tabs, status bar, palette) takes these from the theme.
        let needed: [WorkbenchColor] = [.sidebarBackground, .sidebarForeground, .activeTabBackground, .inactiveTabBackground,
                                        .tabBarBackground, .statusBarBackground, .statusBarForeground, .border,
                                        .listActiveSelectionBackground, .listHoverBackground, .widgetBackground]
        for t in ThemeLibrary.builtInThemes {
            for w in needed { #expect(t.workbench[w] != nil, "\(t.name) \(w)") }
        }
        #expect(ThemeLibrary.builtInDark.workbench[.sidebarBackground] == ThemeColor(hex: "#010409"))
        #expect(ThemeLibrary.builtInLight.background == ThemeColor(hex: "#ffffff"))
    }

    @Test func legacyFienNamesMapToGitHub() {
        let lib = ThemeLibrary(userThemesDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("fien-none-\(UUID())"))
        #expect(lib.theme(named: "Fien Dark")?.name == "GitHub Dark Default")
        #expect(lib.theme(named: "Fien Light")?.name == "GitHub Light Default")
        #expect(!lib.availableThemeNames.contains("Fien Dark"))
    }

    @Test func sameInstance() {
        let a = ThemeLibrary.builtInDark, b = ThemeLibrary.builtInDark
        #expect(a.isSameInstance(as: b))
        #expect(!a.isSameInstance(as: ThemeLibrary.builtInLight))
        #expect(!a.isSameInstance(as: a.renamed("Other")))
    }

    @Test func workbenchColorsFromVSCodeJSON() throws {
        let json = ##"{"name":"W","type":"dark","colors":{"editor.background":"#101010","sideBar.background":"#202020","tab.inactiveBackground":"#303030"},"tokenColors":[]}"##
        let t = try Theme.load(vscodeJSON: Data(json.utf8), fallbackName: "W")
        #expect(t.workbench[.sidebarBackground] == ThemeColor(hex: "#202020"))
        #expect(t.workbench[.tabBarBackground] == ThemeColor(hex: "#303030"))  // falls back to tab.inactiveBackground
        #expect(t.workbench[.statusBarBackground] == nil)
        #expect(t.renamed("X").workbench == t.workbench)
    }
}

@Suite struct ThemeLibraryTests {
    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fien-theme-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func importAndList() throws {
        let src = try tempDir(), dst = try tempDir().appendingPathComponent("Themes")
        let lib = ThemeLibrary(userThemesDirectory: dst)
        #expect(lib.availableThemeNames == ["GitHub Dark Default", "GitHub Light Default"])
        #expect(lib.theme(named: "GitHub Dark Default") != nil)
        #expect(lib.theme(named: "Nope") == nil)

        let jsonURL = src.appendingPathComponent("test-color-theme.json")
        try Data(ThemeLoadingTests.vscode.utf8).write(to: jsonURL)
        let tmURL = src.appendingPathComponent("Tiny.tmTheme")
        try Data(ThemeLoadingTests.tmTheme.utf8).write(to: tmURL)
        let bad = src.appendingPathComponent("bad.json")
        try Data("{ nope".utf8).write(to: bad)

        #expect(try lib.importTheme(from: jsonURL) == "Test VS")
        #expect(try lib.importTheme(from: tmURL) == "Tiny TM")
        #expect(throws: (any Error).self) { try lib.importTheme(from: bad) }
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("Tiny.tmTheme").path))
        #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("bad.json").path))

        #expect(lib.availableThemeNames == ["GitHub Dark Default", "GitHub Light Default", "Test VS", "Tiny TM"])
        #expect(lib.theme(named: "Tiny TM")?.caret == ThemeColor(hex: "#0000FF"))

        // A broken file dropped in manually is skipped and reported (after the scan cache expires).
        try Data("garbage".utf8).write(to: dst.appendingPathComponent("broken.json"))
        lib.reload()
        #expect(lib.availableThemeNames.count == 4)
        #expect(lib.loadErrors["broken.json"] != nil)
    }

    @Test func prewarmParsesUserThemesOffTheCaller() async throws {
        // Settings prewarms the user themes so its first theme picker doesn't decode every file
        // on the main thread.
        let src = try tempDir(), dst = try tempDir().appendingPathComponent("Themes")
        let lib = ThemeLibrary(userThemesDirectory: dst)
        let jsonURL = src.appendingPathComponent("test-color-theme.json")
        try Data(ThemeLoadingTests.vscode.utf8).write(to: jsonURL)
        try lib.importTheme(from: jsonURL)
        lib.reload()
        lib.scanInterval = 60
        let before = lib.scanCount
        lib.prewarm()
        for _ in 0..<200 where lib.scanCount == before { try await Task.sleep(for: .milliseconds(10)) }
        #expect(lib.scanCount == before + 1)
        #expect(lib.availableThemeNames.contains("Test VS"))
        #expect(lib.scanCount == before + 1)
    }

    @Test func lookupsReuseOneFolderScan() throws {
        // Theme lookups run on every settings change, palette arrow key and gallery render: they must
        // not list the folder and decode every manifest each time.
        let src = try tempDir(), dst = try tempDir().appendingPathComponent("Themes")
        let lib = ThemeLibrary(userThemesDirectory: dst)
        let jsonURL = src.appendingPathComponent("test-color-theme.json")
        try Data(ThemeLoadingTests.vscode.utf8).write(to: jsonURL)
        try lib.importTheme(from: jsonURL)
        let before = lib.scanCount
        for _ in 0..<50 { _ = lib.theme(named: "Test VS"); _ = lib.availableThemeNames }
        #expect(lib.scanCount == before + 1)
        // Importing or reloading invalidates it.
        lib.reload()
        #expect(lib.theme(named: "Test VS") != nil)
        #expect(lib.scanCount == before + 2)
        // Changes made behind its back show up once the interval passes.
        lib.scanInterval = 0
        try FileManager.default.removeItem(at: dst.appendingPathComponent("test-color-theme.json"))
        #expect(lib.theme(named: "Test VS") == nil)
    }

    @Test func concurrentStyleLookups() async {
        let theme = ThemeLibrary.builtInDark
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<16 {
                group.addTask {
                    for c in ["keyword", "string", "function.method", "type", "comment"] {
                        _ = theme.style(forCapture: c + (i % 2 == 0 ? "" : ".x"))
                    }
                }
            }
        }
        #expect(theme.style(forCapture: "keyword") != nil)
    }
}

@Suite struct InterfacePaletteTests {
    @Test func gitHubThemesUseTheirWorkbenchColors() throws {
        let lib = ThemeLibrary(userThemesDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("fien-pal-\(UUID())"))
        for name in [ThemeLibrary.builtInDarkName, ThemeLibrary.builtInLightName] {
            let t = try #require(lib.theme(named: name))
            let p = InterfacePalette(t)
            #expect(p.sidebar == t.workbench[.sidebarBackground])
            #expect(p.tabBar == t.workbench[.tabBarBackground])
            #expect(p.activeTab == t.workbench[.activeTabBackground])
            #expect(p.inactiveTabForeground == t.workbench[.inactiveTabForeground])
            #expect(p.border == (t.workbench[.tabBorder] ?? t.workbench[.border]))
        }
    }

    @Test func themesWithoutWorkbenchColorsFallBackToDerivedShades() {
        let bg = ThemeColor(hex: "#202020")
        let t = Theme(name: "Plain", isDark: true, colors: [.background: bg, .foreground: ThemeColor(hex: "#dddddd")], rules: [])
        let p = InterfacePalette(t)
        #expect(p.activeTab == bg)
        #expect(p.sidebar == p.tabBar)
        #expect(p.tabBar.r < bg.r)   // darker than the editor background
        #expect(p.sidebarForeground == t.foreground)
    }
}
