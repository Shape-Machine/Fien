import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct ProjectFolderTests {
    private func makeDir(_ name: String) throws -> URL {
        let u = URL(filePath: NSTemporaryDirectory()).appending(path: "fienws-\(UUID().uuidString)").appending(path: name)
        try FileManager.default.createDirectory(at: u.appending(path: "src"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: u.appending(path: "src/main.swift"))
        return u.standardizedFileURL
    }

    private func makeWorkspace(_ root: URL?) -> Workspace {
        let settingsURL = URL(filePath: NSTemporaryDirectory()).appending(path: "fienws-settings-\(UUID().uuidString).json")
        return Workspace(rootURL: root, settingsStore: SettingsStore(fileURL: settingsURL))
    }

    @Test func addFolderAppendsAndRejectsDuplicates() throws {
        let a = try makeDir("Alpha"), b = try makeDir("Beta")
        let ws = makeWorkspace(a)
        #expect(ws.addFolder(b))
        #expect(!ws.addFolder(b))
        #expect(ws.folderURLs == [a, b])
        #expect(ws.rootURL == a)
        #expect(ws.projectName == "Alpha +1")
        #expect(ws.lsp.workspaceFolders == [a, b])
    }

    @Test func displayPathPrefixesFolderNameOnlyWithSeveralFolders() throws {
        let a = try makeDir("Alpha"), b = try makeDir("Beta")
        let ws = makeWorkspace(a)
        let file = b.appending(path: "src/main.swift")
        #expect(ws.displayPath(for: a.appending(path: "src/main.swift")) == "src/main.swift")
        ws.addFolder(b)
        #expect(ws.displayPath(for: file) == "Beta/src/main.swift")
        #expect(ws.folder(containing: file)?.url == b)
    }

    @Test func removingPrimaryPromotesNextFolder() throws {
        let a = try makeDir("Alpha"), b = try makeDir("Beta"), c = try makeDir("Gamma")
        let ws = makeWorkspace(a)
        ws.addFolder(b)
        ws.addFolder(c)
        ws.removeFolder(ws.folders[0])
        #expect(ws.folderURLs == [b, c])
        #expect(ws.folders[0].git === ws.git)
        #expect(ws.projectName == "Beta +1")
    }

    @Test func setRootReplacesAllFolders() throws {
        let a = try makeDir("Alpha"), b = try makeDir("Beta"), c = try makeDir("Gamma")
        let ws = makeWorkspace(a)
        ws.addFolder(b)
        ws.setRoot(c)
        #expect(ws.folderURLs == [c])
    }

    @Test func sessionRoundTripKeepsExtraFolders() throws {
        let a = try makeDir("Alpha"), b = try makeDir("Beta")
        let ws = makeWorkspace(a)
        ws.addFolder(b)
        let state = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        #expect(state.extraRootPaths == [b.path])
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: data)
        let restored = SessionStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: "fienws-s-\(UUID().uuidString)"))
            .restore(decoded, settingsStore: ws.settingsStore)
        #expect(restored.folderURLs.map(\.path) == [a.path, b.path])
    }
}
