import Foundation
import Testing
@testable import FienTheme

@Suite struct ThemePackageTests {
    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("fien-theme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func write(_ text: String, _ path: String, in dir: URL) throws {
        let u = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }

    @Test func includeChainMergesColorsAndTokens() throws {
        let files: [String: String] = [
            "themes/base.json": ##"{ "type": "dark", "colors": { "editor.background": "#101010", "editor.foreground": "#EEEEEE" }, "tokenColors": [ { "scope": "string", "settings": { "foreground": "#00FF00" } } ] }"##,
            "themes/child.json": ##"{ "name": "Child", "include": "./base.json", "colors": { "editor.foreground": "#ABCDEF" }, "tokenColors": [ { "scope": "keyword", "settings": { "foreground": "#FF0000" } } ] }"##,
        ]
        let t = try Theme.load(vscodeJSON: Data(files["themes/child.json"]!.utf8), fallbackName: "x",
                               include: { p in Data(files[ThemePath.join("themes", p)]!.utf8) })
        #expect(t.background.hexString == "#101010")
        #expect(t.foreground.hexString == "#ABCDEF")
        #expect(t.isDark)
        #expect(t.style(forScope: "string")?.foreground?.hexString == "#00FF00")
        #expect(t.style(forScope: "keyword")?.foreground?.hexString == "#FF0000")
    }

    @Test func tokenColorsFromTmThemeFile() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>settings</key><array>
        <dict><key>scope</key><string>comment</string><key>settings</key><dict><key>foreground</key><string>#777777</string></dict></dict>
        </array></dict></plist>
        """
        let root = ##"{ "colors": { "editor.background": "#000000" }, "tokenColors": "./tokens.tmTheme" }"##
        let t = try Theme.load(vscodeJSON: Data(root.utf8), fallbackName: "x", include: { _ in Data(plist.utf8) })
        #expect(t.style(forScope: "comment")?.foreground?.hexString == "#777777")
    }

    @Test func pathJoinNeverEscapesRoot() {
        #expect(ThemePath.join("themes/dark", "../base.json") == "themes/base.json")
        #expect(ThemePath.join("", "./themes/x.json") == "themes/x.json")
        #expect(ThemePath.join("a", "../../../etc/passwd") == "etc/passwd")
    }

    @Test func sublimeColorSchemeVariablesAndAdjusters() throws {
        let json = #"""
        {
          // comment
          "name": "Mariana-ish",
          "variables": { "blue": "hsl(210, 50%, 60%)", "bg": "#303841", "fg": "rgb(216, 222, 233)" },
          "globals": { "background": "var(bg)", "foreground": "var(fg)",
                       "selection": "color(var(blue) alpha(0.5))", "line_highlight": "color(var(bg) blend(#fff 90%))" },
          "rules": [
            { "scope": "keyword, storage", "foreground": "var(blue)", "font_style": "italic" },
            { "scope": "string", "foreground": ["#99C794", "#88B784"] }
          ],
        }
        """#
        let t = try Theme.load(sublimeColorScheme: Data(json.utf8), fallbackName: "x")
        #expect(t.name == "Mariana-ish")
        #expect(t.background.hexString == "#303841")
        #expect(t.foreground.hexString == "#D8DEE9")
        #expect(abs(t.selection.a - 0.5) < 0.01)
        let kw = t.style(forScope: "keyword.control")
        #expect(kw?.italic == true)
        #expect(kw?.foreground?.hexString == "#6699CC")
        #expect(t.style(forScope: "string.quoted")?.foreground?.hexString == "#99C794")
        // 90% background, 10% white.
        #expect(t.lineHighlight.r > t.background.r)
    }

    @Test func rejectsPackageIDsThatEscapeTheThemesFolder() throws {
        for (publisher, name) in [("", "./../../.."), ("acme", "../x"), ("..", "x"), ("a/b", "c"), ("acme", ".hidden")] {
            let src = try tempDir()
            defer { try? FileManager.default.removeItem(at: src) }
            try write(#"{ "name": "\#(name)", "publisher": "\#(publisher)", "contributes": { "themes": [ { "label": "X", "path": "./t.json" } ] } }"#,
                      "package.json", in: src)
            try write(##"{ "colors": { "editor.background": "#111111" } }"##, "t.json", in: src)
            #expect(throws: ThemeError.self, "\(publisher).\(name)") { try ThemeExtension.open(directory: src) }
        }
        let lib = ThemeLibrary(userThemesDirectory: try tempDir())
        defer { try? FileManager.default.removeItem(at: lib.userThemesDirectory) }
        #expect(throws: ThemeError.self) { try lib.uninstall("..") }
        #expect(throws: ThemeError.self) { try lib.uninstall("a/../../b") }
        #expect(ThemeExtension.isSafeIDPart("cool-themes"))
        #expect(ThemeExtension.isSafeIDPart("GitHub"))
    }

    @Test func zipEntriesLargerThanTheCapAreRefused() throws {
        let src = try tempDir()
        defer { try? FileManager.default.removeItem(at: src) }
        try write(String(repeating: "a", count: 200_000), "big.txt", in: src)
        let zipURL = src.appendingPathComponent("b.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = src
        zip.arguments = ["-q", zipURL.path, "big.txt"]
        try zip.run(); zip.waitUntilExit()
        let reader = ZipReader(url: zipURL)
        #expect(try reader.data("big.txt").count == 200_000)
        reader.maxBytes = 100_000
        #expect(throws: ThemeError.self) { try reader.data("big.txt") }
    }

    private func makeZip(_ files: [String: String], in src: URL) throws -> URL {
        for (path, text) in files { try write(text, path, in: src) }
        let zipURL = src.appendingPathComponent("z-\(UUID().uuidString).zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = src
        zip.arguments = ["-q", zipURL.path] + files.keys.sorted()
        try zip.run(); zip.waitUntilExit()
        #expect(zip.terminationStatus == 0)
        return zipURL
    }

    @Test func zipTotalUncompressedSizeIsCapped() throws {
        let src = try tempDir()
        defer { try? FileManager.default.removeItem(at: src) }
        let chunk = String(repeating: "a", count: 60_000)
        let zipURL = try makeZip(["a.txt": chunk, "b.txt": chunk, "c.txt": chunk], in: src)
        let reader = ZipReader(url: zipURL)
        #expect(reader.maxTotalBytes == 64 * 1_048_576)
        reader.maxBytes = 100_000        // every entry is under the per-entry cap...
        reader.maxTotalBytes = 150_000   // ...but all three together are not
        #expect(try reader.data("a.txt").count == 60_000)
        #expect(try reader.data("b.txt").count == 60_000)
        #expect(reader.totalBytesRead == 120_000)
        #expect(throws: ThemeError.self) { try reader.data("c.txt") }
        // Once over the budget, nothing more is read from this archive.
        #expect(throws: ThemeError.self) { try reader.data("a.txt") }
    }

    @Test func zipEntryCountIsCapped() throws {
        let src = try tempDir()
        defer { try? FileManager.default.removeItem(at: src) }
        var files: [String: String] = [:]
        for i in 0..<12 { files["f\(i).txt"] = "x" }
        let zipURL = try makeZip(files, in: src)
        let reader = ZipReader(url: zipURL)
        #expect(reader.maxEntries == 10_000)
        #expect(try reader.entries().count == 12)
        reader.maxEntries = 10
        #expect(throws: ThemeError.self) { try reader.entries() }
    }

    @Test func versionStringsAreValidated() {
        for ok in ["1.2.3", "0.0.1-beta.2", "1.0.0+build_5", "2024.1"] { #expect(ThemeExtension.isSafeVersion(ok), "\(ok)") }
        for bad in ["", "..", "../x", "1/2", ".1", "-1", "1..2", "1.0\u{0}", "1 0", "1.0/../../x", "é1",
                    String(repeating: "1", count: 65)] {
            #expect(!ThemeExtension.isSafeVersion(bad), "\(bad)")
        }
        for bad in ["", ".", "..", "a/b", "../x", ".hidden", "é", "a b"] { #expect(!ThemeExtension.isSafeIDPart(bad), "\(bad)") }
    }

    @Test func userThemesDirectoryHonoursSupportDirOverride() {
        let normal = ThemeLibrary.userThemesDirectory(environment: [:])
        #expect(normal.path.hasSuffix("Application Support/Fien/Themes"))
        #expect(ThemeLibrary.userThemesDirectory(environment: ["FIEN_SUPPORT_DIR": ""]) == normal)
        #if DEBUG
        let custom = ThemeLibrary.userThemesDirectory(environment: ["FIEN_SUPPORT_DIR": "/tmp/fien-test-support"])
        #expect(custom.path == "/tmp/fien-test-support/Themes")
        #endif
    }

    @Test func vsixInstallListAndUninstall() throws {
        let src = try tempDir()
        defer { try? FileManager.default.removeItem(at: src) }
        try write(##"{ "name": "cool-themes", "publisher": "acme", "version": "1.2.3", "displayName": "%dn%", "contributes": { "themes": [ { "label": "Cool Dark", "uiTheme": "vs-dark", "path": "./themes/dark.json" }, { "label": "Cool Light", "uiTheme": "vs", "path": "./themes/light.json" }, { "label": "Broken", "uiTheme": "vs-dark", "path": "./themes/missing.json" } ] } }"##,
                  "extension/package.json", in: src)
        try write(##"{ "dn": "Cool Themes" }"##, "extension/package.nls.json", in: src)
        try write(##"{ "colors": { "editor.background": "#111111" }, "tokenColors": [] }"##, "extension/themes/base.json", in: src)
        try write(##"{ "include": "./base.json", "colors": { "editor.foreground": "#EEEEEE" } }"##, "extension/themes/dark.json", in: src)
        try write(##"{ "colors": { "editor.background": "#FAFAFA" } }"##, "extension/themes/light.json", in: src)
        try write("PNG", "extension/icon.png", in: src)
        let vsix = src.appendingPathComponent("acme.cool-themes-1.2.3.vsix")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = src
        zip.arguments = ["-qr", vsix.path, "extension"]
        try zip.run(); zip.waitUntilExit()
        #expect(zip.terminationStatus == 0)

        let ext = try ThemeExtension.open(vsix: vsix)
        #expect(ext.id == "acme.cool-themes")
        #expect(ext.displayName == "Cool Themes")
        #expect(ext.variants.count == 3)

        let lib = ThemeLibrary(userThemesDirectory: try tempDir())
        defer { try? FileManager.default.removeItem(at: lib.userThemesDirectory) }
        let m = try lib.install(ext, source: "file")
        #expect(m.variants.map(\.label) == ["Cool Dark", "Cool Light"])   // the broken one is skipped
        #expect(lib.installedPackages.map(\.id) == ["acme.cool-themes"])
        let dark = try #require(lib.theme(named: "Cool Dark"))
        #expect(dark.background.hexString == "#111111")
        #expect(dark.foreground.hexString == "#EEEEEE")
        #expect(dark.isDark)
        #expect(lib.theme(named: "Cool Light")?.isDark == false)
        // Only theme files were copied: no icon.
        #expect(!FileManager.default.fileExists(atPath: lib.packageDirectory(m.id).appendingPathComponent("icon.png").path))
        #expect(lib.availableThemeNames.contains("Cool Dark"))

        try lib.uninstall(m.id)
        #expect(lib.installedPackages.isEmpty)
        #expect(lib.theme(named: "Cool Dark") == nil)
    }
}
