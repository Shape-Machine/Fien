import FienBuffer
import FienEditor

// Block-level structure of a Markdown document for the inline live preview: one small class per
// line (heading, fence, table row...), kept up to date incrementally so typing doesn't rescan
// the whole document. Inline syntax (emphasis, links...) is parsed per visible line elsewhere
// (`MarkdownInline`).

/// An open code fence (or YAML front matter, `char == "-"`). `char == 0` means none.
struct MDFence: Hashable, Sendable {
    var char: UInt8 = 0
    var len: UInt8 = 0
    var indent: UInt8 = 0
    var isOpen: Bool { char != 0 }
    var isFrontMatter: Bool { char == UInt8(ascii: "-") }
}

enum MDBlockKind: UInt8, Sendable {
    case blank, text, listItem, quote, heading, setextUnderline
    case fenceOpen, fenceClose, code
    case hr, tableHeader, tableDelimiter, tableRow
}

/// What the live preview needs to know about one line without re-reading its neighbours.
struct MDLineClass: Hashable, Sendable {
    var kind: MDBlockKind = .blank
    /// Heading level 1...6 (ATX or setext), 0 otherwise.
    var level: UInt8 = 0
    /// Fence state at the start of the line.
    var fenceBefore = MDFence()
    /// Fence state after the line.
    var fenceAfter = MDFence()
    /// Table cells on the line (0 when it has no unescaped pipe).
    var cells: UInt8 = 0
    /// The line contains `![` (a possible image).
    var hasImage = false

    var isTable: Bool { kind == .tableHeader || kind == .tableDelimiter || kind == .tableRow }
    var isCodeBlock: Bool { kind == .fenceOpen || kind == .fenceClose || kind == .code }
}

/// Per-line block classes for a whole document.
final class MarkdownBlockMap {
    private(set) var classes: [MDLineClass] = []
    /// Editor version the classes describe.
    var version: Int = -1
    /// Lines (re)classified by the last update (test hook: incremental updates stay small).
    private(set) var lastScanCount = 0

    /// Documents with more lines than this aren't scanned (live preview turns off).
    static let maxLines = 400_000

    init() {}

    init(buffer: TextBuffer, version: Int) {
        rebuild(buffer, version: version)
    }

    func rebuild(_ buffer: TextBuffer, version: Int) {
        classes = []
        classes.reserveCapacity(buffer.lineCount)
        lastScanCount = 0
        scan(buffer, from: 0, resyncAfter: Int.max, old: [], delta: 0)
        self.version = version
    }

    /// Updates for an edit batch: rescans from the first edited line until the classes agree with
    /// the old ones again (a fence opened or closed by the edit changes everything below it).
    func apply(_ change: EditorChange) {
        let edits = change.changes
        let buffer = change.newBuffer
        guard !edits.isEmpty, classes.count == change.oldBuffer.lineCount else { rebuild(buffer, version: change.version); return }
        // Edits are in application order (bottom-up): each one's start line is unaffected by the
        // ones applied before it (all below), and its new end shifts by the deltas of later ones.
        var first = Int.max
        var lastNew = 0
        var acc = 0
        for c in edits.reversed() {
            first = min(first, c.start.line)
            lastNew = max(lastNew, c.newEnd.line + acc)
            acc += c.newEnd.line - c.oldEnd.line
        }
        let delta = buffer.lineCount - change.oldBuffer.lineCount
        let old = classes
        // Front matter at the top depends on a closing line further down: rescan from the top.
        let firstLineIsDashes = Self.isFrontMatterFence(buffer.lineBytes(0))
        let start = firstLineIsDashes ? 0 : max(0, min(first, old.count) - 1)
        classes.removeSubrange(start...)
        lastScanCount = 0
        scan(buffer, from: start, resyncAfter: lastNew, old: old, delta: delta)
        version = change.version
        if classes.count != buffer.lineCount { rebuild(buffer, version: change.version) }
    }

    /// Classifies lines from `start` on, appending to `classes`. After `resyncAfter`, stops as
    /// soon as a line's class equals the old class of the same line (`old[line - delta]`) and
    /// copies the rest of `old`.
    private func scan(_ buffer: TextBuffer, from start: Int, resyncAfter: Int, old: [MDLineClass], delta: Int) {
        var resyncedAt: Int?
        let lineCount = buffer.lineCount
        buffer.forEachLine(start..<lineCount) { line, _, bytes in
            let c = classify(bytes, line: line, buffer: buffer)
            classes.append(c)
            lastScanCount += 1
            if line > resyncAfter {
                let o = line - delta
                if o > 0, o < old.count, old[o] == c, old[o - 1] == classes[line - 1] {
                    resyncedAt = o
                    return false
                }
            }
            return true
        }
        if let o = resyncedAt, o + 1 < old.count { classes.append(contentsOf: old[(o + 1)...]) }
    }

    /// Classifies one line given the classes of the lines before it (may upgrade the previous
    /// line: a table header or setext heading is only known from the line after it).
    private func classify(_ bytes: [UInt8], line: Int, buffer: TextBuffer) -> MDLineClass {
        let prevIndex = line - 1
        let prev: MDLineClass? = prevIndex >= 0 && prevIndex < classes.count ? classes[prevIndex] : nil
        let fence = prev?.fenceAfter ?? MDFence()
        var c = MDLineClass(fenceBefore: fence, fenceAfter: fence)
        c.hasImage = MDScan.contains(bytes, UInt8(ascii: "!"), UInt8(ascii: "["))

        if fence.isOpen {
            if fence.isFrontMatter {
                let t = MDScan.trimmed(bytes)
                if t.elementsEqual("---".utf8) || t.elementsEqual("...".utf8) {
                    c.kind = .fenceClose; c.fenceAfter = MDFence()
                } else { c.kind = .code }
            } else if MDScan.isClosingFence(bytes, fence) {
                c.kind = .fenceClose; c.fenceAfter = MDFence()
            } else {
                c.kind = .code
            }
            return c
        }
        if MDScan.isBlank(bytes) { c.kind = .blank; return c }
        if line == 0 && Self.isFrontMatterFence(bytes) && Self.hasFrontMatterEnd(buffer) {
            c.kind = .fenceOpen
            c.fenceAfter = MDFence(char: UInt8(ascii: "-"), len: 3, indent: 0)
            return c
        }
        let (indent, i) = MDScan.indentation(bytes)
        if indent >= 4 {
            // No indented code blocks: indented lines are usually list continuations.
            c.kind = prev.map { $0.isTable && MDScan.hasPipe(bytes) } == true ? .tableRow : .text
            if c.kind == .tableRow { c.cells = UInt8(min(255, MDTable.cellRanges(bytes).count)) }
            return c
        }
        if let level = MDScan.atxLevel(bytes, at: i) { c.kind = .heading; c.level = UInt8(level); return c }
        if let f = MDScan.openingFence(bytes, at: i, indent: indent) { c.kind = .fenceOpen; c.fenceAfter = f; return c }

        if MDScan.hasPipe(bytes) {
            let cells = MDTable.cellRanges(bytes).count
            c.cells = UInt8(min(255, cells))
            if let p = prev {
                if (p.kind == .text) && p.cells > 0 && MDTable.isDelimiterRow(bytes) && Int(p.cells) == cells {
                    c.kind = .tableDelimiter
                    classes[prevIndex].kind = .tableHeader
                    return c
                }
                if p.kind == .tableDelimiter || p.kind == .tableRow {
                    c.kind = .tableRow
                    return c
                }
            }
        }
        // Setext underline (only directly under a paragraph line), else a thematic break.
        if let p = prev, p.kind == .text, let level = MDScan.setextLevel(bytes, at: i) {
            c.kind = .setextUnderline
            c.level = UInt8(level)
            classes[prevIndex].kind = .heading
            classes[prevIndex].level = UInt8(level)
            return c
        }
        if MDScan.isThematicBreak(bytes, at: i) { c.kind = .hr; return c }
        if i < bytes.count && bytes[i] == UInt8(ascii: ">") { c.kind = .quote; return c }
        if MDScan.listMarker(bytes, at: i) != nil { c.kind = .listItem; return c }
        c.kind = .text
        return c
    }

    static func isFrontMatterFence(_ bytes: [UInt8]) -> Bool {
        MDScan.trimmedTrailing(bytes).elementsEqual("---".utf8)
    }

    /// A front matter block needs its closing `---` / `...` within the first lines.
    static func hasFrontMatterEnd(_ buffer: TextBuffer) -> Bool {
        var found = false
        buffer.forEachLine(1..<min(buffer.lineCount, 200)) { _, _, b in
            let t = MDScan.trimmed(b)
            if t.elementsEqual("---".utf8) || t.elementsEqual("...".utf8) { found = true; return false }
            return true
        }
        return found
    }

    // MARK: Block queries

    /// Lines of the fenced code block containing `line` (fences included), if any.
    func codeBlock(containing line: Int) -> ClosedRange<Int>? {
        guard line >= 0, line < classes.count, classes[line].isCodeBlock else { return nil }
        var lo = line
        while lo > 0 && classes[lo].kind != .fenceOpen { lo -= 1 }
        var hi = lo + 1
        while hi < classes.count && classes[hi].kind == .code { hi += 1 }
        if hi >= classes.count || classes[hi].kind != .fenceClose { hi -= 1 }
        return lo...max(lo, hi)
    }

    /// Lines of the table containing `line`, if any.
    func table(containing line: Int) -> ClosedRange<Int>? {
        guard line >= 0, line < classes.count, classes[line].isTable else { return nil }
        var lo = line
        while lo > 0 && classes[lo].kind != .tableHeader && classes[lo - 1].isTable { lo -= 1 }
        var hi = line
        while hi + 1 < classes.count && (classes[hi + 1].kind == .tableRow || classes[hi + 1].kind == .tableDelimiter) { hi += 1 }
        return lo...hi
    }
}

/// Small byte-level scanners shared by the block and inline parsers.
enum MDScan {
    static let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")

    static func isBlank(_ b: [UInt8]) -> Bool { b.allSatisfy { $0 == space || $0 == tab } }

    static func trimmed(_ b: [UInt8]) -> ArraySlice<UInt8> {
        var lo = 0, hi = b.count
        while lo < hi && (b[lo] == space || b[lo] == tab) { lo += 1 }
        while hi > lo && (b[hi - 1] == space || b[hi - 1] == tab) { hi -= 1 }
        return b[lo..<hi]
    }

    static func trimmedTrailing(_ b: [UInt8]) -> ArraySlice<UInt8> {
        var hi = b.count
        while hi > 0 && (b[hi - 1] == space || b[hi - 1] == tab) { hi -= 1 }
        return b[0..<hi]
    }

    /// (indent in columns, index of the first non-blank byte).
    static func indentation(_ b: [UInt8]) -> (Int, Int) {
        var col = 0, i = 0
        while i < b.count {
            if b[i] == space { col += 1 } else if b[i] == tab { col += 4 - col % 4 } else { break }
            i += 1
        }
        return (col, i)
    }

    static func contains(_ b: [UInt8], _ x: UInt8, _ y: UInt8) -> Bool {
        guard b.count >= 2 else { return false }
        for i in 0..<(b.count - 1) where b[i] == x && b[i + 1] == y { return true }
        return false
    }

    static func hasPipe(_ b: [UInt8]) -> Bool {
        var i = 0
        while i < b.count {
            if b[i] == UInt8(ascii: "\\") { i += 2; continue }
            if b[i] == UInt8(ascii: "|") { return true }
            i += 1
        }
        return false
    }

    static func atxLevel(_ b: [UInt8], at i: Int) -> Int? {
        var n = 0
        while i + n < b.count && b[i + n] == UInt8(ascii: "#") { n += 1 }
        guard n >= 1 && n <= 6 else { return nil }
        if i + n == b.count || b[i + n] == space || b[i + n] == tab { return n }
        return nil
    }

    static func openingFence(_ b: [UInt8], at i: Int, indent: Int) -> MDFence? {
        guard i < b.count, b[i] == UInt8(ascii: "`") || b[i] == UInt8(ascii: "~") else { return nil }
        let ch = b[i]
        var n = 0
        while i + n < b.count && b[i + n] == ch { n += 1 }
        guard n >= 3 else { return nil }
        if ch == UInt8(ascii: "`") && b[(i + n)...].contains(UInt8(ascii: "`")) { return nil }
        return MDFence(char: ch, len: UInt8(min(n, 255)), indent: UInt8(min(indent, 3)))
    }

    static func isClosingFence(_ b: [UInt8], _ f: MDFence) -> Bool {
        let (indent, i) = indentation(b)
        guard indent < 4 else { return false }
        var n = 0
        while i + n < b.count && b[i + n] == f.char { n += 1 }
        guard n >= Int(f.len) else { return false }
        return b[(i + n)...].allSatisfy { $0 == space || $0 == tab }
    }

    /// `===` → 1, `---` → 2 (only the marker character, optionally followed by blanks).
    static func setextLevel(_ b: [UInt8], at i: Int) -> Int? {
        guard i < b.count, b[i] == UInt8(ascii: "=") || b[i] == UInt8(ascii: "-") else { return nil }
        let ch = b[i]
        var j = i
        while j < b.count && b[j] == ch { j += 1 }
        guard b[j...].allSatisfy({ $0 == space || $0 == tab }) else { return nil }
        return ch == UInt8(ascii: "=") ? 1 : 2
    }

    static func isThematicBreak(_ b: [UInt8], at i: Int) -> Bool {
        guard i < b.count, b[i] == UInt8(ascii: "-") || b[i] == UInt8(ascii: "*") || b[i] == UInt8(ascii: "_") else { return false }
        let ch = b[i]
        var n = 0
        for x in b[i...] {
            if x == ch { n += 1 } else if x != space && x != tab { return false }
        }
        return n >= 3
    }

    /// Byte range of a list marker (`-`, `*`, `+`, `1.`, `1)`) starting at `i`, when followed by
    /// a blank or the end of the line.
    static func listMarker(_ b: [UInt8], at i: Int) -> Range<Int>? {
        guard i < b.count else { return nil }
        let c = b[i]
        if c == UInt8(ascii: "-") || c == UInt8(ascii: "*") || c == UInt8(ascii: "+") {
            if i + 1 == b.count || b[i + 1] == space || b[i + 1] == tab { return i..<(i + 1) }
            return nil
        }
        var j = i
        while j < b.count && j - i < 9 && b[j] >= UInt8(ascii: "0") && b[j] <= UInt8(ascii: "9") { j += 1 }
        guard j > i, j < b.count, b[j] == UInt8(ascii: ".") || b[j] == UInt8(ascii: ")") else { return nil }
        if j + 1 == b.count || b[j + 1] == space || b[j + 1] == tab { return i..<(j + 1) }
        return nil
    }
}
