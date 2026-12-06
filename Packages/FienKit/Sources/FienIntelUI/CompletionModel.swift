import Foundation
import FienLSP

/// Filtering and ranking of completion items (UI-independent).
public struct CompletionModel: Sendable {
    public struct Entry: Sendable, Equatable {
        /// Index into `items`.
        public var index: Int
        public var match: FuzzyMatch
        /// UTF-16 offsets in the item's label to emphasize.
        public var labelPositions: [Int]
    }

    /// What a `filter(_:)` call changed, so the UI can skip work.
    public enum FilterChange: Sendable, Equatable {
        /// Same entries (indices, order and highlight positions).
        case unchanged
        /// Same items in the same order; only match highlights/scores differ (no re-measure needed).
        case highlightsOnly
        /// Different item set or order.
        case changed
    }

    /// Per-item data precomputed once (filtering runs on every keystroke).
    struct Keys: Sendable {
        var filter: [UInt16]
        /// nil when the label equals the filter text.
        var label: [UInt16]?
        var sort: String

        init(_ item: CompletionItem) {
            let ft = item.effectiveFilterText
            filter = Array(ft.utf16)
            label = ft == item.label ? nil : Array(item.label.utf16)
            sort = item.sortText ?? item.label
        }
    }

    public private(set) var items: [CompletionItem]
    public private(set) var filtered: [Entry] = []
    public private(set) var query: String = ""
    private var keys: [Keys]
    /// Query whose result `filtered` holds (nil = no valid result to narrow from).
    private var lastQuery: String?
    /// Number of candidates examined by the last `filter` call (for tests/diagnostics).
    public private(set) var lastCandidateCount = 0

    public init(items: [CompletionItem]) {
        self.items = items
        self.keys = items.map(Keys.init)
    }

    public mutating func replaceItem(at index: Int, with item: CompletionItem) {
        guard items.indices.contains(index) else { return }
        let old = items[index]
        items[index] = item
        if old.effectiveFilterText != item.effectiveFilterText || old.label != item.label || old.sortText != item.sortText {
            keys[index] = Keys(item)
            lastQuery = nil  // previous results can't be narrowed safely any more
        }
    }

    /// Filters by `query` and sorts: exact-case prefix > case-insensitive prefix > fuzzy (by score), then
    /// `sortText`, then label.
    ///
    /// When `query` extends the previous query, only the previous matches are re-examined: a candidate that
    /// matches a pattern also matches every prefix of it (prefix tier and greedy subsequence both are
    /// monotonic), so the result equals a full pass.
    @discardableResult
    public mutating func filter(_ query: String) -> FilterChange {
        let p = Array(query.utf16)
        let candidates: [Int]
        if let last = lastQuery, query.utf16.starts(with: last.utf16) {
            candidates = filtered.map(\.index).sorted()
        } else {
            candidates = Array(items.indices)
        }
        lastCandidateCount = candidates.count
        var out: [Entry] = []
        out.reserveCapacity(candidates.count)
        for i in candidates {
            let k = keys[i]
            guard let m = FuzzyMatch.match(utf16: p, in: k.filter) else { continue }
            var positions = m.positions
            if let label = k.label {
                positions = FuzzyMatch.match(utf16: p, in: label)?.positions ?? []
            }
            out.append(Entry(index: i, match: m, labelPositions: positions))
        }
        let keys = self.keys
        let items = self.items
        out.sort { a, b in
            if a.match.tier != b.match.tier { return a.match.tier > b.match.tier }
            if a.match.tier == .fuzzy, a.match.score != b.match.score { return a.match.score > b.match.score }
            let sa = keys[a.index].sort, sb = keys[b.index].sort
            if sa != sb { return sa < sb }
            let la = items[a.index].label, lb = items[b.index].label
            if la != lb { return la < lb }
            return a.index < b.index
        }
        let change: FilterChange
        if out == filtered {
            change = .unchanged
        } else if out.count == filtered.count, zip(out, filtered).allSatisfy({ $0.index == $1.index }) {
            change = .highlightsOnly
        } else {
            change = .changed
        }
        self.query = query
        lastQuery = query
        filtered = out
        return change
    }

    /// Index into `filtered` that should be selected initially (a `preselect` item, else the first).
    public var initialSelection: Int {
        if query.isEmpty, let p = filtered.firstIndex(where: { items[$0.index].preselect == true }) { return p }
        return 0
    }
}
