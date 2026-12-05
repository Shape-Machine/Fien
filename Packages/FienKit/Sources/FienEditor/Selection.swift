import Foundation

/// A selection: anchor and head are UTF-8 byte offsets. Empty when anchor == head (a caret).
public struct Selection: Hashable, Sendable {
    public var anchor: Int
    public var head: Int
    /// Preferred display column for vertical movement.
    public var goalColumn: Int?

    public init(anchor: Int, head: Int, goalColumn: Int? = nil) {
        self.anchor = anchor
        self.head = head
        self.goalColumn = goalColumn
    }

    public init(caret: Int) { self.init(anchor: caret, head: caret) }

    public var range: Range<Int> { min(anchor, head)..<max(anchor, head) }
    public var isEmpty: Bool { anchor == head }
    public var lower: Int { min(anchor, head) }
    public var upper: Int { max(anchor, head) }
    public var isReversed: Bool { head < anchor }

    public func collapsed(to offset: Int) -> Selection { Selection(caret: offset) }
}

/// An ordered, non-overlapping set of selections with a primary one.
public struct SelectionSet: Hashable, Sendable {
    public private(set) var all: [Selection]
    public private(set) var primaryIndex: Int

    public init(_ selections: [Selection], primary: Int? = nil) {
        precondition(!selections.isEmpty)
        let p = selections[min(max(0, primary ?? selections.count - 1), selections.count - 1)]
        (all, primaryIndex) = SelectionSet.normalize(selections, primary: p)
    }

    public init(caret: Int) { self.init([Selection(caret: caret)]) }

    public var primary: Selection { all[primaryIndex] }
    public var count: Int { all.count }

    static func normalize(_ input: [Selection], primary: Selection) -> ([Selection], Int) {
        let sorted = input.sorted { $0.lower != $1.lower ? $0.lower < $1.lower : $0.upper < $1.upper }
        var out: [Selection] = []
        var primaryIdx = 0
        for s in sorted {
            if var last = out.last {
                let overlaps = s.lower < last.upper || (s.lower == last.upper && (s.isEmpty || last.isEmpty))
                if overlaps {
                    let lo = min(last.lower, s.lower), hi = max(last.upper, s.upper)
                    let reversed = last.isReversed
                    last = reversed ? Selection(anchor: hi, head: lo) : Selection(anchor: lo, head: hi)
                    out[out.count - 1] = last
                    if s == primary { primaryIdx = out.count - 1 }
                    continue
                }
            }
            out.append(s)
            if s == primary { primaryIdx = out.count - 1 }
        }
        return (out, primaryIdx)
    }

    public func map(_ f: (Selection) -> Selection) -> SelectionSet {
        let mapped = all.map(f)
        return SelectionSet(mapped, primary: primaryIndex)
    }

    public func adding(_ s: Selection) -> SelectionSet {
        var a = all
        a.append(s)
        return SelectionSet(a, primary: a.count - 1)
    }

    public func clamped(to length: Int) -> SelectionSet {
        map { Selection(anchor: min(max(0, $0.anchor), length), head: min(max(0, $0.head), length), goalColumn: $0.goalColumn) }
    }

    public var single: SelectionSet { SelectionSet([primary]) }
}
