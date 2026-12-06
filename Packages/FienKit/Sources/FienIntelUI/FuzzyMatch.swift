import Foundation

/// Small fuzzy matcher for completion filtering. Works on UTF-16 units (so match positions map directly
/// to `NSRange`s for highlighting) with ASCII case folding.
public struct FuzzyMatch: Sendable, Equatable {
    public enum Tier: Int, Sendable, Comparable {
        case fuzzy = 0, prefixInsensitive = 1, prefixExact = 2
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    public var tier: Tier
    public var score: Int
    /// UTF-16 offsets of matched characters in the candidate.
    public var positions: [Int]

    /// Returns nil if `pattern` is not a subsequence of `candidate` (case-insensitive).
    /// An empty pattern matches everything with tier `.prefixExact` and score 0.
    public static func match(_ pattern: String, in candidate: String) -> FuzzyMatch? {
        match(utf16: Array(pattern.utf16), in: Array(candidate.utf16))
    }

    /// Same as `match(_:in:)` on pre-split UTF-16 units (lets callers cache the candidate arrays).
    public static func match(utf16 p: [UInt16], in c: [UInt16]) -> FuzzyMatch? {
        if p.isEmpty { return FuzzyMatch(tier: .prefixExact, score: 0, positions: []) }
        if p.count > c.count { return nil }

        // Prefix fast path.
        var exactPrefix = true, insensitivePrefix = true
        for i in 0..<p.count {
            if p[i] != c[i] { exactPrefix = false }
            if fold(p[i]) != fold(c[i]) { insensitivePrefix = false; break }
        }
        if insensitivePrefix {
            let tier: Tier = exactPrefix ? .prefixExact : .prefixInsensitive
            // Shorter candidates rank higher among prefix matches.
            return FuzzyMatch(tier: tier, score: 1000 - min(999, c.count - p.count), positions: Array(0..<p.count))
        }

        // Subsequence with simple bonuses. The first pattern character must match a word start or the
        // first character, which keeps results relevant.
        var positions: [Int] = []
        positions.reserveCapacity(p.count)
        var score = 0
        var ci = 0
        var last = -2
        for (pi, pc) in p.enumerated() {
            let fp = fold(pc)
            var found = -1
            // Prefer a word-start occurrence if one exists before the next plain occurrence's run ends.
            var firstPlain = -1
            var j = ci
            while j < c.count {
                if fold(c[j]) == fp {
                    if isWordStart(c, j) { found = j; break }
                    if firstPlain < 0 {
                        firstPlain = j
                        // Consecutive matches are best; take them immediately.
                        if j == last + 1 { found = j; break }
                    }
                }
                j += 1
            }
            if found < 0 { found = firstPlain }
            if found < 0 { return nil }
            if pi == 0 && !isWordStart(c, found) { return nil }
            if found == last + 1 { score += 6 }
            if isWordStart(c, found) { score += 8 }
            if c[found] == pc { score += 1 }
            score -= min(3, found - last - 1)
            positions.append(found)
            last = found
            ci = found + 1
        }
        score -= min(20, c.count - p.count) / 4
        return FuzzyMatch(tier: .fuzzy, score: score, positions: positions)
    }

    @inline(__always)
    static func fold(_ u: UInt16) -> UInt16 { (u >= 65 && u <= 90) ? u + 32 : u }

    @inline(__always)
    static func isLower(_ u: UInt16) -> Bool { u >= 97 && u <= 122 }
    @inline(__always)
    static func isUpper(_ u: UInt16) -> Bool { u >= 65 && u <= 90 }
    @inline(__always)
    static func isAlnum(_ u: UInt16) -> Bool { isLower(u) || isUpper(u) || (u >= 48 && u <= 57) || u >= 0x80 }

    static func isWordStart(_ c: [UInt16], _ i: Int) -> Bool {
        if i == 0 { return true }
        let prev = c[i - 1], cur = c[i]
        if !isAlnum(prev) && isAlnum(cur) { return true }
        return isLower(prev) && isUpper(cur)
    }
}
