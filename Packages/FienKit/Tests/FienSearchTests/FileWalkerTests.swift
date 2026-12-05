import Foundation
import Testing
@testable import FienSearch

@Suite struct FileWalkerTests {
    @Test func walksRespectingGitignoreAndExcludes() throws {
        let t = try TempTree([
            ".gitignore": "*.log\nbuild/\n",
            "a.swift": "",
            "b.log": "",
            "build/out.o": "",
            "src/c.swift": "",
            "src/.gitignore": "gen/\n!keep.log\n",
            "src/keep.log": "",
            "src/gen/x.swift": "",
            "node_modules/pkg/index.js": "",
            ".hidden/h.txt": "",
            ".DS_Store": "",
        ])
        try t.mkdir(".git/objects")
        try t.write(".git/HEAD", "ref")
        let files = FileWalker(root: t.url, excludeGlobs: ["node_modules", ".DS_Store"]).walk().map(\.relativePath)
        #expect(files == [".gitignore", ".hidden/h.txt", "a.swift", "src/.gitignore", "src/c.swift", "src/keep.log"])
    }

    @Test func noGitignoreAndNoHidden() throws {
        let t = try TempTree([
            ".gitignore": "*.log\n",
            "a.log": "",
            ".hidden/h.txt": "",
            "b.txt": "",
        ])
        let all = FileWalker(root: t.url, respectGitignore: false).walk().map(\.relativePath)
        #expect(all == [".gitignore", ".hidden/h.txt", "a.log", "b.txt"])
        let visible = FileWalker(root: t.url, includeHidden: false).walk().map(\.relativePath)
        #expect(visible == ["b.txt"])
    }

    @Test func urlsAreAbsoluteAndConsistent() throws {
        let t = try TempTree(["dir/sub/file.txt": "hello"])
        let files = FileWalker(root: t.url).walk()
        #expect(files.count == 1)
        #expect(files[0].relativePath == "dir/sub/file.txt")
        #expect(try String(contentsOf: files[0].url, encoding: .utf8) == "hello")
    }

    @Test func symlinksAndLoops() throws {
        let t = try TempTree(["real/a.txt": "", "outside-target-placeholder": ""])
        let outside = try TempTree(["o.txt": "", "file-out.txt": ""])
        let fm = FileManager.default
        // Loop back to the root and to the parent directory.
        try fm.createSymbolicLink(atPath: t.url.appending(path: "real/loop").path, withDestinationPath: t.url.path)
        try fm.createSymbolicLink(atPath: t.url.appending(path: "real/up").path, withDestinationPath: "..")
        // A link to a file inside the root duplicates it and is skipped; links to a file and to a
        // directory outside are followed (the directory once, even though it links to itself).
        try fm.createSymbolicLink(atPath: t.url.appending(path: "link.txt").path, withDestinationPath: "real/a.txt")
        try fm.createSymbolicLink(atPath: t.url.appending(path: "outlink.txt").path, withDestinationPath: outside.url.appending(path: "file-out.txt").path)
        try fm.createSymbolicLink(atPath: t.url.appending(path: "ext").path, withDestinationPath: outside.url.path)
        try fm.createSymbolicLink(atPath: outside.url.appending(path: "self").path, withDestinationPath: outside.url.path)
        try fm.createSymbolicLink(atPath: t.url.appending(path: "broken").path, withDestinationPath: "/nonexistent/zzz")
        let files = FileWalker(root: t.url).walk().map(\.relativePath)
        #expect(files == ["ext/file-out.txt", "ext/o.txt", "outlink.txt", "outside-target-placeholder", "real/a.txt"])
    }

    @Test func largeTreeMatchesFileManager() throws {
        let t = try TempTree()
        var expected: [String] = []
        for d in 0..<20 {
            for s in 0..<10 {
                for f in 0..<10 {
                    let p = "d\(d)/s\(s)/f\(f).txt"
                    expected.append(p)
                    try t.write(p, "")
                }
            }
        }
        let files = FileWalker(root: t.url).walk().map(\.relativePath)
        #expect(files == expected.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) })
    }
}
