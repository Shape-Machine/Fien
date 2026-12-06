import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct SplitLayoutTests {
    private func workspace() -> Workspace {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fiensplit-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ws = Workspace(rootURL: nil, settingsStore: SettingsStore(fileURL: dir.appending(path: "settings.json")))
        _ = ws.newUntitled()
        return ws
    }

    private func ids(_ ws: Workspace) -> [UUID] { ws.groups.map(\.id) }

    @Test func splitRightMakesColumns() {
        let ws = workspace()
        ws.splitActive(axis: .horizontal)
        let g = ids(ws)
        #expect(ws.layout == .split(.horizontal, [.group(g[0]), .group(g[1])]))
        #expect(ws.activeGroupIndex == 1)
    }

    @Test func splitDownMakesRows() {
        let ws = workspace()
        ws.splitActive(axis: .vertical)
        let g = ids(ws)
        #expect(ws.layout == .split(.vertical, [.group(g[0]), .group(g[1])]))
    }

    @Test func splitRightAfterSplitDownNestsInsteadOfTurningEverythingIntoColumns() {
        let ws = workspace()
        ws.splitActive(axis: .vertical)     // top / bottom, bottom active
        ws.splitActive(axis: .horizontal)   // bottom becomes bottom-left | bottom-right
        let g = ids(ws)
        #expect(ws.layout == .split(.vertical, [.group(g[0]), .split(.horizontal, [.group(g[1]), .group(g[2])])]))
    }

    @Test func splitDownAfterSplitRightNests() {
        let ws = workspace()
        ws.splitActive(axis: .horizontal)
        ws.focusGroup(0)
        ws.splitActive(axis: .vertical)     // left column splits into two rows
        let g = ids(ws)
        #expect(ws.layout == .split(.horizontal, [.split(.vertical, [.group(g[0]), .group(g[1])]), .group(g[2])]))
        #expect(ws.activeGroupIndex == 1)
    }

    @Test func sameDirectionSplitsStayFlat() {
        let ws = workspace()
        ws.splitActive(axis: .horizontal)
        ws.splitActive(axis: .horizontal)
        let g = ids(ws)
        #expect(ws.layout == .split(.horizontal, g.map { .group($0) }))
    }

    @Test func closingAGroupCollapsesItsSplit() {
        let ws = workspace()
        ws.splitActive(axis: .vertical)
        ws.splitActive(axis: .horizontal)
        let g = ids(ws)
        let last = ws.groups[2]
        ws.close(last.tabs[0], in: last, force: true)
        #expect(ws.layout == .split(.vertical, [.group(g[0]), .group(g[1])]))
    }

    @Test func layoutCommandsReplaceTheTree() {
        let ws = workspace()
        ws.splitActive(axis: .vertical)
        ws.splitActive(axis: .horizontal)
        ws.setLayout(columns: 2, axis: .horizontal)
        #expect(ws.layout == .split(.horizontal, ids(ws).map { .group($0) }))
    }

    @Test func nestedSplitsSurviveSessionRestore() throws {
        let ws = workspace()
        ws.splitActive(axis: .vertical)
        ws.splitActive(axis: .horizontal)
        // Give every group a file so none is dropped as empty on restore.
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fiensplit-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, g) in ws.groups.enumerated() {
            let f = dir.appending(path: "f\(i).txt")
            try Data("x\n".utf8).write(to: f)
            let d = try ws.open(f, inGroup: i)
            #expect(g.tabs.contains { $0.id == d.id })
        }
        let saved = SessionStore.capture(ws, hotExit: false, frame: nil, sidebarVisible: true, panelVisible: false)
        let decoded = try JSONDecoder().decode(SessionState.Window.self, from: JSONEncoder().encode(saved))
        let store = SessionStore(directory: dir.appending(path: "session"))
        let restored = store.restore(decoded, settingsStore: ws.settingsStore)
        let g = restored.groups.map(\.id)
        try #require(g.count == 3)
        #expect(restored.layout == .split(.vertical, [.group(g[0]), .split(.horizontal, [.group(g[1]), .group(g[2])])]))
    }

    @Test func reconcileHandlesAddedAndRemovedGroups() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let tree = SplitNode.split(.vertical, [.group(a), .split(.horizontal, [.group(b), .group(c)])])
        #expect(tree.reconciled(with: [a, b], axis: .horizontal) == .split(.vertical, [.group(a), .group(b)]))
        #expect(tree.reconciled(with: [a], axis: .horizontal) == .group(a))
        #expect(tree.reconciled(with: [a, b, c, d], axis: .vertical)
                == .split(.vertical, [.group(a), .split(.horizontal, [.group(b), .group(c)]), .group(d)]))
    }

    @Test func openingAFileInASplitOfAnEmptyUntitledTabKeepsThePane() throws {
        let ws = workspace()              // one empty untitled tab
        ws.splitActive(axis: .horizontal) // both panes show it
        let f = URL(filePath: NSTemporaryDirectory()).appending(path: "fiensplit-\(UUID().uuidString).txt")
        try Data("x\n".utf8).write(to: f)
        let d = try ws.open(f, inGroup: 1)
        #expect(ws.groups.count == 2)
        #expect(ws.groups[1].tabs.map(\.id) == [d.id])
        #expect(ws.groups[0].tabs.count == 1)   // the untitled tab stays in the other pane
    }
}
