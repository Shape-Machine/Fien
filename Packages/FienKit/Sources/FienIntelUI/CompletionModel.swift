import Foundation
import FienLSP

/// Filtering and ranking of completion items (UI-independent).
public struct CompletionModel: Sendable {
    public struct Entry: Sendable {
        /// Index into `items`.
        public var index: Int
        public var match: FuzzyMatch
        /// UTF-16 offsets in the item's label to emphasize.
        public var labelPositions: [Int]
    }

    public private(set) var items: [CompletionItem]
    public private(set) var filtered: [Entry] = []
    public private(set) var query: String = ""

    public init(items: [CompletionItem]) {
        self.items = items
    }

    public mutating func replaceItem(at index: Int, with item: CompletionItem) {
        guard items.indices.contains(index) else { return }
        items[index] = item
    }

    /// Filters by `query` and sorts: exact-case prefix > case-insensitive prefix > fuzzy (by score), then
    /// `sortText`, then label.
    public mutating func filter(_ query: String) {
        self.query = query
        var out: [Entry] = []
        out.reserveCapacity(items.count)
        for (i, item) in items.enumerated() {
            let filterText = item.effectiveFilterText
            guard let m = FuzzyMatch.match(query, in: filterText) else { continue }
            var positions = m.positions
            if filterText != item.label {
                positions = FuzzyMatch.match(query, in: item.label)?.positions ?? []
            }
            out.append(Entry(index: i, match: m, labelPositions: positions))
        }
        let items = self.items
        out.sort { a, b in
            if a.match.tier != b.match.tier { return a.match.tier > b.match.tier }
            if a.match.tier == .fuzzy, a.match.score != b.match.score { return a.match.score > b.match.score }
            let ia = items[a.index], ib = items[b.index]
            let sa = ia.sortText ?? ia.label, sb = ib.sortText ?? ib.label
            if sa != sb { return sa < sb }
            if ia.label != ib.label { return ia.label < ib.label }
            return a.index < b.index
        }
        filtered = out
    }

    /// Index into `filtered` that should be selected initially (a `preselect` item, else the first).
    public var initialSelection: Int {
        if query.isEmpty, let p = filtered.firstIndex(where: { items[$0.index].preselect == true }) { return p }
        return 0
    }
}
