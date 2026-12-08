import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct TerminalTabTests {
    private func workspace() -> Workspace {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fienterm-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Workspace(rootURL: nil, settingsStore: SettingsStore(fileURL: dir.appending(path: "settings.json")))
    }

    @Test func renamesATerminalTab() {
        let ws = workspace()
        let t = ws.openTerminalTab()
        #expect(t.displayName == "Terminal")
        #expect(ws.renameTerminal(t, to: "  server  "))
        #expect(t.displayName == "server")
    }

    @Test func emptyOrUnchangedNameKeepsTheTitle() {
        let ws = workspace()
        let t = ws.openTerminalTab()
        #expect(!ws.renameTerminal(t, to: "   "))
        #expect(!ws.renameTerminal(t, to: "Terminal"))
        #expect(t.displayName == "Terminal")
    }

    @Test func onlyTerminalTabsRename() {
        let ws = workspace()
        let d = ws.newUntitled()
        let before = d.displayName
        #expect(!ws.renameTerminal(d, to: "server"))
        #expect(d.displayName == before)
    }

    @Test func newTerminalsNumberAroundRenamedOnes() {
        let ws = workspace()
        let a = ws.openTerminalTab()
        ws.renameTerminal(a, to: "server")
        #expect(ws.openTerminalTab().displayName == "Terminal")
        #expect(ws.openTerminalTab().displayName == "Terminal 2")
    }
}
