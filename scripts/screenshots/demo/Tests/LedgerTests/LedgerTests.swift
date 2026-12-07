import Foundation
import Testing
@testable import Ledger

@Test func totalsAreSortedLargestFirst() {
    var ledger = Ledger()
    ledger.add(.init(date: .now, category: "Rent", amount: 1_200))
    ledger.add(.init(date: .now, category: "Coffee", amount: 18))
    #expect(ledger.totals().map(\.category) == ["Rent", "Coffee"])
}
