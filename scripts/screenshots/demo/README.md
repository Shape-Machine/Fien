
# Ledger

A tiny **Swift** package for tracking a running balance. Entries are kept *sorted by date*, and totals are grouped by category.

> Plain data, no persistence. Bring your own storage.

## Usage

```swift
var ledger = Ledger()
ledger.add(.init(date: .now, category: "Rent", amount: 1_200))
print(ledger.report())
```

## Roadmap

- [x] Totals by category
- [x] Plain-text report
- [ ] CSV import
- [ ] Monthly budgets

| Method | Returns | Notes |
|:--------------|:-----------|:------------------|
| `add(_:)` | `Void` | keeps entries sorted |
| `totals()` | `[(String, Decimal)]` | largest first |
| `balance(on:)` | `Decimal` | end of day |

See the [Swift Testing docs](https://developer.apple.com/documentation/testing) for the test setup.
