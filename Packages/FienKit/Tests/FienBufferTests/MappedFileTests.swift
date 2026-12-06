import Foundation
import Testing
@testable import FienBuffer

@Suite struct MappedFileTests {
    static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fien-mapped-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func hugeFileBehindSymlinkIsMapped() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("big.txt")
        try Data(String(repeating: "0123456789\n", count: 1000).utf8).write(to: target)
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let loaded = try TextBuffer.load(contentsOf: link, options: LoadOptions(mapThreshold: 4096))
        #expect(loaded.isMapped)
        #expect(loaded.fileSize == 11_000)
        #expect(loaded.buffer.lineCount == 1001)
    }

    @Test func truncatedMappedFileReadsWithoutCrashing() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("big.txt")
        let page = Int(getpagesize())
        let line = String(repeating: "x", count: 63) + "\n"
        try Data(String(repeating: line, count: page * 8 / 64).utf8).write(to: url)
        let loaded = try TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: 1024))
        #expect(loaded.isMapped)
        #expect(!loaded.buffer.guardMappedStorageAgainstTruncation())
        // Truncate in place (same inode) to less than one page.
        let fd = open(url.path, O_WRONLY)
        #expect(fd >= 0)
        #expect(ftruncate(fd, 100) == 0)
        close(fd)
        #expect(loaded.buffer.guardMappedStorageAgainstTruncation())
        // Every byte is readable: what's left on disk, then zeros instead of SIGBUS.
        let bytes = loaded.buffer.bytes(in: 0..<loaded.buffer.length)
        #expect(bytes.count == page * 8)
        #expect(bytes.prefix(63).allSatisfy { $0 == UInt8(ascii: "x") })
        #expect(bytes.suffix(page).allSatisfy { $0 == 0 })
        _ = loaded.buffer.lineString(loaded.buffer.lineCount - 1)
    }

    @Test func mappedStorageGuardsItselfWhenTheFileShrinks() async throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("big.txt")
        let page = Int(getpagesize())
        try Data(repeating: UInt8(ascii: "y"), count: page * 4).write(to: url)
        let loaded = try TextBuffer.load(contentsOf: url, options: LoadOptions(mapThreshold: 1024))
        let fd = open(url.path, O_WRONLY)
        #expect(ftruncate(fd, 10) == 0)
        close(fd)
        // The per-file watcher notices without anyone calling the guard.
        var storage: ByteStorage?
        loaded.buffer.forEachStorageForTesting { if $0.isMemoryMapped { storage = $0 } }
        let s = try #require(storage)
        for _ in 0..<200 where !s.isTruncated { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(s.isTruncated)
        #expect(loaded.buffer.bytes(in: 0..<loaded.buffer.length).suffix(page).allSatisfy { $0 == 0 })
    }

    /// Many edits splitting one original piece keep the tree shallow (fragments used to share a
    /// priority, degenerating the treap into a list and making per-line edits O(n²)).
    @Test func repeatedSplitsKeepTreeBalanced() {
        let n = 20_000
        var b = TextBuffer((0..<n).map { "line \($0)" }.joined(separator: "\n"))
        let starts = (0..<n).map { b.lineStart($0) }
        for s in starts.reversed() { b.insert("    ", at: s) }
        for (i, s) in starts.enumerated().reversed() { b.delete((s + 4 * i)..<(s + 4 * i + 4)) }
        for s in starts.reversed() { b.insert("\t", at: s) }
        #expect(b.treeDepthForTesting < 120, "depth \(b.treeDepthForTesting)")
        #expect(b.lineString(n - 1) == "\tline \(n - 1)")
    }
}
