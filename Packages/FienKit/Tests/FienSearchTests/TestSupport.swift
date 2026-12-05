import Foundation
@testable import FienSearch

/// A temporary directory tree for tests, removed on deinit.
final class TempTree {
    let url: URL

    init(_ files: [String: String] = [:]) throws {
        let base = URL(filePath: NSTemporaryDirectory()).appending(path: "fiensearch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        url = base
        for (path, contents) in files { try write(path, contents) }
    }

    func write(_ path: String, _ contents: String) throws {
        try write(path, Data(contents.utf8))
    }

    func write(_ path: String, _ data: Data) throws {
        let file = url.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: true)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOf: url.appending(path: path), encoding: .utf8)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Builds a matcher from a single in-memory .gitignore at the root.
func matcher(_ gitignore: String, extra: [String] = []) throws -> (TempTree, IgnoreMatcher) {
    let t = try TempTree([".gitignore": gitignore])
    return (t, IgnoreMatcher(root: t.url, extraPatterns: extra))
}
