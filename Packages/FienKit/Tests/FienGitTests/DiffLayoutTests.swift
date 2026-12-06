import Testing
@testable import FienGit

@Suite struct DiffLayoutTests {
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

    @Test func foldsLongUnchangedRuns() {
        // 20 lines, line 10 modified.
        let rows = DiffLayout.rows(oldCount: 20, newCount: 20, hunks: [DiffHunk(old: 10..<11, new: 10..<11)])
        #expect(kinds(rows) == "[7]cccH~ccc[6]")
        #expect(rows.first?.old == 0 && rows[1].old == 7)
        #expect(rows.last?.old == 14 && rows.last?.new == 14)
    }

    @Test func expandingAFoldShowsItsLines() {
        let rows = DiffLayout.rows(oldCount: 20, newCount: 20, hunks: [DiffHunk(old: 10..<11, new: 10..<11)], expanded: [0])
        #expect(kinds(rows) == "ccccccccccH~ccc[6]")
    }

    @Test func pairsUnevenHunksAndShiftsLaterLines() {
        // Two lines replaced by three, then one line inserted further down.
        let hunks = [DiffHunk(old: 2..<4, new: 2..<5), DiffHunk(old: 8..<8, new: 9..<10)]
        let rows = DiffLayout.rows(oldCount: 10, newCount: 12, hunks: hunks)
        #expect(kinds(rows) == "ccH~~+ccccH+cc")
        let inserted = rows.first { $0.kind == .change(hunk: 1) }
        #expect(inserted?.new == 9 && inserted?.old == nil)
        #expect(rows.last?.old == 9 && rows.last?.new == 11)
    }

    @Test func shortGapsAreNeverFolded() {
        let rows = DiffLayout.rows(oldCount: 9, newCount: 9, hunks: [DiffHunk(old: 0..<1, new: 0..<1), DiffHunk(old: 8..<9, new: 8..<9)])
        #expect(kinds(rows) == "H~cccccccH~")
    }
}
