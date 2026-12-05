import Foundation

/// Kind of gutter mark.
public enum GutterChangeKind: Sendable {
    case added
    case modified
    /// Lines were removed just above `lines.lowerBound` (the range is empty).
    case deleted
}

/// A gutter mark over lines of the NEW text.
public struct GutterChange: Sendable, Hashable {
    public let kind: GutterChangeKind
    /// 0-based lines in the new text. For `.deleted` an empty range at the position the removed
    /// lines used to precede (may equal the new line count when lines were removed at the end).
    public let lines: Range<Int>

    public init(kind: GutterChangeKind, lines: Range<Int>) {
        self.kind = kind
        self.lines = lines
    }
}

/// Line-level diff producing gutter marks. Myers O(ND) over interned line ids with common
/// prefix/suffix trimming; falls back to one coarse block when the edit distance is huge.
public enum LineDiff {
    /// Maximum edit distance explored before falling back to a coarse result.
    static let maxEditDistance = 2048

    public static func diff(old: String, new: String) -> [GutterChange] {
        diff(old: splitLines(old), new: splitLines(new))
    }

    public static func diff(old: [Substring], new: [Substring]) -> [GutterChange] {
        let hunks = computeHunks(old: old, new: new)
        var result: [GutterChange] = []
        result.reserveCapacity(hunks.count)
        for h in hunks {
            let o = h.old.count, p = h.new.count
            if o == 0 {
                result.append(GutterChange(kind: .added, lines: h.new))
            } else if p == 0 {
                result.append(GutterChange(kind: .deleted, lines: h.new.lowerBound..<h.new.lowerBound))
            } else {
                let common = min(o, p)
                let lo = h.new.lowerBound
                result.append(GutterChange(kind: .modified, lines: lo..<(lo + common)))
                if p > o {
                    result.append(GutterChange(kind: .added, lines: (lo + common)..<h.new.upperBound))
                }
            }
        }
        return result
    }

    /// Splits on `\n`, dropping a trailing `\r` from each line. The empty string has no lines.
    static func splitLines(_ s: String) -> [Substring] {
        if s.isEmpty { return [] }
        // Split on UTF-8 bytes: "\r\n" is a single Character, so Character splitting misses it.
        var lines: [Substring] = []
        let utf8 = s.utf8
        var lineStart = utf8.startIndex
        var i = utf8.startIndex
        while i != utf8.endIndex {
            if utf8[i] == 0x0A {
                var end = i
                if end > lineStart, utf8[utf8.index(before: end)] == 0x0D { end = utf8.index(before: end) }
                lines.append(s[lineStart..<end])
                lineStart = utf8.index(after: i)
            }
            i = utf8.index(after: i)
        }
        var end = utf8.endIndex
        if end > lineStart, utf8[utf8.index(before: end)] == 0x0D { end = utf8.index(before: end) }
        lines.append(s[lineStart..<end])
        return lines
    }

    struct Hunk: Equatable {
        var old: Range<Int>
        var new: Range<Int>
    }

    // MARK: - Core

    static func computeHunks(old: [Substring], new: [Substring]) -> [Hunk] {
        let oh = old.map(hashLine), nh = new.map(hashLine)
        @inline(__always) func eq(_ i: Int, _ j: Int) -> Bool {
            oh[i] == nh[j] && bytesEqual(old[i], new[j])
        }
        // Trim common prefix / suffix.
        var start = 0
        let minCount = min(old.count, new.count)
        while start < minCount && eq(start, start) { start += 1 }
        var endO = old.count, endN = new.count
        while endO > start && endN > start && eq(endO - 1, endN - 1) { endO -= 1; endN -= 1 }
        let n = endO - start, m = endN - start
        if n == 0 && m == 0 { return [] }
        if n == 0 || m == 0 {
            return [Hunk(old: start..<endO, new: start..<endN)]
        }

        // Intern the middle lines into dense ids.
        var table: [UInt64: (id: Int32, line: Substring)] = [:]
        table.reserveCapacity(n + m)
        var nextID: Int32 = 0
        func intern(_ line: Substring, _ h: UInt64) -> Int32 {
            if let e = table[h] {
                if bytesEqual(e.line, line) { return e.id }
                nextID += 1 // hash collision: give it a unique id
                return nextID - 1
            }
            table[h] = (nextID, line)
            nextID += 1
            return nextID - 1
        }
        var a = [Int32](repeating: 0, count: n)
        var b = [Int32](repeating: 0, count: m)
        for i in 0..<n { a[i] = intern(old[start + i], oh[start + i]) }
        for j in 0..<m { b[j] = intern(new[start + j], nh[start + j]) }

        guard let matches = myersMatches(a, b, maxD: maxEditDistance) else {
            return [Hunk(old: start..<endO, new: start..<endN)]
        }
        var hunks: [Hunk] = []
        var po = 0, pn = 0
        for (i, j) in matches {
            if i > po || j > pn {
                hunks.append(Hunk(old: (start + po)..<(start + i), new: (start + pn)..<(start + j)))
            }
            po = i + 1; pn = j + 1
        }
        if po < n || pn < m {
            hunks.append(Hunk(old: (start + po)..<(start + n), new: (start + pn)..<(start + m)))
        }
        return hunks
    }

    /// Returns matched (oldIndex, newIndex) pairs in ascending order, or nil if the edit
    /// distance exceeds `maxD`.
    static func myersMatches(_ a: [Int32], _ b: [Int32], maxD: Int) -> [(Int, Int)]? {
        let n = a.count, m = b.count
        let maxDist = min(n + m, maxD)
        let offset = maxDist + 1
        var v = [Int32](repeating: 0, count: 2 * maxDist + 3)
        // trace[d] holds v[-d-1 ... d+1] as it was before step d.
        var trace: [[Int32]] = []
        var found = false
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeBufferPointer { bp in
                outer: for d in 0...maxDist {
                    trace.append(Array(v[(offset - d - 1)...(offset + d + 1)]))
                    var k = -d
                    while k <= d {
                        var x: Int
                        if k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]) {
                            x = Int(v[offset + k + 1])
                        } else {
                            x = Int(v[offset + k - 1]) + 1
                        }
                        var y = x - k
                        while x < n && y < m && ap[x] == bp[y] { x += 1; y += 1 }
                        v[offset + k] = Int32(x)
                        if x >= n && y >= m { found = true; break outer }
                        k += 2
                    }
                }
            }
        }
        guard found else { return nil }

        var matches: [(Int, Int)] = []
        var x = n, y = m
        for d in stride(from: trace.count - 1, through: 0, by: -1) {
            let tv = trace[d]
            // index of k in tv: k + d + 1
            @inline(__always) func V(_ k: Int) -> Int { Int(tv[k + d + 1]) }
            let k = x - y
            let prevK: Int
            if k == -d || (k != d && V(k - 1) < V(k + 1)) { prevK = k + 1 } else { prevK = k - 1 }
            let prevX = d == 0 ? 0 : V(prevK)
            let prevY = d == 0 ? 0 : prevX - prevK
            // For d == 0 the snake starts at (0,0).
            let snakeStartX = d == 0 ? 0 : (prevK == k + 1 ? prevX : prevX + 1)
            let snakeStartY = d == 0 ? 0 : (snakeStartX - k)
            while x > snakeStartX && y > snakeStartY {
                x -= 1; y -= 1
                matches.append((x, y))
            }
            x = prevX; y = prevY
        }
        matches.reverse()
        return matches
    }

    // MARK: - Hashing helpers

    @inline(__always)
    static func hashLine(_ s: Substring) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        let done: Bool? = s.utf8.withContiguousStorageIfAvailable { buf in
            for byte in buf { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
            return true
        }
        if done == nil {
            for byte in s.utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
        }
        return h ^ UInt64(truncatingIfNeeded: s.utf8.count)
    }

    @inline(__always)
    static func bytesEqual(_ a: Substring, _ b: Substring) -> Bool {
        let r: Bool?? = a.utf8.withContiguousStorageIfAvailable { pa in
            b.utf8.withContiguousStorageIfAvailable { pb in
                pa.count == pb.count && (pa.count == 0 || memcmp(pa.baseAddress!, pb.baseAddress!, pa.count) == 0)
            }
        }
        if let r, let r { return r }
        return a.utf8.elementsEqual(b.utf8)
    }
}
