import Foundation
import Testing
@testable import FienSettings

@Suite struct LanguageBlockOrderTests {
    @Test func singleLanguageBlockBeatsMultiLanguageBlockRegardlessOfPosition() throws {
        // The single-language block comes first in the file but must still win.
        let text = """
        {
          "[markdown]": { "tab_size": 8 },
          "[markdown, plaintext]": { "tab_size": 3, "word_wrap": "off" },
        }
        """
        for _ in 0..<20 {
            let s = try Settings.parse(Data(text.utf8))
            #expect(s.resolved(forLanguage: "markdown").tabSize == 8)
            #expect(s.resolved(forLanguage: "markdown").wordWrap == .off)   // from the shared block
            #expect(s.resolved(forLanguage: "plaintext").tabSize == 3)
        }
    }

    @Test func laterMultiLanguageBlockWinsInDocumentOrder() throws {
        let text = """
        {
          "[go, rust]": { "tab_size": 2 },
          "[rust, zig]": { "tab_size": 6 },
          "[zig, c]": { "tab_size": 5 },
        }
        """
        let s = try Settings.parse(Data(text.utf8))
        #expect(s.resolved(forLanguage: "rust").tabSize == 6)
        #expect(s.resolved(forLanguage: "zig").tabSize == 5)
        #expect(s.resolved(forLanguage: "go").tabSize == 2)

        let reversed = """
        {
          "[zig, c]": { "tab_size": 5 },
          "[rust, zig]": { "tab_size": 6 },
          "[go, rust]": { "tab_size": 2 },
        }
        """
        let r = try Settings.parse(Data(reversed.utf8))
        #expect(r.resolved(forLanguage: "rust").tabSize == 2)
        #expect(r.resolved(forLanguage: "zig").tabSize == 6)
    }

    @Test func withoutKeyOrderMergeIsDeterministic() {
        let json: [String: JSONValue] = [
            "[b, a]": .object(["tab_size": .number(1)]),
            "[a, c]": .object(["tab_size": .number(2)]),
            "[a]": .object(["tab_size": .number(9)]),
        ]
        let s = Settings(json: json)
        #expect(s.resolved(forLanguage: "a").tabSize == 9)
        #expect(s.resolved(forLanguage: "c").tabSize == 2)
    }
}

@Suite struct MarkdownLivePreviewSettingTests {
    @Test func defaultsOnAndParses() throws {
        #expect(Settings().markdownLivePreview == true)
        #expect(Settings.jsonKey(for: \Settings.markdownLivePreview) == "markdown_live_preview")
        let s = try Settings.parse(Data(#"{ "markdown_live_preview": false }"#.utf8))
        #expect(s.markdownLivePreview == false)
        let wrong = try Settings.parse(Data(#"{ "markdown_live_preview": "no" }"#.utf8))
        #expect(wrong.markdownLivePreview == true)
        #expect(Settings.defaultFileContents.contains("\"markdown_live_preview\": true"))
        // Per-language override works like any other key.
        let lang = try Settings.parse(Data(#"{ "[markdown]": { "markdown_live_preview": false } }"#.utf8))
        #expect(lang.resolved(forLanguage: "markdown").markdownLivePreview == false)
    }

    /// Settings files written for the removed HTML preview still load: the old keys are kept as
    /// unknown keys (and written back), never an error.
    @Test func retiredPreviewKeysAreTolerated() throws {
        let s = try Settings.parse(Data(#"{ "markdown_preview_font_size": 18, "markdown_preview_remote_images": true, "tab_size": 2 }"#.utf8))
        #expect(s.tabSize == 2)
        #expect(s.unknownKeys["markdown_preview_font_size"] != nil)
        #expect(s.unknownKeys["markdown_preview_remote_images"] != nil)
        #expect(!Settings.knownKeys.contains("markdown_preview_font_size"))
        #expect(!Settings.defaultFileContents.contains("markdown_preview_remote_images"))
    }
}

@MainActor
@Suite struct SettingsStoreRefusalTests {
    func tempFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-settings-refusal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    @Test func refusedWriteLeavesInMemorySettingsUnchanged() throws {
        let url = try tempFile()
        let original = "{ \"font_size\": 20 }\n".data(using: .utf16)!
        try original.write(to: url)
        let store = SettingsStore(fileURL: url)
        let before = store.settings
        store.update(\.tabSize, 2)
        #expect(store.settings == before)
        #expect(store.settings.tabSize == 4)
        #expect(try Data(contentsOf: url) == original)
        #expect(store.loadError?.contains("UTF-8") == true)
    }

    @Test func setRawValueKeepsSpecificRefusalMessage() throws {
        let url = try tempFile()
        let original = "{ \"font_size\": 20 }\n".data(using: .utf16)!
        try original.write(to: url)
        let store = SettingsStore(fileURL: url)
        store.setRawValue(.object(["tab_size": .number(2)]), forKey: "[go]")
        #expect(store.loadError?.contains("wasn’t changed") == true)
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func successfulUpdateCommits() throws {
        let url = try tempFile()
        let store = SettingsStore(fileURL: url)
        store.update(\.markdownLivePreview, false)
        #expect(store.settings.markdownLivePreview == false)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"markdown_live_preview\": false"))
    }
}

@MainActor
@Suite struct SettingsSymlinkTests {
    @Test func savingThroughSymlinkKeepsTheLink() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("fien-settings-link-\(UUID().uuidString)")
        try fm.createDirectory(at: dir.appendingPathComponent("dotfiles"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let target = dir.appendingPathComponent("dotfiles/settings.json")
        try Data("{\n  // mine\n  \"font_size\": 13\n}\n".utf8).write(to: target)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        let link = dir.appendingPathComponent("settings.json")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/settings.json")

        let store = SettingsStore(fileURL: link)
        store.update(\.fontSize, 17)
        #expect(store.settings.fontSize == 17)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "dotfiles/settings.json")
        let text = try String(contentsOf: target, encoding: .utf8)
        #expect(text.contains("\"font_size\": 17"))
        #expect(text.contains("// mine"))
        #expect((try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int) == 0o640)
    }
}
