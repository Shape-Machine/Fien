import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct CollapsibleFoldersTests {
    private func makeDir(_ name: String) throws -> URL {
        let d = URL(filePath: NSTemporaryDirectory()).appending(path: "fiencollapse-\(UUID().uuidString)").appending(path: name)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: d.appending(path: "file.txt"))
        return d.standardizedFileURL
    }

    private func workspace(folders: Int) throws -> Workspace {
        let root = try makeDir("a")
        let ws = Workspace(rootURL: root, settingsStore: SettingsStore(fileURL: root.appending(path: ".settings.json")))
        for i in 1..<folders { ws.addFolder(try makeDir("f\(i)")) }
        return ws
    }

    @Test func aSingleFolderCannotCollapse() throws {
        let ws = try workspace(folders: 1)
        let f = try #require(ws.folders.first)
        #expect(!ws.foldersAreCollapsible)
        ws.setFolder(f, collapsed: true)
        #expect(!f.isCollapsed)
        #expect(ws.showsTree(of: f))
    }

    @Test func foldersCollapseWhenThereAreSeveral() throws {
        let ws = try workspace(folders: 2)
        let (a, b) = (ws.folders[0], ws.folders[1])
        #expect(ws.foldersAreCollapsible)
        ws.setFolder(b, collapsed: true)
        #expect(!ws.showsTree(of: b))
        #expect(ws.showsTree(of: a))
        ws.setFolder(b, collapsed: false)
        #expect(ws.showsTree(of: b))
    }

    @Test func removingDownToOneFolderShowsItsTreeAgain() throws {
        let ws = try workspace(folders: 2)
        ws.setFolder(ws.folders[0], collapsed: true)
        ws.removeFolder(ws.folders[1])
        #expect(ws.showsTree(of: ws.folders[0]))
    }

    @Test func removingThePrimaryKeepsTheOthersState() throws {
        let ws = try workspace(folders: 3)
        ws.setFolder(ws.folders[1], collapsed: true)
        ws.removeFolder(ws.folders[0])   // folders[1] becomes the primary (re-created)
        #expect(ws.folders[0].isCollapsed)
        #expect(!ws.folders[1].isCollapsed)
    }

    @Test func collapsedFoldersSurviveSessionRestore() throws {
        let ws = try workspace(folders: 3)
        ws.setFolder(ws.folders[2], collapsed: true)
        let saved = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: JSONEncoder().encode(saved))
        let store = SessionStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: "fiencollapse-session-\(UUID().uuidString)"))
        let restored = store.restore(decoded, settingsStore: ws.settingsStore)
        #expect(restored.folders.map(\.isCollapsed) == [false, false, true])
    }

    @Test func collapsedPathsMatchThroughSymlinkedSpellings() throws {
        let ws = try workspace(folders: 2)
        // Folder URLs are standardized (/private/var → /var); saved paths may use either spelling.
        let path = ws.folders[1].url.path
        let other = path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : "/private" + path
        ws.restoreCollapsedFolders([other])
        #expect(ws.folders[1].isCollapsed)
    }
}
