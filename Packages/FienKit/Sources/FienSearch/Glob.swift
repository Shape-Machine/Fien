import Foundation

// MARK: - Gitignore-style glob patterns
//
// Paths and patterns are handled as UTF-8 bytes. A pattern is split into `/`-separated
// segments; `**` segments match any number of path segments, other segments are matched
// with `*`, `?`, `[...]` and `\` escapes against exactly one path segment.

/// One token of a single-segment glob.
enum GlobToken: Sendable, Hashable {
    case byte(UInt8)
    /// `?`: exactly one character (one UTF-8 scalar).
    case anyChar
    /// `*`: any run of characters (within a segment).
    case star
    /// `[...]`: a character class over Unicode scalars.
    case charClass(CharClass)
}

struct CharClass: Sendable, Hashable {
    var negated: Bool
    var ranges: [ClosedRange<UInt32>]

    func matches(_ scalar: UInt32) -> Bool {
        var hit = false
        for r in ranges where r.contains(scalar) {
            hit = true
            break
        }
        return hit != negated
    }
}

enum GlobSegment: Sendable, Hashable {
    /// `**`
    case doubleStar
    /// A segment with no wildcards.
    case literal([UInt8])
    /// `*` followed by a literal with no wildcards, e.g. `*.swift`.
    case suffix([UInt8])
    /// `*` alone.
    case anything
    case glob([GlobToken])
}

/// A compiled gitignore rule.
struct IgnoreRule: Sendable, Hashable {
    var negated: Bool
    var directoryOnly: Bool
    /// When false, the pattern contained no `/` (other than a trailing one) and is matched
    /// against the basename at any depth.
    var anchored: Bool
    var segments: [GlobSegment]

    /// Parses a single `.gitignore` line. Returns nil for blank lines and comments.
    init?(line rawLine: Substring) {
        var bytes = Array(rawLine.utf8)
        // Strip a trailing CR (CRLF files).
        if bytes.last == UInt8(ascii: "\r") { bytes.removeLast() }
        // Trailing spaces are ignored unless escaped with a backslash.
        while let last = bytes.last, last == UInt8(ascii: " ") {
            let n = bytes.count
            // Count preceding backslashes; an odd count means the space is escaped.
            var bs = 0
            var k = n - 2
            while k >= 0, bytes[k] == UInt8(ascii: "\\") { bs += 1; k -= 1 }
            if bs % 2 == 1 { break }
            bytes.removeLast()
        }
        if bytes.isEmpty { return nil }
        if bytes[0] == UInt8(ascii: "#") { return nil }

        var negated = false
        if bytes[0] == UInt8(ascii: "!") {
            negated = true
            bytes.removeFirst()
        }
        // A leading `\` before `#` or `!` makes them literal; general escape handling below
        // copes with that because `\#` compiles to the literal `#`.

        var directoryOnly = false
        // A trailing unescaped slash means directories only.
        while bytes.count > 0, bytes.last == UInt8(ascii: "/") {
            directoryOnly = true
            bytes.removeLast()
        }
        if bytes.isEmpty { return nil }

        // Split into segments on unescaped slashes.
        var rawSegments: [[UInt8]] = [[]]
        var i = 0
        var sawSlash = false
        var leadingSlash = false
        while i < bytes.count {
            let b = bytes[i]
            if b == UInt8(ascii: "\\"), i + 1 < bytes.count {
                rawSegments[rawSegments.count - 1].append(b)
                rawSegments[rawSegments.count - 1].append(bytes[i + 1])
                i += 2
                continue
            }
            if b == UInt8(ascii: "/") {
                if i == 0 { leadingSlash = true }
                sawSlash = true
                if !rawSegments[rawSegments.count - 1].isEmpty { rawSegments.append([]) }
            } else {
                rawSegments[rawSegments.count - 1].append(b)
            }
            i += 1
        }
        if rawSegments.last?.isEmpty == true { rawSegments.removeLast() }
        if rawSegments.isEmpty { return nil }
        _ = leadingSlash

        self.negated = negated
        self.directoryOnly = directoryOnly
        self.anchored = sawSlash
        self.segments = rawSegments.map(IgnoreRule.compileSegment)
        // Collapse runs of `**`.
        var collapsed: [GlobSegment] = []
        for s in segments {
            if s == .doubleStar, collapsed.last == .doubleStar { continue }
            collapsed.append(s)
        }
        self.segments = collapsed
    }

    static func compileSegment(_ seg: [UInt8]) -> GlobSegment {
        if seg == [UInt8(ascii: "*"), UInt8(ascii: "*")] { return .doubleStar }
        let tokens = compileTokens(seg)
        var lits: [UInt8] = []
        var allLiteral = true
        for t in tokens {
            if case .byte(let b) = t { lits.append(b) } else { allLiteral = false; break }
        }
        if allLiteral { return .literal(lits) }
        if tokens.count == 1, tokens[0] == .star { return .anything }
        if tokens.first == .star {
            var suffix: [UInt8] = []
            var ok = true
            for t in tokens.dropFirst() {
                if case .byte(let b) = t { suffix.append(b) } else { ok = false; break }
            }
            if ok { return .suffix(suffix) }
        }
        return .glob(tokens)
    }

    static func compileTokens(_ seg: [UInt8]) -> [GlobToken] {
        var out: [GlobToken] = []
        var i = 0
        let n = seg.count
        while i < n {
            let b = seg[i]
            switch b {
            case UInt8(ascii: "\\"):
                if i + 1 < n { out.append(.byte(seg[i + 1])); i += 2 } else { i += 1 }
            case UInt8(ascii: "*"):
                if out.last != .star { out.append(.star) }
                i += 1
            case UInt8(ascii: "?"):
                out.append(.anyChar)
                i += 1
            case UInt8(ascii: "["):
                if let (cls, next) = parseClass(seg, from: i + 1) {
                    out.append(.charClass(cls))
                    i = next
                } else {
                    out.append(.byte(b))
                    i += 1
                }
            default:
                out.append(.byte(b))
                i += 1
            }
        }
        return out
    }

    /// Parses a bracket expression starting just after `[`. Returns the class and the index
    /// after the closing `]`, or nil if unterminated (then `[` is literal).
    static func parseClass(_ seg: [UInt8], from start: Int) -> (CharClass, Int)? {
        var i = start
        let n = seg.count
        var negated = false
        if i < n, seg[i] == UInt8(ascii: "!") || seg[i] == UInt8(ascii: "^") {
            negated = true
            i += 1
        }
        var ranges: [ClosedRange<UInt32>] = []
        var first = true
        func readScalar(_ j: inout Int) -> UInt32? {
            guard j < n else { return nil }
            if seg[j] == UInt8(ascii: "\\"), j + 1 < n { j += 1 }
            let (s, len) = decodeScalar(seg, at: j)
            j += len
            return s
        }
        while i < n {
            if seg[i] == UInt8(ascii: "]"), !first {
                return (CharClass(negated: negated, ranges: ranges), i + 1)
            }
            first = false
            // POSIX classes like [:alpha:]
            if seg[i] == UInt8(ascii: "["), i + 1 < n, seg[i + 1] == UInt8(ascii: ":") {
                if let close = findPosixEnd(seg, from: i + 2) {
                    let name = String(decoding: seg[(i + 2)..<close], as: UTF8.self)
                    ranges.append(contentsOf: posixRanges(name))
                    i = close + 2
                    continue
                }
            }
            guard let lo = readScalar(&i) else { break }
            if i + 1 < n, seg[i] == UInt8(ascii: "-"), seg[i + 1] != UInt8(ascii: "]") {
                i += 1
                guard let hi = readScalar(&i) else { break }
                if lo <= hi { ranges.append(lo...hi) }
            } else {
                ranges.append(lo...lo)
            }
        }
        return nil
    }

    static func findPosixEnd(_ seg: [UInt8], from: Int) -> Int? {
        var j = from
        while j + 1 < seg.count {
            if seg[j] == UInt8(ascii: ":"), seg[j + 1] == UInt8(ascii: "]") { return j }
            j += 1
        }
        return nil
    }

    static func posixRanges(_ name: String) -> [ClosedRange<UInt32>] {
        func r(_ a: Character, _ b: Character) -> ClosedRange<UInt32> {
            a.unicodeScalars.first!.value...b.unicodeScalars.first!.value
        }
        switch name {
        case "alpha": return [r("a", "z"), r("A", "Z")]
        case "digit": return [r("0", "9")]
        case "alnum": return [r("a", "z"), r("A", "Z"), r("0", "9")]
        case "upper": return [r("A", "Z")]
        case "lower": return [r("a", "z")]
        case "space": return [9...13, 32...32]
        case "xdigit": return [r("0", "9"), r("a", "f"), r("A", "F")]
        case "punct": return [33...47, 58...64, 91...96, 123...126]
        default: return []
        }
    }
}

/// Decodes one UTF-8 scalar; invalid bytes decode as themselves with length 1.
@inline(__always)
func decodeScalar(_ s: [UInt8], at i: Int) -> (UInt32, Int) {
    s.withUnsafeBufferPointer { decodeScalar($0, at: i) }
}

@inline(__always)
func decodeScalar(_ s: UnsafeBufferPointer<UInt8>, at i: Int) -> (UInt32, Int) {
    let b0 = UInt32(s[i])
    if b0 < 0x80 { return (b0, 1) }
    let n = s.count
    if b0 & 0xE0 == 0xC0, i + 1 < n {
        return (((b0 & 0x1F) << 6) | (UInt32(s[i + 1]) & 0x3F), 2)
    }
    if b0 & 0xF0 == 0xE0, i + 2 < n {
        return (((b0 & 0x0F) << 12) | ((UInt32(s[i + 1]) & 0x3F) << 6) | (UInt32(s[i + 2]) & 0x3F), 3)
    }
    if b0 & 0xF8 == 0xF0, i + 3 < n {
        return (((b0 & 0x07) << 18) | ((UInt32(s[i + 1]) & 0x3F) << 12)
            | ((UInt32(s[i + 2]) & 0x3F) << 6) | (UInt32(s[i + 3]) & 0x3F), 4)
    }
    return (b0, 1)
}

// MARK: - Matching

extension IgnoreRule {
    /// Matches this rule against `path` (UTF-8, relative to the rule's base directory, no
    /// leading or trailing slash). `basenameStart` is the index where the last component starts.
    func matches(path: UnsafeBufferPointer<UInt8>, basenameStart: Int, isDirectory: Bool) -> Bool {
        if directoryOnly && !isDirectory { return false }
        if !anchored {
            // Single segment, matched against the basename.
            let base = UnsafeBufferPointer(rebasing: path[basenameStart...])
            return IgnoreRule.matchSegment(segments[0], base)
        }
        return segments.withUnsafeBufferPointer { segs in
            IgnoreRule.matchPath(segs, 0, path, 0)
        }
    }

    /// Recursive segment matcher with `**` support. `pi` is the start of the next path
    /// segment; `pi > path.count` means no segments remain.
    static func matchPath(
        _ segs: UnsafeBufferPointer<GlobSegment>, _ si: Int,
        _ path: UnsafeBufferPointer<UInt8>, _ pi: Int
    ) -> Bool {
        let n = path.count
        let done = pi > n
        if si == segs.count { return done }
        let seg = segs[si]
        if case .doubleStar = seg {
            // Trailing `**` matches one or more remaining segments.
            if si == segs.count - 1 { return !done }
            // Leading/middle `**`: zero or more segments.
            if matchPath(segs, si + 1, path, pi) { return true }
            if done { return false }
            var e = pi
            while e < n, path[e] != UInt8(ascii: "/") { e += 1 }
            return matchPath(segs, si, path, e + 1)
        }
        if done { return false }
        var e = pi
        while e < n, path[e] != UInt8(ascii: "/") { e += 1 }
        guard matchSegment(seg, UnsafeBufferPointer(rebasing: path[pi..<e])) else { return false }
        return matchPath(segs, si + 1, path, e + 1)
    }

    @inline(__always)
    static func matchSegment(_ seg: GlobSegment, _ s: UnsafeBufferPointer<UInt8>) -> Bool {
        switch seg {
        case .anything:
            return true
        case .doubleStar:
            return true
        case .literal(let lit):
            if lit.count != s.count { return false }
            if s.isEmpty { return true }
            return lit.withUnsafeBufferPointer { l in
                memcmp(l.baseAddress!, s.baseAddress!, s.count) == 0
            }
        case .suffix(let suf):
            if suf.count > s.count { return false }
            if suf.isEmpty || s.isEmpty { return suf.isEmpty }
            return suf.withUnsafeBufferPointer { l in
                memcmp(l.baseAddress!, s.baseAddress! + (s.count - suf.count), suf.count) == 0
            }
        case .glob(let tokens):
            return tokens.withUnsafeBufferPointer { matchTokens($0, s) }
        }
    }

    /// Iterative wildcard matcher (`*` backtracking with a single saved position).
    static func matchTokens(_ t: UnsafeBufferPointer<GlobToken>, _ s: UnsafeBufferPointer<UInt8>) -> Bool {
        var ti = 0
        var si = 0
        var starT = -1
        var starS = 0
        let tn = t.count
        let sn = s.count
        while si < sn {
            if ti < tn {
                switch t[ti] {
                case .star:
                    starT = ti
                    starS = si
                    ti += 1
                    continue
                case .byte(let b):
                    if s[si] == b {
                        ti += 1; si += 1
                        continue
                    }
                case .anyChar:
                    let (_, len) = decodeScalar(s, at: si)
                    ti += 1; si += len
                    continue
                case .charClass(let cls):
                    let (sc, len) = decodeScalar(s, at: si)
                    if cls.matches(sc) {
                        ti += 1; si += len
                        continue
                    }
                }
            }
            // Mismatch: backtrack to last star.
            if starT >= 0 {
                ti = starT + 1
                starS += 1
                // keep scalar boundaries
                while starS < sn, s[starS] & 0xC0 == 0x80 { starS += 1 }
                si = starS
                continue
            }
            return false
        }
        while ti < tn, t[ti] == .star { ti += 1 }
        return ti == tn
    }
}

/// A gitignore-style glob that can be matched against relative paths. Used for include/exclude
/// globs passed by the app.
public struct GlobPattern: Sendable, Hashable {
    let rule: IgnoreRule

    /// Returns nil for empty patterns or comments.
    public init?(_ pattern: String) {
        guard let r = IgnoreRule(line: Substring(pattern)) else { return nil }
        rule = r
    }

    /// Whether the pattern itself matches `relativePath` (ignoring negation). Does not
    /// consider ancestors; see `matchesPathOrAncestor`.
    public func matches(relativePath: String, isDirectory: Bool) -> Bool {
        var p = relativePath
        return p.withUTF8 { buf in
            let b = trimSlashes(buf)
            return rule.matches(path: b, basenameStart: basenameStart(b), isDirectory: isDirectory)
        }
    }

    /// Whether the pattern matches the path or any of its ancestor directories.
    public func matchesPathOrAncestor(relativePath: String, isDirectory: Bool) -> Bool {
        var p = relativePath
        return p.withUTF8 { buf in
            let b = trimSlashes(buf)
            return matchesSelfOrAncestor(b, isDirectory: isDirectory)
        }
    }

    func matchesSelfOrAncestor(_ b: UnsafeBufferPointer<UInt8>, isDirectory: Bool) -> Bool {
        var start = 0
        for i in 0..<b.count where b[i] == UInt8(ascii: "/") {
            let prefix = UnsafeBufferPointer(rebasing: b[0..<i])
            if rule.matches(path: prefix, basenameStart: start, isDirectory: true) { return true }
            start = i + 1
        }
        return rule.matches(path: b, basenameStart: start, isDirectory: isDirectory)
    }
}

@inline(__always)
func basenameStart(_ b: UnsafeBufferPointer<UInt8>) -> Int {
    var i = b.count
    while i > 0 {
        if b[i - 1] == UInt8(ascii: "/") { return i }
        i -= 1
    }
    return 0
}

@inline(__always)
func trimSlashes(_ b: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8> {
    var lo = 0
    var hi = b.count
    while lo < hi, b[lo] == UInt8(ascii: "/") { lo += 1 }
    while hi > lo, b[hi - 1] == UInt8(ascii: "/") { hi -= 1 }
    if lo == 0 && hi == b.count { return b }
    return UnsafeBufferPointer(rebasing: b[lo..<hi])
}
