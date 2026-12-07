import Foundation

extension Decimal {
    /// Formats the amount in the user's currency, e.g. "$1,250.00".
    func currency(locale: Locale = .current) -> String {
        formatted(.currency(code: locale.currency?.identifier ?? "USD"))
    }
}

extension Ledger {
    /// A plain-text report, one category per line.
    public func report() -> String {
        totals()
            .map { "\($0.category.padding(toLength: 16, withPad: " ", startingAt: 0)) \($0.total.currency())" }
            .joined(separator: "\n")
    }
}
