import FienBuffer
import FienEditor

/// 1-based line:column for the status bar. Lives here (rather than in FienApp) so it can be unit-tested.
public enum CaretPosition {
    /// Line and display column (both 1-based) of `offset`. Copies only the bytes between the line start and
    /// `offset` (not the whole line), so it stays cheap on very long lines.
    public static func lineColumn(of offset: Int, in buffer: TextBuffer, tabSize: Int) -> (line: Int, column: Int) {
        let line = buffer.line(at: offset)
        let start = buffer.lineStart(line)
        let prefix = buffer.bytes(in: start..<max(start, offset))
        return (line + 1, TextUnicode.displayColumn(ofByte: prefix.count, in: prefix, tabSize: tabSize) + 1)
    }
}
