import Testing
@testable import FienGit

@Suite struct UnifiedDiffModelTests {
    func kinds(_ rows: [DiffRow]) -> String {
        rows.map { r in
            switch r.kind {
            case .hunkHeader: "H"
            case .context: "c"
            case .change: r.old != nil && r.new != nil ? "~" : r.old != nil ? "-" : "+"
            case .fold(let n): "[\(n)]"
            }
        }.joined()
    }

    let hunks = [DiffHunk(old: 2..<4, new: 2..<5), DiffHunk(old: 8..<8, new: 9..<10)]

    @Test func removedLinesComeBeforeAddedOnes() {
        let rows = DiffLayout.unifiedRows(oldCount: 10, newCount: 12, hunks: hunks)
        #expect(kinds(rows) == "ccH--+++ccccH+cc")
        let changes = rows.filter { if case .change = $0.kind { true } else { false } }
        #expect(changes.map(\.old) == [2, 3, nil, nil, nil, nil])
        #expect(changes.map(\.new) == [nil, nil, 2, 3, 4, 9])
        // Context rows keep both numbers.
        #expect(rows.last?.old == 9 && rows.last?.new == 11)
    }

    @Test func foldsAndHeadersAreKept() {
        let rows = DiffLayout.unifiedRows(oldCount: 20, newCount: 20, hunks: [DiffHunk(old: 10..<11, new: 10..<11)])
        #expect(kinds(rows) == "[7]cccH-+ccc[6]")
        #expect(rows[0].old == 0)
    }

    @Test func everyChangedLineAppearsOnce() {
        let side = DiffLayout.rows(oldCount: 10, newCount: 12, hunks: hunks)
        let uni = DiffLayout.unified(side)
        let all = DiffLayout.selection(in: side, from: 0, to: side.count - 1)
        let allUni = DiffLayout.selection(in: uni, from: 0, to: uni.count - 1)
        #expect(all == allUni)
        #expect(all == LineSelection(old: [2, 3], new: [2, 3, 4, 9]))
    }

    @Test func rangeSelectionMapsRowsToLines() {
        let rows = DiffLayout.unifiedRows(oldCount: 10, newCount: 12, hunks: hunks)
        // Rows 4…6: removed old 3, added new 2 and 3 (reversed order works too).
        #expect(DiffLayout.selection(in: rows, from: 6, to: 4) == LineSelection(old: [3], new: [2, 3]))
        // Context and header rows add nothing; out-of-range ends are clamped.
        #expect(DiffLayout.selection(in: rows, from: 0, to: 2).isEmpty)
        #expect(DiffLayout.selection(in: rows, from: 14, to: 99).isEmpty)
        // One side only.
        let side = DiffLayout.rows(oldCount: 10, newCount: 12, hunks: hunks)
        #expect(DiffLayout.selection(of: side[3], new: false) == LineSelection(old: [2]))
        #expect(DiffLayout.selection(of: side[3], old: false) == LineSelection(new: [2]))
    }

    @Test func matchingRowKeepsThePlaceAcrossLayouts() {
        let side = DiffLayout.rows(oldCount: 20, newCount: 21, hunks: [DiffHunk(old: 10..<11, new: 10..<12)])
        let uni = DiffLayout.unified(side)
        // Header → header.
        let h = side.firstIndex { $0.kind == .hunkHeader(index: 0) }!
        #expect(uni[DiffLayout.matchingRow(for: side[h], in: uni)!].kind == .hunkHeader(index: 0))
        // Paired change row (old 10 / new 10) → the removed old line 10.
        let u = DiffLayout.matchingRow(for: side[h + 1], in: uni)!
        #expect(uni[u].old == 10 && uni[u].new == nil)
        // Added-only unified row (new 11) → the side-by-side row with new 11.
        let added = uni.firstIndex { $0.new == 11 && $0.old == nil }!
        #expect(side[DiffLayout.matchingRow(for: uni[added], in: side)!].new == 11)
        // Fold → fold; context → same lines.
        #expect(DiffLayout.matchingRow(for: side[0], in: uni) == 0)
        let last = side.count - 1
        #expect(uni[DiffLayout.matchingRow(for: side[last], in: uni)!] == side[last])
    }
}
