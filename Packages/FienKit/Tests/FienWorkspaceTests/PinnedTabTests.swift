import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct PinnedTabTests {
    private func workspace(files: [String]) throws -> (Workspace, [Document]) {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fienpin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = Workspace(rootURL: dir, settingsStore: SettingsStore(fileURL: dir.appending(path: ".settings.json")))
        var docs: [Document] = []
        for f in files {
            let u = dir.appending(path: f)
            try Data("\(f)\n".utf8).write(to: u)
            docs.append(try ws.open(u))
        }
        return (ws, docs)
    }

    private func names(_ g: EditorGroup) -> [String] { g.tabs.map(\.displayName) }

    @Test func pinningMovesATabToTheFront() throws {
        let (ws, d) = try workspace(files: ["a", "b", "c"])
        let g = ws.activeGroup
        g.setPinned(d[2], true)
        #expect(names(g) == ["c", "a", "b"])
        g.setPinned(d[1], true)
        #expect(names(g) == ["c", "b", "a"])
        #expect(g.pinnedCount == 2)
        g.setPinned(d[2], false)
        #expect(names(g) == ["b", "c", "a"])
        #expect(!g.isPinned(d[2]))
    }

    @Test func newTabsOpenAfterThePinnedOnes() throws {
        let (ws, d) = try workspace(files: ["a", "b"])
        let g = ws.activeGroup
        g.setPinned(d[0], true)
        g.setPinned(d[1], true)
        ws.select(d[0], in: g)
        _ = ws.openTerminalTab()
        #expect(names(g) == ["a", "b", "Terminal"])
    }

    @Test func draggingKeepsPinnedTabsInFront() throws {
        let (ws, d) = try workspace(files: ["a", "b", "c"])
        let g = ws.activeGroup
        g.setPinned(d[0], true)
        ws.moveTab(d[2], from: g, to: g, at: 0)
        #expect(names(g) == ["a", "c", "b"])
        ws.moveTab(d[0], from: g, to: g, at: 3)
        #expect(names(g) == ["a", "c", "b"])
    }

    @Test func closingForgetsThePin() throws {
        let (ws, d) = try workspace(files: ["a", "b"])
        let g = ws.activeGroup
        g.setPinned(d[0], true)
        ws.close(d[0], in: g, force: true)
        #expect(g.pinnedIDs.isEmpty)
    }

    @Test func pinsSurviveSessionRestore() throws {
        let (ws, d) = try workspace(files: ["a", "b", "c"])
        ws.activeGroup.setPinned(d[1], true)
        let saved = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: JSONEncoder().encode(saved))
        let store = SessionStore(directory: URL(filePath: NSTemporaryDirectory()).appending(path: "fienpin-session-\(UUID().uuidString)"))
        let restored = store.restore(decoded, settingsStore: ws.settingsStore)
        let g = restored.activeGroup
        #expect(names(g) == ["b", "a", "c"])
        #expect(g.tabs.map { g.isPinned($0) } == [true, false, false])
    }
}
