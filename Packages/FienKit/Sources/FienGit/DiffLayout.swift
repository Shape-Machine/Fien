import Foundation

/// One row of a side-by-side diff: old and new lines aligned, with hunk headers and folded runs
/// of unchanged lines.
public struct DiffRow: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// Above hunk `index`: where the hunk's actions live.
        case hunkHeader(index: Int)
        /// An unchanged line, shown on both sides.
        case context
        /// A changed line: `old` deleted and/or `new` added (either may be nil).
        case change(hunk: Int)
        /// `count` unchanged lines hidden, starting at `old` / `new`.
        case fold(count: Int)
    }

    public var kind: Kind
    public var old: Int?
    public var new: Int?

    public init(_ kind: Kind, old: Int?, new: Int?) {
        self.kind = kind
        self.old = old
        self.new = new
    }
}

public enum DiffLayout {
    /// Rows for a diff with `hunks` between texts of `oldCount` and `newCount` lines. Each hunk
    /// keeps `context` unchanged lines on either side; longer unchanged runs fold into one row
    /// unless their first hidden old line is in `expanded`.
    public static func rows(oldCount: Int, newCount: Int, hunks: [DiffHunk], context: Int = 3,
                            expanded: Set<Int> = []) -> [DiffRow] {
        var rows: [DiffRow] = []
        var o = 0, n = 0
        func gap(to oEnd: Int, first: Bool, last: Bool) {
            let len = max(0, oEnd - o)
            let head = first ? 0 : min(context, len)
            let tail = last ? 0 : min(context, len - head)
            var hidden = len - head - tail
            // Folding a single line saves nothing.
            if hidden < 2 || expanded.contains(o + head) { hidden = 0 }
            let shownHead = hidden == 0 ? len : head
            for k in 0..<shownHead { rows.append(DiffRow(.context, old: o + k, new: n + k)) }
            if hidden > 0 {
                rows.append(DiffRow(.fold(count: hidden), old: o + head, new: n + head))
                for k in (len - tail)..<len { rows.append(DiffRow(.context, old: o + k, new: n + k)) }
            }
            o += len
            n += len
        }
        for (i, h) in hunks.enumerated() {
            gap(to: h.old.lowerBound, first: i == 0, last: false)
            rows.append(DiffRow(.hunkHeader(index: i), old: nil, new: nil))
            let pairs = max(h.old.count, h.new.count)
            for k in 0..<pairs {
                rows.append(DiffRow(.change(hunk: i),
                                    old: k < h.old.count ? h.old.lowerBound + k : nil,
                                    new: k < h.new.count ? h.new.lowerBound + k : nil))
            }
            o = h.old.upperBound
            n = h.new.upperBound
        }
        if !hunks.isEmpty { gap(to: oldCount, first: false, last: true) }
        _ = newCount
        return rows
    }
}
