import Foundation
import Testing
@testable import FienBuffer

/// Saving must change only the file's content: not its links, extended attributes or
/// permissions, and it must work for a writable file in a folder we can't create files in.
@Suite struct SaveMetadataTests {
    private func tempDir() throws -> URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("fiensave-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func read(_ u: URL) throws -> String { try String(contentsOf: u, encoding: .utf8) }

    @Test func hardLinksStayLinked() throws {
        let d = try tempDir()
        let a = d.appendingPathComponent("a.txt"), b = d.appendingPathComponent("b.txt")
        try Data("old\n".utf8).write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        try TextBuffer("new\n").write(to: a, encoding: .utf8, lineEnding: .lf)
        #expect(try read(a) == "new\n")
        #expect(try read(b) == "new\n")
    }

    @Test func extendedAttributesAndPermissionsAreKept() throws {
        let d = try tempDir()
        let a = d.appendingPathComponent("a.txt")
        try Data("old\n".utf8).write(to: a)
        let value = Array("tagged".utf8)
        #expect(setxattr(a.path, "com.example.fien-test", value, value.count, 0, 0) == 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: a.path)
        try TextBuffer("new\n").write(to: a, encoding: .utf8, lineEnding: .lf)
        #expect(try read(a) == "new\n")
        var buf = [UInt8](repeating: 0, count: 64)
        let n = getxattr(a.path, "com.example.fien-test", &buf, buf.count, 0, 0)
        #expect(n == value.count && Array(buf.prefix(max(0, n))) == value)
        let perms = try FileManager.default.attributesOfItem(atPath: a.path)[.posixPermissions] as? NSNumber
        #expect(perms?.intValue == 0o640)
        // No temporary files left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: d.path) == ["a.txt"])
    }

    @Test func savesIntoReadOnlyFolders() throws {
        let d = try tempDir()
        let a = d.appendingPathComponent("a.txt")
        try Data("old content that is longer\n".utf8).write(to: a)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }
        try TextBuffer("new\n").write(to: a, encoding: .utf8, lineEnding: .crlf)
        #expect(try read(a) == "new\r\n")
    }

    @Test func encodingFailuresLeaveTheFileAlone() throws {
        let d = try tempDir()
        let a = d.appendingPathComponent("a.txt")
        try Data("old\n".utf8).write(to: a)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }
        #expect(throws: (any Error).self) {
            try TextBuffer("emoji 🙂\n").write(to: a, encoding: .windowsLatin1, lineEnding: .lf)
        }
        #expect(try read(a) == "old\n")
    }
}
