import Foundation
import Testing
import FienSettings
@testable import FienWorkspace

@MainActor
@Suite struct HotExitBackupTests {
    @Test func mappedDocumentsAreReportedAsUnbacked() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fienhot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = dir.appending(path: "big.log")
        try Data(String(repeating: "line\n", count: 2000).utf8).write(to: big)
        var settings = Settings()
        settings.largeFileThresholdMB = 0.001   // ~1 KB: big.log is memory-mapped
        let mapped = try Document.open(url: big, settings: settings)
        #expect(mapped.isMapped)
        mapped.editor.insertText("x")
        let untitled = Document.untitled(name: "Untitled", settings: Settings(), text: "")
        untitled.editor.insertText("draft")
        mapped.refreshDirtyState()     // normally done by the workspace's change observer
        untitled.refreshDirtyState()
        #expect(mapped.isDirty && untitled.isDirty)

        let store = SessionStore(directory: dir.appending(path: "session"))
        store.save(SessionState(), documents: [mapped, untitled])
        let unbacked = store.documentsWithoutBackup([mapped, untitled])
        #expect(unbacked.map(\.id) == [mapped.id])

        // A restored backup lives in memory, so it is backed up again next time.
        mapped.restoreContent("restored\n")
        #expect(!mapped.isMapped)
        store.save(SessionState(), documents: [mapped, untitled])
        #expect(store.documentsWithoutBackup([mapped, untitled]).isEmpty)
    }
}

@MainActor
@Suite struct ClosedWorkspaceTests {
    @Test func closedWorkspaceIgnoresDiskChanges() async throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fienclosed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "a.txt")
        try Data("one\n".utf8).write(to: file)
        let ws = Workspace(rootURL: dir, settingsStore: SettingsStore(fileURL: dir.appending(path: "settings.json")))
        let doc = try ws.open(file)
        doc.editor.insertText("x")
        doc.refreshDirtyState()
        var asked = 0
        ws.confirmReloadDirty = { _ in asked += 1; return true }
        ws.close()
        #expect(ws.isClosed)
        try await Task.sleep(for: .milliseconds(20))
        try Data("changed on disk\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        ws.checkExternalChanges()
        try await Task.sleep(for: .milliseconds(100))
        #expect(asked == 0)
        #expect(doc.editor.buffer.string == "xone\n")
    }
}
