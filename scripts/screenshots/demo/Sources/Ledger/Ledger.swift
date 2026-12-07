import Foundation

/// A running balance of entries, grouped by category.
public struct Ledger: Sendable {
    public struct Entry: Hashable, Sendable {
        public var date: Date
        public var category: String
        public var amount: Decimal
        public var note: String?
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    /// Adds an entry and keeps the list sorted by date.
    public mutating func add(_ entry: Entry) {
        let index = entries.firstIndex { $0.date > entry.date } ?? entries.endIndex
        entries.insert(entry, at: index)
    }

    /// The total for each category, largest first.
    public func totals() -> [(category: String, total: Decimal)] {
        Dictionary(grouping: entries, by: \.category)
            .map { ($0.key, $0.value.reduce(0) { $0 + $1.amount }) }
            .sorted { $0.total > $1.total }
    }

    /// The balance at the end of `day`.
    public func balance(on day: Date, calendar: Calendar = .current) -> Decimal {
        let end = calendar.startOfDay(for: day).addingTimeInterval(86_400)
        return entries.lazy
            .filter { $0.date < end }
            .reduce(0) { $0 + $1.amount }
    }
}
