import Foundation

/// Unified (single-column) diff rows, and the row ↔ line mapping both layouts share.
///
/// Unified rows reuse `DiffRow`: context rows carry both line numbers, and every `.change` row
/// carries exactly one side — a removed `old` line or an added `new` line. Within each run of a
/// hunk's changed lines the removed lines come first, then the added ones (as in `git diff`), so
/// the same `LineSelection` (old/new line numbers) drives staging in either layout.
extension DiffLayout {
    /// Unified rows for a diff with `hunks` (same folding rules as `rows`).
    public static func unifiedRows(oldCount: Int, newCount: Int, hunks: [DiffHunk], context: Int = 3,
                                   expanded: Set<Int> = []) -> [DiffRow] {
        unified(rows(oldCount: oldCount, newCount: newCount, hunks: hunks, context: context, expanded: expanded))
    }

    /// Converts side-by-side rows to unified rows: each run of paired change rows becomes its
    /// removed lines followed by its added lines; every other row is kept as is.
    public static func unified(_ sideBySide: [DiffRow]) -> [DiffRow] {
        var out: [DiffRow] = []
        out.reserveCapacity(sideBySide.count + sideBySide.count / 4)
        var i = 0
        while i < sideBySide.count {
            let row = sideBySide[i]
            guard case .change(let hunk) = row.kind else { out.append(row); i += 1; continue }
            var removed: [Int] = [], added: [Int] = []
            while i < sideBySide.count, sideBySide[i].kind == .change(hunk: hunk) {
                if let o = sideBySide[i].old { removed.append(o) }
                if let n = sideBySide[i].new { added.append(n) }
                i += 1
            }
            for o in removed { out.append(DiffRow(.change(hunk: hunk), old: o, new: nil)) }
            for n in added { out.append(DiffRow(.change(hunk: hunk), old: nil, new: n)) }
        }
        return out
    }

    /// The changed lines row `row` contributes to a selection. `old` / `new` limit it to one side
    /// (a side-by-side ⌥-click); context, header and fold rows contribute nothing.
    public static func selection(of row: DiffRow, old: Bool = true, new: Bool = true) -> LineSelection {
        guard case .change = row.kind else { return LineSelection() }
        var s = LineSelection()
        if old, let o = row.old { s.old.insert(o) }
        if new, let n = row.new { s.new.insert(n) }
        return s
    }

    /// The changed lines of rows `a` through `b` (either order; out-of-range indexes are skipped).
    public static func selection(in rows: [DiffRow], from a: Int, to b: Int, old: Bool = true, new: Bool = true) -> LineSelection {
        var s = LineSelection()
        guard !rows.isEmpty else { return s }
        let lo = max(0, min(a, b)), hi = min(rows.count - 1, max(a, b))
        guard lo <= hi else { return s }
        for i in lo...hi {
            let part = selection(of: rows[i], old: old, new: new)
            s.old.formUnion(part.old)
            s.new.formUnion(part.new)
        }
        return s
    }

    /// The index in `rows` showing the line that row `source` (from another layout of the same
    /// diff) shows, for keeping the scroll position when switching layouts. Headers match by
    /// hunk, folds by their first hidden line; a line falls back to the nearest row at or after it.
    public static func matchingRow(for source: DiffRow, in rows: [DiffRow]) -> Int? {
        guard !rows.isEmpty else { return nil }
        if case .hunkHeader(let h) = source.kind {
            return rows.firstIndex { $0.kind == .hunkHeader(index: h) }
        }
        if case .fold = source.kind {
            if let i = rows.firstIndex(where: { if case .fold = $0.kind { $0.old == source.old } else { false } }) { return i }
        }
        if let o = source.old, let i = rows.firstIndex(where: { $0.old == o }) { return i }
        if let n = source.new, let i = rows.firstIndex(where: { $0.new == n }) { return i }
        // Nearest row at or after the line (by old line first, then new).
        if let o = source.old, let i = rows.firstIndex(where: { ($0.old ?? -1) >= o }) { return i }
        if let n = source.new, let i = rows.firstIndex(where: { ($0.new ?? -1) >= n }) { return i }
        return nil
    }
}
