import CoreServices
import Foundation
import Testing
import FienSearch
import FienSettings
@testable import FienWorkspace

private func tempDir() throws -> URL {
    let u = URL(filePath: NSTemporaryDirectory()).appending(path: "fienev-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u.standardizedFileURL
}

private func write(_ root: URL, _ rel: String, _ text: String = "x") throws {
    let u = root.appending(path: rel)
    try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: u)
}

private let fCreated = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
private let fRemoved = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)
private let fModified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
private let fMeta = FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemXattrMod | kFSEventStreamEventFlagItemIsFile)
private let fDirCreated = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir)
private let fRenamed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile)
private let fMustScan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)

@Suite struct FileEventClassifierTests {
    private func classifier(_ root: URL) -> FileEventClassifier {
        var c = FileEventClassifier(root: root)
        c.treeExcludes = [".git", ".DS_Store"].compactMap { GlobPattern($0) }
        c.indexExcludes = [".git", ".DS_Store", "node_modules", "build"].compactMap { GlobPattern($0) }
        c.gitignore = IgnoreMatcher(root: root)
        c.loadedDirs = ["", "src"]
        return c
    }

    @Test func contentOnlyModificationDoesNotTouchIndexOrSidebar() throws {
        let root = try tempDir()
        let c = classifier(root).classify([(root.path + "/src/a.swift", fModified), (root.path + "/src/b.swift", fMeta)])
        #expect(c.indexPaths.isEmpty)
        #expect(c.dirsToRelist.isEmpty)
        #expect(!c.fullRescan)
        #expect(c.changedFiles == ["src/a.swift", "src/b.swift"])
        #expect(c.gitRelevant)
    }

    @Test func createRemoveRenameProduceIndexChangesAndParentRelists() throws {
        let root = try tempDir()
        let c = classifier(root).classify([
            (root.path + "/src/new.swift", fCreated),
            (root.path + "/old.txt", fRemoved),
            (root.path + "/src/deep/x.swift", fRenamed),   // src/deep is not loaded
            (root.path + "/lib", fDirCreated),
        ])
        #expect(c.indexPaths == ["src/new.swift", "old.txt", "src/deep/x.swift", "lib"])
        #expect(c.dirsToRelist == ["src", ""])
    }

    @Test func gitInternalsAreDroppedExceptStatusRelevantFiles() throws {
        let root = try tempDir()
        let cl = classifier(root)
        let noise = cl.classify([
            (root.path + "/.git/objects/ab/cdef", fCreated),
            (root.path + "/.git/index.lock", fCreated),
            (root.path + "/.git/logs/HEAD", fModified),
        ])
        #expect(noise.isEmpty)
        let head = cl.classify([(root.path + "/.git/HEAD", fRenamed), (root.path + "/.git/refs/heads/main", fRenamed)])
        #expect(head.gitRelevant)
        #expect(head.indexPaths.isEmpty && head.dirsToRelist.isEmpty && head.changedFiles.isEmpty)
    }

    @Test func excludedAndIgnoredPathsAreDropped() throws {
        let root = try tempDir()
        try write(root, ".gitignore", "node_modules/\n*.log\n")
        let cl = classifier(root)
        let ex = cl.classify([(root.path + "/src/.DS_Store", fCreated)])
        #expect(ex.isEmpty)
        let ignored = cl.classify([
            (root.path + "/node_modules/pkg/index.js", fCreated),
            (root.path + "/debug.log", fModified),
        ])
        #expect(ignored.indexPaths.isEmpty)
        #expect(ignored.dirsToRelist.isEmpty)   // node_modules/pkg is not loaded in the sidebar
        #expect(!ignored.gitRelevant)
        // Index-only excludes (e.g. build/) still update a loaded sidebar folder and git.
        let build = cl.classify([(root.path + "/build", fDirCreated)])
        #expect(build.indexPaths.isEmpty)
        #expect(build.dirsToRelist == [""])
        #expect(build.gitRelevant)
    }

    @Test func droppedEventsRequestFullRescan() throws {
        let root = try tempDir()
        let c = classifier(root).classify([(root.path + "/src", fMustScan)])
        #expect(c.fullRescan)
        #expect(c.gitRelevant)
    }

    @Test func gitignoreChangeIsFlagged() throws {
        let root = try tempDir()
        let c = classifier(root).classify([(root.path + "/.gitignore", fModified)])
        #expect(c.ignoreRulesChanged)
    }

    @Test func resolvedRootSpellingIsRecognized() throws {
        let root = try tempDir()   // /var/folders/... → /private/var/folders/...
        let resolved = root.resolvingSymlinksInPath().path
        let c = classifier(root).classify([(resolved + "/a.txt", fCreated), ("/elsewhere/b.txt", fCreated)])
        #expect(c.indexPaths == ["a.txt"])
    }
}

@Suite struct FileIndexUpdaterTests {
    let excludes = [".git", ".DS_Store", "node_modules", "build", "/anchored"]

    private func fullWalk(_ root: URL) -> [WalkedFile] {
        FileWalker(root: root, excludeGlobs: excludes, respectGitignore: true, includeHidden: true).walk()
    }

    private func assertSame(_ a: [WalkedFile], _ b: [WalkedFile]) {
        #expect(a.map(\.relativePath) == b.map(\.relativePath))
        #expect(a.map { $0.url.standardizedFileURL.path } == b.map { $0.url.standardizedFileURL.path })
    }

    @Test func incrementalUpdateMatchesFullWalk() throws {
        let root = try tempDir()
        try write(root, ".gitignore", "*.log\n")
        try write(root, "src/a.swift")
        try write(root, "src/b.swift")
        try write(root, "docs/readme.md")
        try write(root, "old/x.txt")
        try write(root, "old/y/z.txt")
        let u = FileIndexUpdater(root: root, displayPrefix: "", excludePatterns: excludes, respectGitignore: true)
        var index = fullWalk(root)

        // Create a file, an ignored file, and a directory tree (with excluded/anchored parts).
        try write(root, "src/c.swift")
        try write(root, "src/trace.log")
        try write(root, "pkg/lib/one.swift")
        try write(root, "pkg/node_modules/dep/i.js")
        try write(root, "anchored/no.txt")
        try write(root, "pkg/anchored/yes.txt")
        index = try #require(u.apply(["src/c.swift", "src/trace.log", "pkg", "anchored"], to: index))
        assertSame(index, fullWalk(root))

        // Delete a file and a directory.
        try FileManager.default.removeItem(at: root.appending(path: "src/a.swift"))
        try FileManager.default.removeItem(at: root.appending(path: "old"))
        index = try #require(u.apply(["src/a.swift", "old"], to: index))
        assertSame(index, fullWalk(root))

        // Rename a directory and a file (FSEvents reports both old and new paths).
        try FileManager.default.moveItem(at: root.appending(path: "docs"), to: root.appending(path: "guide"))
        try FileManager.default.moveItem(at: root.appending(path: "src/b.swift"), to: root.appending(path: "src/bb.swift"))
        index = try #require(u.apply(["docs", "guide", "src/b.swift", "src/bb.swift"], to: index))
        assertSame(index, fullWalk(root))

        // A save (rename onto an existing path) is a no-op.
        try write(root, "src/c.swift", "changed")
        let again = try #require(u.apply(["src/c.swift"], to: index))
        assertSame(again, index)
    }

    @Test func displayPrefixIsApplied() throws {
        let root = try tempDir()
        try write(root, "a.txt")
        let u = FileIndexUpdater(root: root, displayPrefix: "Proj/", excludePatterns: [], respectGitignore: true)
        let idx = try #require(u.apply(["a.txt"], to: []))
        #expect(idx.map(\.relativePath) == ["Proj/a.txt"])
        #expect(try #require(u.apply(["a.txt"], to: idx)).count == 1)
    }
}

@MainActor
@Suite struct FileTreeRefreshTests {
    @Test func relistsOnlyNamedDirectoriesInBackground() async throws {
        let root = try tempDir()
        try write(root, "src/a.swift")
        let tree = FileTree(rootURL: root, excludePatterns: [".git"])
        let src = try #require(tree.root.children?.first { $0.name == "src" })
        tree.expand(src)
        try write(root, "src/b.swift")
        try write(root, "top.txt")
        var c = FileEventChanges()
        c.dirsToRelist = ["src"]
        tree.handle(c)
        await tree.waitForRelists()
        #expect(src.children?.map(\.name) == ["a.swift", "b.swift"])
        #expect(tree.root.children?.contains { $0.name == "top.txt" } == false)   // root not relisted
        let same = src.children!.first!
        c.dirsToRelist = [""]
        tree.handle(c)
        await tree.waitForRelists()
        #expect(tree.root.children?.contains { $0.name == "top.txt" } == true)
        #expect(src.children?.first === same)   // nodes are reused
    }

    @Test func applyGitStatusOnlyBumpsWhenChanged() throws {
        let root = try tempDir()
        try write(root, "a.txt")
        let tree = FileTree(rootURL: root, excludePatterns: [])
        tree.applyGitStatus(["a.txt": .modified], repoRoot: root)
        let g = tree.generation
        tree.applyGitStatus(["a.txt": .modified], repoRoot: root)
        #expect(tree.generation == g)
        tree.applyGitStatus([:], repoRoot: root)
        #expect(tree.generation == g + 1)
        #expect(tree.root.children?.first?.gitStatus == nil)
    }
}

@MainActor
@Suite struct WorkspaceIndexTests {
    @Test func fileEventsUpdateIndexIncrementally() async throws {
        let root = try tempDir()
        try write(root, "src/a.swift")
        let settingsURL = URL(filePath: NSTemporaryDirectory()).appending(path: "fienev-settings-\(UUID().uuidString).json")
        let ws = Workspace(rootURL: root, settingsStore: SettingsStore(fileURL: settingsURL))
        await ws.waitForIndex()
        #expect(ws.fileIndex.map(\.relativePath) == ["src/a.swift"])
        try write(root, "src/b.swift")
        try FileManager.default.removeItem(at: root.appending(path: "src/a.swift"))
        var c = FileEventChanges()
        c.indexPaths = ["src/b.swift", "src/a.swift"]
        ws.folders[0].tree.handle(c)
        await ws.waitForIndex()
        #expect(ws.fileIndex.map(\.relativePath) == ["src/b.swift"])
    }
}
