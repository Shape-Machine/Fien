import Foundation
import FienBuffer

/// A folded region: `header` stays visible; lines `header+1 ... end` are hidden.
public struct Fold: Hashable, Sendable {
    public var header: Int
    public var end: Int
    public init(header: Int, end: Int) {
        self.header = header
        self.end = end
    }
    public var hidden: ClosedRange<Int> { (header + 1)...end }
}

/// Maps buffer lines to visual rows, accounting for soft wrap and folds.
public final class DisplayMap {
    public private(set) var wrapWidth: Int?
    public private(set) var tabSize: Int
    public private(set) var folds: [Fold] = []

    private var rowCounts: [Int32] = []   // only when wrapping
    private var tree: [Int] = []           // Fenwick over effective rows per line
    private var lineCount: Int = 1
    private var wrapCache: [Int: (hash: Int, breaks: WrapBreaks)] = [:]

    /// Maximum lines for which soft wrap is supported.
    public static let maxWrapLines = 2_000_000

    public init(tabSize: Int = 4) {
        self.tabSize = tabSize
    }

    public var isWrapping: Bool { wrapWidth != nil }

    // MARK: Configuration

    public func configure(buffer: TextBuffer, wrapWidth: Int?, tabSize: Int) {
        let w = wrapWidth.map { max(8, $0) }
        let effective = buffer.lineCount <= DisplayMap.maxWrapLines ? w : nil
        guard effective != self.wrapWidth || tabSize != self.tabSize || lineCount != buffer.lineCount || (effective != nil && rowCounts.count != buffer.lineCount) else { return }
        self.wrapWidth = effective
        self.tabSize = tabSize
        rebuild(buffer)
    }

    public func rebuild(_ buffer: TextBuffer) {
        lineCount = buffer.lineCount
        wrapCache.removeAll(keepingCapacity: true)
        folds = folds.filter { $0.end < lineCount && $0.header < $0.end }
        guard let w = wrapWidth else {
            rowCounts = []
            tree = []
            return
        }
        var counts = [Int32](repeating: 1, count: lineCount)
        buffer.forEachLine(0..<lineCount) { line, _, bytes in
            if bytes.count > w / 2 || bytes.contains(9) || bytes.contains(where: { $0 >= 0x80 }) {
                counts[line] = Int32(DisplayMap.wrapBreaks(bytes, width: w, tabSize: tabSize).starts.count)
            }
            return true
        }
        rowCounts = counts
        rebuildTree()
    }

    private func rebuildTree() {
        let n = lineCount
        tree = [Int](repeating: 0, count: n + 1)
        for i in 0..<n {
            tree[i + 1] += effectiveRows(i)
        }
        for i in 1...max(1, n) where i <= n {
            let j = i + (i & -i)
            if j <= n { tree[j] += tree[i] }
        }
    }

    private func effectiveRows(_ line: Int) -> Int {
        isHidden(line) ? 0 : Int(rowCounts[line])
    }

    private func fenwickAdd(_ i: Int, _ delta: Int) {
        var k = i + 1
        while k < tree.count { tree[k] += delta; k += k & -k }
    }

    private func fenwickPrefix(_ i: Int) -> Int {  // sum of [0, i)
        var k = min(i, lineCount)
        var s = 0
        while k > 0 { s += tree[k]; k -= k & -k }
        return s
    }

    /// Largest line index L such that prefix(L) <= row (i.e. the line containing that row).
    private func fenwickFind(_ row: Int) -> Int {
        var pos = 0
        var rem = row
        var step = 1
        while step * 2 <= lineCount { step *= 2 }
        while step > 0 {
            let next = pos + step
            if next <= lineCount && tree[next] <= rem {
                pos = next
                rem -= tree[next]
            }
            step /= 2
        }
        return min(pos, lineCount - 1)
    }

    // MARK: Updates

    /// Updates after an edit replaced old lines `oldLines` with new lines `newLines` (inclusive line indices of the edited span).
    public func applyEdit(buffer: TextBuffer, oldStartLine: Int, oldEndLine: Int, newEndLine: Int) {
        let delta = newEndLine - oldEndLine
        // Shift or drop folds.
        var newFolds: [Fold] = []
        for f in folds {
            if f.end < oldStartLine {
                newFolds.append(f)
            } else if f.header > oldEndLine {
                newFolds.append(Fold(header: f.header + delta, end: f.end + delta))
            } else if f.header < oldStartLine && f.end > oldEndLine {
                // Edit inside a fold body: keep it but adjust its end.
                newFolds.append(Fold(header: f.header, end: f.end + delta))
            } else if f.header == oldStartLine && oldStartLine == oldEndLine && newEndLine == oldEndLine {
                newFolds.append(f)  // edit on the header line only
            }
        }
        folds = newFolds.filter { $0.end > $0.header }
        lineCount = buffer.lineCount
        guard let w = wrapWidth else { return }
        if lineCount > DisplayMap.maxWrapLines {
            wrapWidth = nil
            rowCounts = []
            tree = []
            return
        }
        wrapCache.removeAll(keepingCapacity: true)
        var replacement: [Int32] = []
        buffer.forEachLine(oldStartLine..<(newEndLine + 1)) { _, _, bytes in
            replacement.append(Int32(DisplayMap.wrapBreaks(bytes, width: w, tabSize: tabSize).starts.count))
            return true
        }
        let hi = min(rowCounts.count, oldEndLine + 1)
        if oldStartLine <= hi {
            rowCounts.replaceSubrange(oldStartLine..<hi, with: replacement)
        }
        if rowCounts.count != lineCount {
            // Defensive: recompute fully if bookkeeping diverged.
            rebuild(buffer)
            return
        }
        rebuildTree()
    }

    // MARK: Queries

    public var rowCount: Int {
        if wrapWidth != nil { return fenwickPrefix(lineCount) }
        return lineCount - hiddenCount(before: lineCount)
    }

    private func hiddenCount(before line: Int) -> Int {
        var n = 0
        for f in folds {
            if f.header >= line { break }
            n += min(f.end, line - 1) - f.header
        }
        return n
    }

    public func isHidden(_ line: Int) -> Bool {
        for f in folds {
            if f.header >= line { return false }
            if line <= f.end { return true }
        }
        return false
    }

    /// First visual row of a line (hidden lines map to their fold header's row).
    public func row(forLine line: Int) -> Int {
        let l = visibleLine(for: line)
        if wrapWidth != nil { return fenwickPrefix(l) }
        return l - hiddenCount(before: l)
    }

    /// The visible line that represents `line` (its fold header if hidden).
    public func visibleLine(for line: Int) -> Int {
        for f in folds {
            if f.header >= line { break }
            if line <= f.end { return f.header }
        }
        return max(0, min(line, lineCount - 1))
    }

    /// (line, subrow) for a visual row.
    public func location(ofRow row: Int) -> (line: Int, subrow: Int) {
        let r = max(0, row)
        if wrapWidth != nil {
            let total = fenwickPrefix(lineCount)
            if r >= total { return (lineCount - 1, max(0, Int(rowCounts.last ?? 1) - 1)) }
            var line = fenwickFind(r)
            while line < lineCount - 1 && isHidden(line) { line += 1 }
            return (line, r - fenwickPrefix(line))
        }
        // No wrap: walk folds.
        var line = r
        for f in folds {
            if f.header < line { line += f.end - f.header } else { break }
        }
        return (min(line, lineCount - 1), 0)
    }

    public func rows(inLine line: Int) -> Int {
        if isHidden(line) { return 0 }
        return wrapWidth == nil ? 1 : Int(rowCounts[min(line, rowCounts.count - 1)])
    }

    /// Wrap breaks for a line (cached by content).
    public func breaks(forLine line: Int, bytes: [UInt8]) -> WrapBreaks {
        guard let w = wrapWidth else { return WrapBreaks(starts: [0], indent: 0) }
        var h = Hasher()
        h.combine(bytes)
        let hash = h.finalize()
        if let c = wrapCache[line], c.hash == hash { return c.breaks }
        let b = DisplayMap.wrapBreaks(bytes, width: w, tabSize: tabSize)
        if wrapCache.count > 4096 { wrapCache.removeAll(keepingCapacity: true) }
        wrapCache[line] = (hash, b)
        return b
    }

    // MARK: Folding

    public func fold(_ f: Fold) {
        guard f.end > f.header, f.end < lineCount else { return }
        // Remove folds nested inside or overlapping; keep outer folds.
        if folds.contains(where: { $0.header <= f.header && $0.end >= f.end }) { return }
        folds.removeAll { $0.header >= f.header && $0.end <= f.end }
        folds.append(f)
        folds.sort { $0.header < $1.header }
        if wrapWidth != nil { rebuildTree() }
    }

    @discardableResult
    public func unfold(containing line: Int) -> Bool {
        let before = folds.count
        folds.removeAll { $0.header == line || ($0.header < line && line <= $0.end) }
        if wrapWidth != nil { rebuildTree() }
        return folds.count != before
    }

    public func unfoldAll() {
        folds.removeAll()
        if wrapWidth != nil { rebuildTree() }
    }

    public func fold(atHeader line: Int) -> Fold? { folds.first { $0.header == line } }

    // MARK: Wrap computation

    public struct WrapBreaks: Sendable, Hashable {
        /// Byte columns where each visual row starts (first is 0).
        public var starts: [Int]
        /// Display-column indent applied to continuation rows.
        public var indent: Int
        public init(starts: [Int], indent: Int) {
            self.starts = starts
            self.indent = indent
        }
    }

    public static func wrapBreaks(_ line: [UInt8], width w: Int, tabSize: Int) -> WrapBreaks {
        var leading = 0
        for b in line {
            if b == 32 { leading += 1 } else if b == 9 { leading += tabSize - leading % tabSize } else { break }
        }
        let indent = leading < w / 2 ? leading : 0
        var starts = [0]
        var col = 0
        var rowStart = 0
        var lastBreak = -1
        var colAtLastBreak = 0
        var offset = 0

        func visit(_ width: Int, _ len: Int, _ isSpace: Bool, _ isBreakAfter: Bool) {
            if col + width > w && offset > rowStart {
                if lastBreak > rowStart {
                    starts.append(lastBreak)
                    col = indent + (col - colAtLastBreak)
                    rowStart = lastBreak
                } else {
                    starts.append(offset)
                    col = indent
                    rowStart = offset
                }
                lastBreak = -1
            }
            col += width
            offset += len
            if isSpace || isBreakAfter {
                lastBreak = offset
                colAtLastBreak = col
            }
        }

        var i = 0
        while i < line.count {
            let b = line[i]
            if b < 0x80 {
                let width = b == 9 ? tabSize - col % tabSize : 1
                visit(width, 1, b == 32 || b == 9, b == 44 || b == 45 || b == 47 || b == 59)
                i += 1
            } else {
                break
            }
        }
        if i < line.count {
            for ch in String(decoding: line[i...], as: UTF8.self) {
                let width = ch == "\t" ? tabSize - col % tabSize : TextUnicode.width(of: ch)
                let isSpace = ch == " " || ch == "\t"
                let wide = width == 2
                visit(width, ch.utf8.count, isSpace, wide)
            }
        }
        return WrapBreaks(starts: starts, indent: indent)
    }
}
