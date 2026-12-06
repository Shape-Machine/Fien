import Foundation
import Testing
import FienEditor
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct FoldOnOpenWorkspaceTests {
    static let swiftSource = """
    // Header line one
    // Header line two
    import Foundation
    import AppKit

    struct S {
        func f() {
            x()
        }
    }

    """

    private func setUp(settings: String) throws -> (Workspace, URL) {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fienfold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "a.swift")
        try Data(Self.swiftSource.utf8).write(to: file)
        let settingsURL = dir.appending(path: "settings.json")
        try Data(settings.utf8).write(to: settingsURL)
        let ws = Workspace(rootURL: dir.standardizedFileURL, settingsStore: SettingsStore(fileURL: settingsURL))
        return (ws, file)
    }

    @Test func noFoldingByDefault() throws {
        let (ws, file) = try setUp(settings: "{}")
        let doc = try ws.open(file)
        #expect(doc.editor.display.folds.isEmpty)
    }

    @Test func openAppliesTheLanguageRule() throws {
        let (ws, file) = try setUp(settings: #"{ "[swift]": { "fold_on_open": ["imports", "comments"] } }"#)
        let doc = try ws.open(file)
        #expect(doc.editor.display.folds == [Fold(header: 0, end: 1), Fold(header: 2, end: 3)])
    }

    @Test func openingAtALineKeepsThatLineVisible() throws {
        let (ws, file) = try setUp(settings: #"{ "fold_on_open": "imports" }"#)
        let doc = try ws.open(file, line: 4)   // "import AppKit", inside the import fold
        #expect(!doc.editor.display.isHidden(3))
    }

    @Test func userFoldsAreRememberedAfterClosing() throws {
        let (ws, file) = try setUp(settings: #"{ "fold_on_open": "imports" }"#)
        var doc = try ws.open(file)
        doc.editor.unfoldAll()
        doc.editor.toggleFold(line: 6)   // fold f()
        ws.close(doc, force: true)
        doc = try ws.open(file)
        #expect(doc.editor.display.folds == [Fold(header: 6, end: 8)])
    }

    @Test func untouchedAutoFoldsAreNotRemembered() throws {
        let (ws, file) = try setUp(settings: #"{ "fold_on_open": "imports" }"#)
        let doc = try ws.open(file)
        ws.close(doc, force: true)
        #expect(ws.foldMemory.isEmpty)
    }

    @Test func memoryIsIgnoredWhenTheFileChangedLength() throws {
        let (ws, file) = try setUp(settings: "{}")
        var doc = try ws.open(file)
        doc.editor.toggleFold(line: 6)
        ws.close(doc, force: true)
        try Data((Self.swiftSource + "// more\n// lines\n").utf8).write(to: file)
        doc = try ws.open(file)
        #expect(doc.editor.display.folds.isEmpty)
    }

    @Test func foldsSurviveSessionRestore() throws {
        let (ws, file) = try setUp(settings: "{}")
        let doc = try ws.open(file)
        doc.editor.toggleFold(line: 5)   // fold struct S
        let other = ws.rootURL!.appending(path: "b.swift")
        try Data("struct B {\n    let x = 1\n}\n".utf8).write(to: other)
        let closed = try ws.open(other)
        closed.editor.toggleFold(line: 0)
        #expect(closed.editor.display.folds == [Fold(header: 0, end: 2)])
        ws.close(closed, force: true)

        let saved = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: data)
        let store = SessionStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: "fienfold-session-\(UUID().uuidString)"))
        let restored = store.restore(decoded, settingsStore: ws.settingsStore)
        let tab = try #require(restored.allDocuments.first { $0.url?.lastPathComponent == "a.swift" })
        #expect(tab.editor.display.folds == [Fold(header: 5, end: 9)])
        #expect(restored.foldMemory[other.standardizedFileURL.path]?.foldList == [Fold(header: 0, end: 2)])
    }

    @Test func unfoldingEverythingStaysRememberedAcrossReopens() throws {
        let (ws, file) = try setUp(settings: #"{ "fold_on_open": "imports" }"#)
        var doc = try ws.open(file)
        doc.editor.unfoldAll()
        ws.close(doc, force: true)
        // Reopened from memory and closed untouched: "nothing folded" must still be remembered.
        doc = try ws.open(file)
        #expect(doc.editor.display.folds.isEmpty)
        ws.close(doc, force: true)
        doc = try ws.open(file)
        #expect(doc.editor.display.folds.isEmpty)
    }

    @Test func memoryMatchingTheRuleIsForgotten() throws {
        let (ws, file) = try setUp(settings: #"{ "fold_on_open": "imports" }"#)
        var doc = try ws.open(file)
        doc.editor.unfoldAll()
        ws.close(doc, force: true)
        doc = try ws.open(file)
        doc.editor.restoreFolds([Fold(header: 2, end: 3)])   // the import fold again: same as the rule
        ws.close(doc, force: true)
        #expect(ws.foldMemory.isEmpty)
    }

    @Test func foldMemoryKeepsItsOrderAcrossSessions() throws {
        let (ws, _) = try setUp(settings: "{}")
        let a = RememberedFolds(lineCount: 3, folds: [Fold(header: 0, end: 2)])
        ws.restoreFoldMemory(["/z": a, "/a": a, "/m": a], order: ["/z", "/a", "/m", "/gone"])
        #expect(ws.foldMemoryOrder == ["/z", "/a", "/m"])
        let saved = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: JSONEncoder().encode(saved))
        let store = SessionStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: "fienfold-session-\(UUID().uuidString)"))
        let restored = store.restore(decoded, settingsStore: ws.settingsStore)
        #expect(restored.foldMemoryOrder == ["/z", "/a", "/m"])
        // Older sessions without an order: unknown paths count as the oldest.
        ws.restoreFoldMemory(["/b": a, "/a": a, "/c": a], order: ["/c"])
        #expect(ws.foldMemoryOrder == ["/a", "/b", "/c"])
    }
}
