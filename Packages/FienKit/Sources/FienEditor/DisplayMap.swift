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
    public private(set) var folds: [Fold] = [] {
        didSet { recomputeFoldMaxEnd() }
    }
    /// foldMaxEnd[i] = max(folds[0...i].end). Folds are sorted by header; this makes
    /// `isHidden`/`visibleLine` binary searches even if folds overlap.
    private var foldMaxEnd: [Int] = []

    private var rowCounts: [Int32] = []   // only when wrapping
    private var tree: [Int] = []           // Fenwick over effective rows per line
    /// Set while a batch of edits deferred rebuilding `tree` (see `applyEdit(deferTreeRebuild:)`).
    private var treeDirty = false
    private var lineCount: Int = 1
    private struct WrapKey: Hashable {
        let hash: Int
        let length: Int
    }
    // Content-addressed (breaks depend only on bytes, width, tab size), two generations.
    private var wrapCache: [WrapKey: WrapBreaks] = [:]
    private var previousWrapCache: [WrapKey: WrapBreaks] = [:]
    private static let wrapCacheGeneration = 4096
    /// Number of wrap-break computations performed (test hook).
    public private(set) var wrapComputeCount = 0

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
        previousWrapCache.removeAll()
        folds = folds.filter { $0.end < lineCount && $0.header < $0.end }
        guard let w = wrapWidth else {
            rowCounts = []
            tree = []
            return
        }
        var counts = [Int32](repeating: 1, count: lineCount)
        buffer.forEachLine(0..<lineCount) { line, _, bytes in
            if bytes.count > w / 2 || bytes.contains(9) || bytes.contains(where: { $0 >= 0x80 }) {
                wrapComputeCount += 1
                counts[line] = Int32(DisplayMap.wrapBreaks(bytes, width: w, tabSize: tabSize).starts.count)
            }
            return true
        }
        rowCounts = counts
        rebuildTree()
    }

    private func rebuildTree() {
        treeDirty = false
        let n = lineCount
        tree = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { tree[i + 1] = Int(rowCounts[i]) }
        // Zero out hidden lines with one sweep over the folds (no per-line fold search).
        var hiddenFrom = 0
        for f in folds {
            let lo = max(f.header + 1, hiddenFrom), hi = min(f.end, n - 1)
            if lo <= hi { for l in lo...hi { tree[l + 1] = 0 } }
            hiddenFrom = max(hiddenFrom, hi + 1)
        }
        if n >= 1 {
            for i in 1...n {
                let j = i + (i & -i)
                if j <= n { tree[j] += tree[i] }
            }
        }
    }

    private func effectiveRows(_ line: Int) -> Int {
        isHidden(line) ? 0 : Int(rowCounts[line])
    }

    private func recomputeFoldMaxEnd() {
        foldMaxEnd.removeAll(keepingCapacity: true)
        var m = Int.min
        for f in folds { m = max(m, f.end); foldMaxEnd.append(m) }
    }

    /// Number of folds whose header is before `line`.
    private func foldsBefore(_ line: Int) -> Int {
        var a = 0, b = folds.count
        while a < b { let m = (a + b) / 2; if folds[m].header < line { a = m + 1 } else { b = m } }
        return a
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

    /// Updates after an edit replaced old lines `oldStartLine...oldEndLine` with new lines
    /// `oldStartLine...newEndLine` (inclusive line indices of the edited span).
    /// For a batch of edits use `apply(_:)`, which invalidates per edit rather than over their hull.
    public func applyEdit(buffer: TextBuffer, oldStartLine: Int, oldEndLine: Int, newEndLine: Int) {
        _ = applyEdit(buffer: buffer, oldStartLine: oldStartLine, oldEndLine: oldEndLine, newEndLine: newEndLine,
                      lineOffset: 0, newLineCount: buffer.lineCount, deferTreeRebuild: false, foldsOnly: false)
    }

    /// Updates after a batch of edits, one edit at a time: only folds touching an edit are dropped
    /// and only the lines each edit touched are re-wrapped (typing with carets far apart used to
    /// drop every fold between them and re-wrap every line in between).
    public func apply(_ change: EditorChange) {
        let edits = change.changes
        guard !edits.isEmpty else { return }
        let final = change.newBuffer
        // Edits are in application order (bottom-up). After edit i, the lines it produced appear in
        // the final buffer shifted by the line deltas of the edits applied after it (all above it).
        var shifts = [Int](repeating: 0, count: edits.count)
        var acc = 0
        for i in stride(from: edits.count - 1, through: 0, by: -1) {
            shifts[i] = acc
            acc += edits[i].newEnd.line - edits[i].oldEnd.line
        }
        var count = change.oldBuffer.lineCount
        var foldsOnly = false
        for (i, c) in edits.enumerated() {
            count += c.newEnd.line - c.oldEnd.line
            let ok = applyEdit(buffer: final, oldStartLine: c.start.line, oldEndLine: c.oldEnd.line, newEndLine: c.newEnd.line,
                               lineOffset: shifts[i], newLineCount: count, deferTreeRebuild: true, foldsOnly: foldsOnly)
            // A full rebuild (defensive path) already laid out the final buffer: just shift folds.
            if !ok { foldsOnly = true }
        }
        finishEdits()
        lineCount = final.lineCount
    }

    /// One edit of a batch. Lines `oldStartLine...newEndLine` (coordinates right after this edit)
    /// are read from `buffer` at `line + lineOffset`. Returns false if it fell back to a full rebuild.
    private func applyEdit(buffer: TextBuffer, oldStartLine: Int, oldEndLine: Int, newEndLine: Int,
                           lineOffset: Int, newLineCount: Int, deferTreeRebuild: Bool, foldsOnly: Bool) -> Bool {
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
        let oldFolds = folds
        let keptFolds = newFolds.filter { $0.end > $0.header }
        let foldsChanged = keptFolds != oldFolds
        if foldsChanged { folds = keptFolds }
        if foldsOnly { return true }
        let oldLineCount = lineCount
        lineCount = newLineCount
        guard let w = wrapWidth else { return true }
        if lineCount > DisplayMap.maxWrapLines {
            wrapWidth = nil
            rowCounts = []
            tree = []
            treeDirty = false
            return true
        }
        var replacement: [Int32] = []
        buffer.forEachLine((oldStartLine + lineOffset)..<(newEndLine + 1 + lineOffset)) { _, _, bytes in
            replacement.append(Int32(cachedBreaks(bytes, width: w).starts.count))
            return true
        }
        let hi = min(rowCounts.count, oldEndLine + 1)
        guard oldStartLine <= hi, replacement.count == newEndLine - oldStartLine + 1 else { rebuild(buffer); return false }
        if !treeDirty && delta == 0 && !foldsChanged && lineCount == oldLineCount && hi - oldStartLine == replacement.count {
            // Same lines, same folds: patch the Fenwick tree for the edited lines only.
            for (k, newCount) in replacement.enumerated() {
                let line = oldStartLine + k
                let old = rowCounts[line]
                guard old != newCount else { continue }
                rowCounts[line] = newCount
                if !isHidden(line) { fenwickAdd(line, Int(newCount) - Int(old)) }
            }
            return true
        }
        rowCounts.replaceSubrange(oldStartLine..<hi, with: replacement)
        if rowCounts.count != lineCount {
            // Defensive: recompute fully if bookkeeping diverged.
            rebuild(buffer)
            return false
        }
        if deferTreeRebuild { treeDirty = true } else { rebuildTree() }
        return true
    }

    private func finishEdits() {
        if treeDirty && wrapWidth != nil { rebuildTree() }
        treeDirty = false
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
        let k = foldsBefore(line)
        return k > 0 && foldMaxEnd[k - 1] >= line
    }

    /// First visual row of a line (hidden lines map to their fold header's row).
    public func row(forLine line: Int) -> Int {
        let l = visibleLine(for: line)
        if wrapWidth != nil { return fenwickPrefix(l) }
        return l - hiddenCount(before: l)
    }

    /// The visible line that represents `line` (its fold header if hidden).
    public func visibleLine(for line: Int) -> Int {
        let k = foldsBefore(line)
        if k > 0 && foldMaxEnd[k - 1] >= line {
            // First fold (by header) covering `line`: where the running max end first reaches it.
            var a = 0, b = k - 1
            while a < b { let m = (a + b) / 2; if foldMaxEnd[m] >= line { b = m } else { a = m + 1 } }
            return folds[a].header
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
        return cachedBreaks(bytes, width: w)
    }

    private func cachedBreaks(_ bytes: [UInt8], width w: Int) -> WrapBreaks {
        var h = Hasher()
        h.combine(bytes)
        let key = WrapKey(hash: h.finalize(), length: bytes.count)
        if let b = wrapCache[key] { return b }
        if let b = previousWrapCache.removeValue(forKey: key) { storeBreaks(key, b); return b }
        wrapComputeCount += 1
        let b = DisplayMap.wrapBreaks(bytes, width: w, tabSize: tabSize)
        storeBreaks(key, b)
        return b
    }

    private func storeBreaks(_ key: WrapKey, _ b: WrapBreaks) {
        if wrapCache.count >= DisplayMap.wrapCacheGeneration {
            previousWrapCache = wrapCache
            wrapCache = [:]
        }
        wrapCache[key] = b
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
