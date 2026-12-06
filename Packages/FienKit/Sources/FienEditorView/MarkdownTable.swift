import Foundation
import FienEditor

/// GFM pipe tables: cell splitting, delimiter rows and column layout for rendering.
enum MDTable {
    enum Alignment: Sendable, Hashable { case none, left, center, right }

    /// A table row split into cells. `gaps` has `cells.count + 1` entries: the bytes before the
    /// first cell (leading blanks and pipe), between cells (blanks, pipe, blanks) and after the
    /// last one. Gaps and cells tile the line exactly.
    struct Row: Hashable, Sendable {
        var cells: [Range<Int>]
        var gaps: [Range<Int>]
    }

    static func pipePositions(_ b: [UInt8]) -> [Int] {
        var out: [Int] = []
        var i = 0
        while i < b.count {
            if b[i] == UInt8(ascii: "\\") { i += 2; continue }
            if b[i] == UInt8(ascii: "|") { out.append(i) }
            i += 1
        }
        return out
    }

    static func split(_ b: [UInt8]) -> Row {
        let pipes = pipePositions(b)
        func isBlank(_ x: UInt8) -> Bool { x == MDScan.space || x == MDScan.tab }
        var first = 0
        while first < b.count && isBlank(b[first]) { first += 1 }
        var last = b.count - 1
        while last >= 0 && isBlank(b[last]) { last -= 1 }
        let hasLeading = pipes.first == first
        let hasTrailing = pipes.last == last && last >= 0 && (pipes.count > 1 || !hasLeading)
        var bounds: [Int] = [hasLeading ? first : -1]
        for p in pipes where !(hasLeading && p == first) && !(hasTrailing && p == last) { bounds.append(p) }
        bounds.append(hasTrailing ? last : b.count)
        var cells: [Range<Int>] = []
        for k in 0..<(bounds.count - 1) {
            var lo = bounds[k] + 1, hi = bounds[k + 1]
            while lo < hi && isBlank(b[lo]) { lo += 1 }
            while hi > lo && isBlank(b[hi - 1]) { hi -= 1 }
            cells.append(lo..<hi)
        }
        var gaps: [Range<Int>] = []
        var prevEnd = 0
        for c in cells { gaps.append(prevEnd..<c.lowerBound); prevEnd = c.upperBound }
        gaps.append(prevEnd..<b.count)
        return Row(cells: cells, gaps: gaps)
    }

    static func cellRanges(_ b: [UInt8]) -> [Range<Int>] { split(b).cells }

    /// `| --- | :--: |`: every cell is `:?-+:?` and the line has a pipe.
    static func isDelimiterRow(_ b: [UInt8]) -> Bool {
        guard MDScan.hasPipe(b) else { return false }
        let row = split(b)
        guard !row.cells.isEmpty else { return false }
        for c in row.cells {
            var s = b[c]
            if s.first == UInt8(ascii: ":") { s = s.dropFirst() }
            if s.last == UInt8(ascii: ":") { s = s.dropLast() }
            guard !s.isEmpty, s.allSatisfy({ $0 == UInt8(ascii: "-") }) else { return false }
        }
        return true
    }

    static func alignments(_ b: [UInt8]) -> [Alignment] {
        split(b).cells.map { c in
            let s = b[c]
            let l = s.first == UInt8(ascii: ":"), r = s.last == UInt8(ascii: ":") && s.count > 1
            switch (l, r) {
            case (true, true): return .center
            case (true, false): return .left
            case (false, true): return .right
            default: return .none
            }
        }
    }

    /// Display width (columns) of `range` in `b`, without the bytes in `hidden`, plus the
    /// widths of replacement strings inside it.
    static func renderedWidth(_ b: [UInt8], _ range: Range<Int>, hidden: [Range<Int>], replacements: [MDReplacement]) -> Int {
        var w = 0
        var i = range.lowerBound
        while i < range.upperBound {
            if let h = hidden.first(where: { $0.contains(i) }) { i = h.upperBound; continue }
            if let r = replacements.first(where: { $0.range.lowerBound == i && !$0.range.isEmpty }) {
                w += r.text.unicodeScalars.reduce(0) { $0 + TextUnicode.width(of: $1) }
                i = r.range.upperBound
                continue
            }
            let x = b[i]
            if x < 0x80 { w += 1; i += 1; continue }
            var len = 1
            if x & 0xE0 == 0xC0 { len = 2 } else if x & 0xF0 == 0xE0 { len = 3 } else if x & 0xF8 == 0xF0 { len = 4 }
            len = min(len, range.upperBound - i)
            if let sc = String(decoding: b[i..<(i + len)], as: UTF8.self).unicodeScalars.first { w += TextUnicode.width(of: sc) }
            i += len
        }
        return w
    }

    /// Column widths and alignments for a whole table, from each row's rendered cell widths.
    struct Layout: Hashable, Sendable {
        var widths: [Int]
        var alignments: [Alignment]
        /// Line of the header row and of the last row.
        var lines: ClosedRange<Int>
    }

    static func layout(rows: [[Int]], alignments: [Alignment], lines: ClosedRange<Int>) -> Layout {
        let n = max(alignments.count, rows.map(\.count).max() ?? 0)
        var widths = [Int](repeating: 1, count: n)
        for r in rows { for (k, w) in r.enumerated() where k < n { widths[k] = max(widths[k], w) } }
        return Layout(widths: widths, alignments: alignments, lines: lines)
    }
}
