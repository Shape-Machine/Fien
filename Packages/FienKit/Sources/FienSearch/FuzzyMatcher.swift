import Foundation
import Synchronization

/// A fuzzy match of a query against a candidate.
public struct FuzzyMatch: Sendable, Hashable {
    /// Higher is better. Only meaningful relative to other matches of the same query.
    public let score: Int
    /// Matched positions as `Character` offsets into the candidate, i.e. indices into
    /// `Array(candidate)`, ascending. (For ASCII candidates these equal UTF-8/UTF-16 offsets.)
    public let matchedIndices: [Int]

    public init(score: Int, matchedIndices: [Int]) {
        self.score = score
        self.matchedIndices = matchedIndices
    }
}

/// Sublime-style fuzzy matching for "Goto Anything" and the command palette.
///
/// The query is matched case-insensitively as a subsequence of the candidate; whitespace in the
/// query is ignored. Among all alignments the best one is chosen by dynamic programming
/// (Smith-Waterman style, as in fzf's v2 algorithm) with bonuses for consecutive characters,
/// word and path-segment starts (`/`, `_`, `-`, `.`, space, camelCase, letter→digit), matches
/// in the basename (after the last `/`), a basename that starts with the query, and a small
/// penalty for gaps and for longer candidates.
public enum FuzzyMatcher {
    // Scoring constants (fzf-inspired).
    static let scoreMatch: Int32 = 16
    static let gapStart: Int32 = -3
    static let gapExtension: Int32 = -1
    static let bonusPathSeparator: Int32 = 10
    static let bonusBoundary: Int32 = 8
    static let bonusCamel: Int32 = 7
    static let bonusConsecutive: Int32 = 5
    static let bonusFirstCharMultiplier: Int32 = 2
    static let bonusBasename: Int32 = 3
    static let bonusBasenamePrefix: Int32 = 24
    static let bonusExactBasename: Int32 = 40
    /// Above this many DP cells a greedy alignment is used instead.
    static let maxCells = 1 << 16

    public static func match(query: String, candidate: String) -> FuzzyMatch? {
        let q = PreparedQuery(query)
        if q.isEmpty { return FuzzyMatch(score: 0, matchedIndices: []) }
        var scratch = Scratch()
        return match(q, candidate, scratch: &scratch, wantIndices: true)
    }

    /// Ranks `candidates` by match quality (best first). Ties are broken by shorter candidate,
    /// then by original order. An empty (or all-whitespace) query returns the first `limit`
    /// candidates in their given order with score 0.
    public static func rank(query: String, candidates: [String], limit: Int) -> [(index: Int, match: FuzzyMatch)] {
        guard limit > 0, !candidates.isEmpty else { return [] }
        let q = PreparedQuery(query)
        if q.isEmpty {
            return candidates.indices.prefix(limit).map { ($0, FuzzyMatch(score: 0, matchedIndices: [])) }
        }

        struct Hit { var index: Int32; var score: Int32; var length: Int32 }
        let n = candidates.count
        let chunkSize = 2048
        let chunks = (n + chunkSize - 1) / chunkSize
        @Sendable func better(_ a: Hit, _ b: Hit) -> Bool {
            if a.score != b.score { return a.score > b.score }
            if a.length != b.length { return a.length < b.length }
            return a.index < b.index
        }
        let results = Mutex<[[Hit]]>([])
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            var scratch = Scratch()
            var local: [Hit] = []
            let lo = chunk * chunkSize
            let hi = min(n, lo + chunkSize)
            for i in lo..<hi {
                let c = candidates[i]
                if let m = match(q, c, scratch: &scratch, wantIndices: false) {
                    local.append(Hit(index: Int32(i), score: Int32(clamping: m.score), length: Int32(clamping: c.utf8.count)))
                }
            }
            // Keep only the best `limit` of this chunk.
            if local.count > limit {
                local.sort(by: better)
                local.removeSubrange(limit...)
            }
            results.withLock { $0.append(local) }
        }
        var all = results.withLock { $0 }.flatMap { $0 }
        all.sort(by: better)
        if all.count > limit { all.removeSubrange(limit...) }

        // Recompute indices for the winners only.
        var scratch = Scratch()
        return all.compactMap { h in
            guard let m = match(q, candidates[Int(h.index)], scratch: &scratch, wantIndices: true) else { return nil }
            return (Int(h.index), m)
        }
    }

    // MARK: - Internals

    struct PreparedQuery: @unchecked Sendable {
        /// Folded query units (lowercased scalars), whitespace removed.
        var units: [UInt32]
        var isASCII: Bool
        var isEmpty: Bool { units.isEmpty }

        init(_ s: String) {
            var u: [UInt32] = []
            var ascii = true
            for ch in s where !ch.isWhitespace {
                let f = foldCharacter(ch)
                if f >= 0x80 { ascii = false }
                u.append(f)
            }
            units = u
            isASCII = ascii
        }
    }

    /// Per-thread reusable buffers.
    struct Scratch {
        var text: [UInt32] = []
        var bonus: [Int32] = []
        var h: [Int32] = []
        var s: [Int32] = []
        var c: [Int16] = []
        /// Bonus of the first character of the consecutive run ending at each cell.
        var r: [Int16] = []
    }

    static func foldCharacter(_ ch: Character) -> UInt32 {
        if let a = ch.asciiValue {
            return UInt32(a >= 65 && a <= 90 ? a | 0x20 : a)
        }
        let lower = ch.lowercased()
        return lower.unicodeScalars.first?.value ?? 0
    }

    enum CharKind { case lower, upper, digit, separator, pathSeparator, other }

    @inline(__always)
    static func kindASCII(_ b: UInt8) -> CharKind {
        switch b {
        case 97...122: return .lower
        case 65...90: return .upper
        case 48...57: return .digit
        case 47, 92: return .pathSeparator  // / and \
        case 95, 45, 46, 32, 58, 44, 40, 41, 91, 93, 123, 125, 60, 62, 64, 35: return .separator
        default: return .other
        }
    }

    static func kind(_ ch: Character) -> CharKind {
        if let a = ch.asciiValue { return kindASCII(a) }
        if ch.isUppercase { return .upper }
        if ch.isLetter { return .lower }
        if ch.isNumber { return .digit }
        if ch.isWhitespace || ch.isPunctuation { return .separator }
        return .other
    }

    @inline(__always)
    static func bonusFor(prev: CharKind, cur: CharKind) -> Int32 {
        switch prev {
        case .pathSeparator: return cur == .pathSeparator ? 0 : bonusPathSeparator
        case .separator: return (cur == .separator || cur == .pathSeparator) ? 0 : bonusBoundary
        case .lower: return cur == .upper ? bonusCamel : (cur == .digit ? bonusCamel : 0)
        case .digit: return (cur == .upper || cur == .lower) ? bonusCamel - 2 : 0
        case .upper: return 0
        case .other: return (cur == .other) ? 0 : bonusBoundary / 2
        }
    }

    static func match(_ q: PreparedQuery, _ candidate: String, scratch: inout Scratch, wantIndices: Bool) -> FuzzyMatch? {
        var cand = candidate
        // Fast path: ASCII candidate.
        let asciiResult: (Bool, FuzzyMatch?) = cand.withUTF8 { buf in
            // Check ASCII and quick subsequence prefilter at once.
            var qi = 0
            let qn = q.units.count
            var allASCII = true
            for b in buf {
                if b >= 0x80 { allASCII = false; break }
                if qi < qn {
                    let f = UInt32(b >= 65 && b <= 90 ? b | 0x20 : b)
                    if f == q.units[qi] { qi += 1 }
                }
            }
            if !allASCII { return (false, nil) }
            if qi < qn { return (true, nil) }
            // Prepare text + bonus.
            let n = buf.count
            if scratch.text.count < n { scratch.text = [UInt32](repeating: 0, count: n); scratch.bonus = [Int32](repeating: 0, count: n) }
            var prev = CharKind.pathSeparator
            var baseStart = 0
            for j in 0..<n {
                let b = buf[j]
                let k = kindASCII(b)
                scratch.text[j] = UInt32(b >= 65 && b <= 90 ? b | 0x20 : b)
                scratch.bonus[j] = bonusFor(prev: prev, cur: k)
                if k == .pathSeparator { baseStart = j + 1 }
                prev = k
            }
            return (true, align(q, n: n, basenameStart: baseStart, scratch: &scratch, wantIndices: wantIndices))
        }
        if asciiResult.0 { return asciiResult.1 }

        // Unicode path: work on Characters.
        let chars = Array(candidate)
        let n = chars.count
        if scratch.text.count < n { scratch.text = [UInt32](repeating: 0, count: n); scratch.bonus = [Int32](repeating: 0, count: n) }
        var prev = CharKind.pathSeparator
        var baseStart = 0
        var qi = 0
        for j in 0..<n {
            let k = kind(chars[j])
            let f = foldCharacter(chars[j])
            scratch.text[j] = f
            scratch.bonus[j] = bonusFor(prev: prev, cur: k)
            if k == .pathSeparator { baseStart = j + 1 }
            prev = k
            if qi < q.units.count, q.units[qi] == f { qi += 1 }
        }
        if qi < q.units.count { return nil }
        return align(q, n: n, basenameStart: baseStart, scratch: &scratch, wantIndices: wantIndices)
    }

    /// Runs the DP over `scratch.text[0..<n]` / `scratch.bonus`. Assumes the query is a
    /// subsequence of the text.
    static func align(_ q: PreparedQuery, n: Int, basenameStart: Int, scratch: inout Scratch, wantIndices: Bool) -> FuzzyMatch? {
        let m = q.units.count
        // Narrow the window: first possible start (greedy forward) and last possible end
        // (greedy backward from the end).
        var start = 0
        while start < n, scratch.text[start] != q.units[0] { start += 1 }
        var end = n - 1
        while end >= 0, scratch.text[end] != q.units[m - 1] { end -= 1 }
        // Backward greedy to find latest start of a full match isn't needed; window is [start, end].
        guard start <= end else { return nil }
        let w = end - start + 1
        let cells = m * w
        var score: Int32
        var indices: [Int] = []

        if cells > maxCells {
            // Greedy fallback for huge inputs.
            var j = start
            var total: Int32 = 0
            var lastJ = -2
            for i in 0..<m {
                while j < n, scratch.text[j] != q.units[i] { j += 1 }
                if j >= n { return nil }
                var b = scratch.bonus[j]
                if i == 0 { b *= bonusFirstCharMultiplier }
                if lastJ == j - 1 { b = max(b, bonusConsecutive) }
                else if lastJ >= 0 { total += gapStart + gapExtension * Int32(j - lastJ - 2) }
                if j >= basenameStart { b += bonusBasename }
                total += scoreMatch + b
                if wantIndices { indices.append(j) }
                lastJ = j
                j += 1
            }
            score = total
        } else {
            if scratch.h.count < cells {
                scratch.h = [Int32](repeating: 0, count: cells)
                scratch.s = [Int32](repeating: 0, count: cells)
                scratch.c = [Int16](repeating: 0, count: cells)
                scratch.r = [Int16](repeating: 0, count: cells)
            }
            let neg: Int32 = -1_000_000
            score = neg
            var bestEnd = -1
            scratch.text.withUnsafeBufferPointer { text in
            scratch.bonus.withUnsafeBufferPointer { bonus in
            scratch.h.withUnsafeMutableBufferPointer { H in
            scratch.s.withUnsafeMutableBufferPointer { S in
            scratch.c.withUnsafeMutableBufferPointer { C in
            scratch.r.withUnsafeMutableBufferPointer { R in
            q.units.withUnsafeBufferPointer { qu in
                for i in 0..<m {
                    let qc = qu[i]
                    let row = i * w
                    let prow = row - w
                    var hPrevInRow: Int32 = neg
                    var hPrevFromMatch = false
                    for jj in 0..<w {
                        let j = start + jj
                        var sVal = neg
                        var cVal: Int16 = 0
                        var rVal: Int16 = 0
                        if text[j] == qc {
                            let inBase = j >= basenameStart ? bonusBasename : 0
                            let bj = bonus[j]
                            if i == 0 {
                                sVal = scoreMatch + bj * bonusFirstCharMultiplier + inBase
                                cVal = 1
                                rVal = Int16(bj)
                            } else if jj > 0 {
                                let d = prow + jj - 1
                                let diagH = H[d]
                                let diagS = S[d]
                                var consec = neg
                                var runBonus = Int32(R[d])
                                if diagS > neg / 2 {
                                    // Consecutive: inherit the bonus of the run's first char.
                                    if bj >= bonusBoundary && bj > runBonus { runBonus = bj }
                                    consec = diagS + scoreMatch + max(bj, runBonus, bonusConsecutive) + inBase
                                }
                                var gapped = neg
                                if diagH > neg / 2 { gapped = diagH + scoreMatch + bj + inBase }
                                if consec >= gapped && consec > neg / 2 {
                                    sVal = consec
                                    cVal = C[d] &+ 1
                                    rVal = Int16(runBonus)
                                } else if gapped > neg / 2 {
                                    sVal = gapped
                                    cVal = 1
                                    rVal = Int16(bj)
                                }
                            }
                        }
                        R[row + jj] = rVal
                        S[row + jj] = sVal
                        C[row + jj] = cVal
                        // H: best of matching here, or carrying the previous best with a gap.
                        var hv = sVal
                        var fromMatch = sVal > neg / 2
                        if hPrevInRow > neg / 2 {
                            let carried = hPrevInRow + (hPrevFromMatch ? gapStart : gapExtension)
                            if carried > hv { hv = carried; fromMatch = false }
                        }
                        H[row + jj] = hv
                        hPrevInRow = hv
                        hPrevFromMatch = fromMatch
                        if i == m - 1, sVal > score {
                            score = sVal
                            bestEnd = jj
                        }
                    }
                }
                if wantIndices, bestEnd >= 0 {
                    var out = [Int](repeating: 0, count: m)
                    var jj = bestEnd
                    var i = m - 1
                    while i >= 0 {
                        out[i] = start + jj
                        if i == 0 { break }
                        let cameConsecutive = C[i * w + jj] > 1
                        i -= 1
                        jj -= 1
                        if !cameConsecutive {
                            // Find where H[i][jj] came from: the latest k <= jj with S == H chain.
                            while jj > 0 && S[i * w + jj] != H[i * w + jj] { jj -= 1 }
                        }
                    }
                    indices = out
                }
            }}}}}}}
            if bestEnd < 0 { return nil }
        }

        var total = Int(score)
        // Basename prefix / exact bonuses.
        let baseLen = n - basenameStart
        if baseLen >= m {
            var prefix = true
            for i in 0..<m where scratch.text[basenameStart + i] != q.units[i] { prefix = false; break }
            if prefix {
                total += Int(bonusBasenamePrefix)
                if baseLen == m { total += Int(bonusExactBasename) }
                else if basenameStart + m < n, scratch.text[basenameStart + m] == UInt32(UInt8(ascii: ".")) {
                    // Query equals the basename without extension.
                    total += Int(bonusExactBasename) / 2
                }
            }
        }
        // Prefer shorter candidates.
        total -= n / 4
        return FuzzyMatch(score: total, matchedIndices: indices)
    }
}

extension FuzzyMatcher {
    /// True when every matched character starts a word or directly follows the previous matched
    /// character, as in VS Code's command palette. "sort" fits "Sort Lines" and "Select or Browse
    /// Themes" but not "Close Other Tabs" (the "s" and "r" sit inside words). Used for lists of
    /// titles, where letters scattered inside words are noise; file paths keep full fuzzy matching.
    public static func isWordwise(_ match: FuzzyMatch, in candidate: String) -> Bool {
        let chars = Array(candidate)
        var previous = -2
        for i in match.matchedIndices {
            guard i < chars.count else { return false }
            let startsWord: Bool = {
                guard i > 0 else { return true }
                let p = chars[i - 1], c = chars[i]
                if !(p.isLetter || p.isNumber) { return true }
                if p.isLowercase && c.isUppercase { return true }
                if p.isLetter && c.isNumber { return true }
                return false
            }()
            if !(startsWord || i == previous + 1) { return false }
            previous = i
        }
        return true
    }
}

extension FuzzyMatcher {
    /// Ranks titles (commands, themes, symbols, list items) for a palette: fuzzy ranking, keeping
    /// only word-wise matches (see `isWordwise`) unless none are, in which case the fuzzy results
    /// are returned so a sloppy query still finds something.
    public static func rankTitles(query: String, titles: [String], limit: Int) -> [(index: Int, match: FuzzyMatch)] {
        // Filter before applying `limit`: a word-wise match can rank below many scattered ones.
        let ranked = rank(query: query, candidates: titles, limit: max(limit, titles.count))
        let wordwise = ranked.filter { isWordwise($0.match, in: titles[$0.index]) }
        return Array((wordwise.isEmpty ? ranked : wordwise).prefix(limit))
    }
}
