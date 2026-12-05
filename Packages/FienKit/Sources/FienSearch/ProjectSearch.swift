import Darwin
import Foundation
import Synchronization

public struct SearchOptions: Sendable, Hashable {
    public var pattern: String
    public var isRegex: Bool
    public var caseSensitive: Bool
    public var wholeWord: Bool
    /// Gitignore-style globs; when non-empty a file must match at least one (e.g. `*.swift`,
    /// `src/**`). Matched against the file's root-relative path or any of its ancestors.
    public var includeGlobs: [String]
    /// Gitignore-style globs excluded in addition to `.gitignore` (prunes directories).
    public var excludeGlobs: [String]
    public var maxFileSizeBytes: Int
    public var respectGitignore: Bool
    public var includeHidden: Bool

    public init(
        pattern: String,
        isRegex: Bool = false,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        includeGlobs: [String] = [],
        excludeGlobs: [String] = [],
        maxFileSizeBytes: Int = 20 * 1024 * 1024,
        respectGitignore: Bool = true,
        includeHidden: Bool = true
    ) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.includeGlobs = includeGlobs
        self.excludeGlobs = excludeGlobs
        self.maxFileSizeBytes = maxFileSizeBytes
        self.respectGitignore = respectGitignore
        self.includeHidden = includeHidden
    }
}

public struct LineMatch: Sendable, Hashable {
    /// 0-based line number.
    public let lineNumber: Int
    /// The line without its terminator. Lines longer than `LineMatch.maxDisplayBytes` are
    /// trimmed to a window around the first match (`lineTextByteOffset` says where it starts).
    public let lineText: String
    /// UTF-16 ranges of the matches within `lineText` (matches outside a trimmed window are
    /// omitted or clamped).
    public let utf16Ranges: [Range<Int>]
    /// UTF-8 byte ranges of the matches within the original, untrimmed line.
    public let byteRanges: [Range<Int>]
    /// Byte offset in the original line where `lineText` starts (0 unless trimmed).
    public let lineTextByteOffset: Int

    public static let maxDisplayBytes = 500

    public init(lineNumber: Int, lineText: String, utf16Ranges: [Range<Int>], byteRanges: [Range<Int>], lineTextByteOffset: Int = 0) {
        self.lineNumber = lineNumber
        self.lineText = lineText
        self.utf16Ranges = utf16Ranges
        self.byteRanges = byteRanges
        self.lineTextByteOffset = lineTextByteOffset
    }
}

public struct FileSearchResult: Sendable {
    public let url: URL
    public let relativePath: String
    public let matches: [LineMatch]
}

public enum SearchError: Error, Sendable, Equatable {
    case invalidRegex(pattern: String, message: String)
    case rootNotFound(String)
}

public struct ProjectSearch: Sendable {
    public let root: URL
    public let options: SearchOptions

    public init(root: URL, options: SearchOptions) {
        self.root = root.standardizedFileURL
        self.options = options
    }

    /// Streams one result per file with at least one match, in no particular order.
    /// - Parameter overrides: unsaved editor buffer contents keyed by file URL; these are searched
    ///   instead of the file on disk (and included even if the file does not exist on disk yet,
    ///   as long as it is under the root and not ignored/excluded).
    /// Cancelling the consuming task or dropping the stream stops work promptly.
    public func run(overrides: [URL: String] = [:]) -> AsyncThrowingStream<FileSearchResult, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: FileSearchResult.self)
        let cancel = CancelFlag()
        continuation.onTermination = { _ in cancel.cancel() }
        let me = self
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try me.execute(overrides: overrides, cancel: cancel) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// Synchronous variant of `run`, collecting all results sorted by relative path.
    public func search(overrides: [URL: String] = [:]) throws -> [FileSearchResult] {
        let out = Mutex<[FileSearchResult]>([])
        try execute(overrides: overrides, cancel: CancelFlag()) { r in out.withLock { $0.append(r) } }
        return out.withLock { $0 }.sorted { $0.relativePath < $1.relativePath }
    }

    /// Searches a single in-memory text (e.g. for in-file find).
    public static func matches(in text: String, options: SearchOptions) throws -> [LineMatch] {
        guard !options.pattern.isEmpty else { return [] }
        let matcher = try CompiledMatcher(options)
        var t = text
        return t.withUTF8 { buf in matcher.search(UnsafeRawBufferPointer(buf), skipBinary: false) }
    }

    func execute(overrides: [URL: String], cancel: CancelFlag, emit: @escaping @Sendable (FileSearchResult) -> Void) throws {
        guard !options.pattern.isEmpty else { return }
        let matcher = try CompiledMatcher(options)
        var isDir: ObjCBool = false
        let rootPath = root.path(percentEncoded: false).trimmingTrailingSlashes()
        guard FileManager.default.fileExists(atPath: rootPath, isDirectory: &isDir), isDir.boolValue else {
            throw SearchError.rootNotFound(rootPath)
        }

        let walker = FileWalker(
            root: root, excludeGlobs: options.excludeGlobs,
            respectGitignore: options.respectGitignore, includeHidden: options.includeHidden)
        let includes = options.includeGlobs.compactMap { GlobPattern($0) }

        // Overrides keyed by standardized absolute path.
        var overrideByPath: [String: String] = [:]
        for (url, text) in overrides {
            overrideByPath[url.standardizedFileURL.path(percentEncoded: false)] = text
        }
        let overridesRef = overrideByPath
        let maxSize = options.maxFileSizeBytes
        let readers = ReaderPool()

        @Sendable func searchFile(_ f: RawFile, reader: inout FileReader) {
            if !includes.isEmpty {
                let ok = f.path.withUnsafeBufferPointer { b in
                    let rel = UnsafeBufferPointer(rebasing: b[f.relStart...])
                    return includes.contains { $0.matchesSelfOrAncestor(rel, isDirectory: false) }
                }
                if !ok { return }
            }
            let path = f.absolutePath
            let lineMatches: [LineMatch]
            if let text = overridesRef[path] {
                var t = text
                lineMatches = t.withUTF8 { matcher.search(UnsafeRawBufferPointer($0), skipBinary: false) }
            } else {
                guard let buf = reader.read(path: f.path, maxSize: maxSize) else { return }
                lineMatches = matcher.search(buf, skipBinary: false)
            }
            if !lineMatches.isEmpty, !cancel.isCancelled {
                emit(FileSearchResult(
                    url: URL(filePath: path, directoryHint: .notDirectory),
                    relativePath: f.relativePath, matches: lineMatches))
            }
        }

        // Walk and search concurrently: file batches are searched on the walker's threads.
        // Literal (and literal-prefiltered regex) searches are bound by open()/read() in the
        // kernel, which contends beyond ~6 threads; full regex scans are CPU bound in ICU.
        let cap = matcher.isCPUBound ? 12 : 6
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, cap))
        walker.walkStreaming(cancel: cancel, workers: workers) { batch in
            var reader = readers.take()
            for f in batch {
                if cancel.isCancelled { break }
                searchFile(f, reader: &reader)
            }
            readers.give(reader)
        }
        if cancel.isCancelled { return }

        // Unsaved buffers for files that don't exist on disk yet.
        if !overrideByPath.isEmpty {
            let ignore = IgnoreMatcher(root: root, extraPatterns: options.excludeGlobs, respectGitignore: options.respectGitignore)
            var reader = FileReader()
            defer { reader.deallocate() }
            for path in overrideByPath.keys.sorted() {
                guard path.hasPrefix(rootPath + "/"), !FileManager.default.fileExists(atPath: path) else { continue }
                let rel = String(path.dropFirst(rootPath.count + 1))
                if ignore.isIgnored(relativePath: rel, isDirectory: false) { continue }
                if !options.includeHidden, rel.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
                let bytes = Array(path.utf8)
                searchFile(RawFile(path: bytes, relStart: bytes.count - rel.utf8.count), reader: &reader)
            }
        }
    }
}

/// Recycles read buffers between file batches.
final class ReaderPool: Sendable {
    private let pool = Mutex<[FileReader]>([])

    func take() -> FileReader { pool.withLock { $0.popLast() } ?? FileReader() }
    func give(_ r: FileReader) { pool.withLock { $0.append(r) } }

    deinit {
        pool.withLock { readers in
            for i in readers.indices { readers[i].deallocate() }
        }
    }
}

// MARK: - File reading

/// Reads whole files into a reusable buffer with POSIX `open/read`.
struct FileReader: @unchecked Sendable {
    private var buffer: UnsafeMutableRawPointer?
    private var capacity = 0

    mutating func deallocate() {
        buffer?.deallocate()
        buffer = nil
    }

    /// Reads a whole file. With `skipBinary`, the first 8 KB is read first and the file is
    /// rejected (nil) without reading the rest if it contains a NUL byte.
    mutating func read(path: [UInt8], maxSize: Int, skipBinary: Bool = true) -> UnsafeRawBufferPointer? {
        var cpath = path
        cpath.append(0)
        let fd = cpath.withUnsafeBufferPointer {
            open(UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), O_RDONLY | O_CLOEXEC)
        }
        if fd < 0 { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        let size = Int(st.st_size)
        if size > maxSize || size == 0 { return nil }
        if size + 1 > capacity {
            buffer?.deallocate()
            capacity = max(size + 1, 256 * 1024)
            buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        }
        let probe = skipBinary ? min(size, 8192) : size
        var got = readFully(fd, buffer!, probe)
        if got < 0 { return nil }
        if skipBinary, memchr(buffer!, 0, got) != nil { return nil }
        if got == probe, probe < size {
            let more = readFully(fd, buffer! + got, size - got)
            if more < 0 { return nil }
            got += more
        }
        return UnsafeRawBufferPointer(start: buffer, count: got)
    }

    private func readFully(_ fd: Int32, _ dst: UnsafeMutableRawPointer, _ count: Int) -> Int {
        var got = 0
        while got < count {
            let r = Darwin.read(fd, dst + got, count - got)
            if r < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if r == 0 { break }
            got += r
        }
        return got
    }
}

// MARK: - Matching engine

/// Approximate byte frequency in source code; lower = rarer. Used to pick the memchr byte.
let byteCommonness: [UInt8] = {
    var t = [UInt8](repeating: 0, count: 256)
    let common = " etaoinsrlcdupmhfgbyvw\n\tkx_.,;()=/\"'-0123456789{}[]<>:*#+!&|ETAOINSRLCDUPMHFGBYVWKXJQZjqz$%@?^~`\\"
    var rank = 255
    for b in common.utf8 {
        t[Int(b)] = UInt8(max(1, rank))
        rank -= 2
    }
    return t
}()

@inline(__always)
func asciiLower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b | 0x20 : b }

@inline(__always)
func isWordByte(_ b: UInt8) -> Bool {
    (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b >= 0x80
}

struct CompiledMatcher: @unchecked Sendable {
    enum Kind {
        case literal(LiteralFinder)
        case regex(NSRegularExpression, prefilter: LiteralFinder?)
    }

    let kind: Kind
    let wholeWord: Bool

    init(_ o: SearchOptions) throws {
        wholeWord = o.wholeWord
        let pattern = o.pattern
        let patternIsASCII = pattern.utf8.allSatisfy { $0 < 0x80 }
        let literal: String?
        if !o.isRegex {
            literal = pattern
        } else if CompiledMatcher.isPlainLiteral(pattern) {
            literal = pattern
        } else {
            literal = nil
        }
        if let literal, o.caseSensitive || patternIsASCII {
            kind = .literal(LiteralFinder(needle: Array(literal.utf8), caseInsensitive: !o.caseSensitive))
            return
        }
        var regexPattern = literal.map { NSRegularExpression.escapedPattern(for: $0) } ?? pattern
        if o.wholeWord { regexPattern = wholeWordPattern(regexPattern, literal: literal) }
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if !o.caseSensitive { opts.insert(.caseInsensitive) }
        let re: NSRegularExpression
        do {
            re = try NSRegularExpression(pattern: regexPattern, options: opts)
        } catch {
            throw SearchError.invalidRegex(pattern: pattern, message: error.localizedDescription)
        }
        var prefilter: LiteralFinder? = nil
        if o.isRegex, let req = CompiledMatcher.requiredLiteral(pattern) {
            let isASCII = req.utf8.allSatisfy { $0 < 0x80 }
            if o.caseSensitive || isASCII {
                prefilter = LiteralFinder(needle: Array(req.utf8), caseInsensitive: !o.caseSensitive)
            }
        }
        kind = .regex(re, prefilter: prefilter)
    }

    /// True for regexes with no literal prefilter (ICU scans every byte of every file).
    var isCPUBound: Bool {
        if case .regex(_, let pre) = kind { return pre == nil }
        return false
    }

    static let metaChars: Set<Character> = ["\\", "^", "$", ".", "|", "?", "*", "+", "(", ")", "[", "]", "{", "}"]

    static func isPlainLiteral(_ p: String) -> Bool {
        !p.contains { metaChars.contains($0) }
    }

    /// Extracts the longest literal substring that every match of the regex must contain, or nil.
    /// Conservative: gives up on alternation, inline flags/lookaround and unusual escapes.
    static func requiredLiteral(_ pattern: String) -> String? {
        let p = Array(pattern)
        var best: [Character] = []
        var run: [Character] = []
        func flush() {
            if run.count > best.count { best = run }
            run.removeAll()
        }
        var i = 0
        while i < p.count {
            let c = p[i]
            switch c {
            case "|":
                return nil
            case "\\":
                guard i + 1 < p.count else { return nil }
                let e = p[i + 1]
                if e.isLetter || e.isNumber {
                    if "xuUpPkNcQEe0123456789".contains(e) { return nil }
                    flush()  // \w \d \s \b \n etc.
                } else {
                    run.append(e)
                }
                i += 2
                continue
            case "[":
                flush()
                // Skip the bracket expression (with nesting).
                var depth = 0
                var j = i
                while j < p.count {
                    if p[j] == "\\" { j += 2; continue }
                    if p[j] == "[" { depth += 1 }
                    else if p[j] == "]", j > i + 1 || depth > 1 {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    j += 1
                }
                i = j + 1
                continue
            case "(":
                if i + 1 < p.count, p[i + 1] == "?" { return nil }
                flush()
                var depth = 0
                var j = i
                while j < p.count {
                    if p[j] == "\\" { j += 2; continue }
                    if p[j] == "[" {
                        // skip class inside group
                        j += 1
                        while j < p.count, p[j] != "]" { if p[j] == "\\" { j += 1 }; j += 1 }
                    } else if p[j] == "(" { depth += 1 }
                    else if p[j] == ")" {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    j += 1
                }
                i = j + 1
                continue
            case "*", "?", "{":
                if !run.isEmpty { run.removeLast() }
                flush()
                if c == "{" {
                    while i < p.count, p[i] != "}" { i += 1 }
                }
            case "+":
                flush()
            case ".", "^", "$", ")", "]", "}":
                flush()
            default:
                run.append(c)
            }
            i += 1
        }
        flush()
        // A trailing quantifier issue is handled above; empty or tiny literals aren't useful.
        return best.isEmpty ? nil : String(best)
    }

    /// Finds all matches in `buf` and returns them grouped by line.
    func search(_ buf: UnsafeRawBufferPointer, skipBinary: Bool) -> [LineMatch] {
        let n = buf.count
        if n == 0 { return [] }
        let base = buf.baseAddress!.assumingMemoryBound(to: UInt8.self)
        if skipBinary, memchr(base, 0, min(n, 8192)) != nil { return [] }
        let bytes = UnsafeBufferPointer(start: base, count: n)
        var ranges: [Range<Int>] = []
        switch kind {
        case .literal(let finder):
            var pos = 0
            let len = finder.needle.count
            while let hit = finder.find(bytes, from: pos) {
                if wholeWord {
                    let okStart = hit == 0 || !isWordByte(bytes[hit - 1])
                    let okEnd = hit + len >= n || !isWordByte(bytes[hit + len])
                    // Only enforce the boundary where the needle itself starts/ends with a word char.
                    let needStart = isWordByte(finder.needle[0])
                    let needEnd = isWordByte(finder.needle[len - 1])
                    if (needStart && !okStart) || (needEnd && !okEnd) {
                        pos = hit + 1
                        continue
                    }
                }
                ranges.append(hit..<(hit + len))
                pos = hit + max(len, 1)
            }
        case .regex(let re, let prefilter):
            if let prefilter {
                // Run the regex only on lines that contain the required literal.
                var pos = 0
                while let hit = prefilter.find(bytes, from: pos) {
                    let ls = lineStart(bytes, hit)
                    let le = lineEnd(bytes, hit)
                    regexLine(re, bytes, ls, le, into: &ranges)
                    pos = le + 1
                    if pos >= n { break }
                }
            } else {
                regexWhole(re, bytes, into: &ranges)
            }
        }
        if ranges.isEmpty { return [] }
        return buildLineMatches(bytes, ranges)
    }

    @inline(__always)
    func lineStart(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int {
        var j = i
        while j > 0, b[j - 1] != 10 { j -= 1 }
        return j
    }

    @inline(__always)
    func lineEnd(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int {
        let n = b.count
        if i >= n { return n }
        if let p = memchr(b.baseAddress! + i, 10, n - i) {
            return b.baseAddress!.distance(to: p.assumingMemoryBound(to: UInt8.self))
        }
        return n
    }

    func regexLine(_ re: NSRegularExpression, _ b: UnsafeBufferPointer<UInt8>, _ ls: Int, _ le: Int, into ranges: inout [Range<Int>]) {
        var end = le
        if end > ls, b[end - 1] == 13 { end -= 1 }
        let line = UnsafeBufferPointer(rebasing: b[ls..<end])
        let str = decodeText(line)
        let ns = str as NSString
        var cursor = UTF16Cursor(line)
        re.enumerateMatches(in: str, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let r = m?.range, r.location != NSNotFound, r.length > 0 else { return }
            let s = cursor.byteOffset(forUTF16: r.location)
            let e = cursor.byteOffset(forUTF16: r.location + r.length)
            ranges.append((ls + s)..<(ls + e))
        }
    }

    func regexWhole(_ re: NSRegularExpression, _ b: UnsafeBufferPointer<UInt8>, into ranges: inout [Range<Int>]) {
        let ns: NSString = NSString(bytes: b.baseAddress!, length: b.count, encoding: NSUTF8StringEncoding)
            ?? (decodeText(b) as NSString)
        var cursor = UTF16Cursor(b)
        re.enumerateMatches(in: ns as String, options: [], range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let r = m?.range, r.location != NSNotFound, r.length > 0 else { return }
            let s = cursor.byteOffset(forUTF16: r.location)
            let e = cursor.byteOffset(forUTF16: r.location + r.length)
            ranges.append(s..<e)
        }
    }

    /// Groups sorted byte ranges into lines, clamping ranges to their starting line.
    func buildLineMatches(_ b: UnsafeBufferPointer<UInt8>, _ ranges: [Range<Int>]) -> [LineMatch] {
        var out: [LineMatch] = []
        var lineNo = 0
        var counted = 0  // newlines counted in b[0..<counted]
        var i = 0
        let n = b.count
        while i < ranges.count {
            let first = ranges[i]
            let ls = lineStart(b, first.lowerBound)
            lineNo += countNewlines(b, counted, ls)
            counted = ls
            var le = lineEnd(b, first.lowerBound)
            if le > ls, b[le - 1] == 13 { le -= 1 }
            var lineRanges: [Range<Int>] = []
            while i < ranges.count, ranges[i].lowerBound <= le, ranges[i].lowerBound >= ls {
                let r = ranges[i]
                if r.lowerBound < le || (r.lowerBound == le && lineRanges.isEmpty && r.isEmpty) {
                    lineRanges.append((r.lowerBound - ls)..<(min(r.upperBound, le) - ls))
                } else if r.lowerBound == le && r.upperBound > le {
                    // A match starting at the line terminator: keep an empty marker at line end.
                    lineRanges.append((le - ls)..<(le - ls))
                }
                i += 1
            }
            if lineRanges.isEmpty { continue }
            out.append(makeLineMatch(b, lineNo: lineNo, ls: ls, le: le, ranges: lineRanges))
            _ = n
        }
        return out
    }

    func makeLineMatch(_ b: UnsafeBufferPointer<UInt8>, lineNo: Int, ls: Int, le: Int, ranges: [Range<Int>]) -> LineMatch {
        let line = UnsafeBufferPointer(rebasing: b[ls..<le])
        let len = line.count
        var winStart = 0
        var winEnd = len
        if len > LineMatch.maxDisplayBytes {
            let first = ranges[0].lowerBound
            winStart = max(0, first - 150)
            while winStart > 0, winStart < len, line[winStart] & 0xC0 == 0x80 { winStart -= 1 }
            winEnd = min(len, winStart + LineMatch.maxDisplayBytes)
            while winEnd < len, winEnd > winStart, line[winEnd] & 0xC0 == 0x80 { winEnd -= 1 }
        }
        let window = UnsafeBufferPointer(rebasing: line[winStart..<winEnd])
        let text = decodeText(window)
        var utf16: [Range<Int>] = []
        utf16.reserveCapacity(ranges.count)
        var ascii = true
        for byte in window where byte >= 0x80 { ascii = false; break }
        for r in ranges {
            let lo = max(r.lowerBound, winStart)
            let hi = min(r.upperBound, winEnd)
            if lo > hi || (lo == hi && !r.isEmpty) { continue }
            if ascii {
                utf16.append((lo - winStart)..<(hi - winStart))
            } else {
                let a = utf16Count(window, 0, lo - winStart)
                let c = a + utf16Count(window, lo - winStart, hi - winStart)
                utf16.append(a..<c)
            }
        }
        return LineMatch(lineNumber: lineNo, lineText: text, utf16Ranges: utf16, byteRanges: ranges, lineTextByteOffset: winStart)
    }
}

@inline(__always)
func countNewlines(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int {
    var c = 0
    var i = from
    while i < to {
        c &+= b[i] == 10 ? 1 : 0
        i += 1
    }
    return c
}

/// Length of the valid UTF-8 sequence starting at `i`, or 0 if the byte at `i` does not start
/// one (it is then decoded as a single Latin-1 character by `decodeText`).
@inline(__always)
func utf8SequenceLength(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int {
    let n = b.count
    let b0 = b[i]
    if b0 < 0x80 { return 1 }
    @inline(__always) func cont(_ k: Int, _ lo: UInt8 = 0x80, _ hi: UInt8 = 0xBF) -> Bool {
        k < n && b[k] >= lo && b[k] <= hi
    }
    switch b0 {
    case 0xC2...0xDF: return cont(i + 1) ? 2 : 0
    case 0xE0: return cont(i + 1, 0xA0) && cont(i + 2) ? 3 : 0
    case 0xE1...0xEC, 0xEE, 0xEF: return cont(i + 1) && cont(i + 2) ? 3 : 0
    case 0xED: return cont(i + 1, 0x80, 0x9F) && cont(i + 2) ? 3 : 0
    case 0xF0: return cont(i + 1, 0x90) && cont(i + 2) && cont(i + 3) ? 4 : 0
    case 0xF1...0xF3: return cont(i + 1) && cont(i + 2) && cont(i + 3) ? 4 : 0
    case 0xF4: return cont(i + 1, 0x80, 0x8F) && cont(i + 2) && cont(i + 3) ? 4 : 0
    default: return 0
    }
}

/// Decodes UTF-8; if the bytes are not valid UTF-8, each invalid byte becomes the Latin-1
/// character with the same value (so legacy-encoded files stay readable and offsets map exactly).
func decodeText(_ b: UnsafeBufferPointer<UInt8>) -> String {
    if let s = String(validating: b, as: UTF8.self) { return s }
    var scalars = String.UnicodeScalarView()
    var i = 0
    while i < b.count {
        let len = utf8SequenceLength(b, i)
        if len == 0 {
            scalars.append(Unicode.Scalar(b[i]))
            i += 1
        } else {
            let (v, _) = decodeScalar(b, at: i)
            scalars.append(Unicode.Scalar(v) ?? "\u{FFFD}")
            i += len
        }
    }
    return String(scalars)
}

/// UTF-16 units of `decodeText(b[from..<to])`.
@inline(__always)
func utf16Count(_ b: UnsafeBufferPointer<UInt8>, _ from: Int, _ to: Int) -> Int {
    var c = 0
    var i = from
    while i < to {
        if b[i] < 0x80 { c += 1; i += 1; continue }
        let len = utf8SequenceLength(b, i)
        c += len == 4 ? 2 : 1
        i += max(len, 1)
    }
    return c
}

/// Converts monotonically increasing UTF-16 offsets (into `decodeText(b)`) to byte offsets.
struct UTF16Cursor {
    let b: UnsafeBufferPointer<UInt8>
    var byte = 0
    var unit = 0

    init(_ b: UnsafeBufferPointer<UInt8>) { self.b = b }

    mutating func byteOffset(forUTF16 target: Int) -> Int {
        if target < unit { byte = 0; unit = 0 }
        let n = b.count
        while unit < target, byte < n {
            if b[byte] < 0x80 { unit += 1; byte += 1; continue }
            let len = utf8SequenceLength(b, byte)
            unit += len == 4 ? 2 : 1
            byte += max(len, 1)
        }
        return min(byte, n)
    }
}

/// Byte-level substring finder: memchr on the rarest needle byte, then verify.
struct LiteralFinder: Sendable {
    let needle: [UInt8]
    let lowered: [UInt8]
    let caseInsensitive: Bool
    /// Offset of the anchor byte in the needle.
    let anchor: Int
    let anchorA: UInt8
    let anchorB: UInt8

    init(needle: [UInt8], caseInsensitive: Bool) {
        self.needle = needle
        self.caseInsensitive = caseInsensitive && needle.contains { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
        lowered = needle.map(asciiLower)
        var best = 0
        var bestScore = Int.max
        for (i, b) in needle.enumerated() {
            var s = Int(byteCommonness[Int(b)])
            if self.caseInsensitive, (b >= 65 && b <= 90) || (b >= 97 && b <= 122) {
                // Two memchr streams: cost roughly doubles.
                s = Int(byteCommonness[Int(asciiLower(b))]) + Int(byteCommonness[Int(asciiLower(b) & ~0x20)])
            }
            if s < bestScore { bestScore = s; best = i }
        }
        anchor = best
        let a = needle.isEmpty ? 0 : needle[best]
        if self.caseInsensitive, (a >= 65 && a <= 90) || (a >= 97 && a <= 122) {
            anchorA = asciiLower(a)
            anchorB = asciiLower(a) & ~0x20
        } else {
            anchorA = a
            anchorB = a
        }
    }

    /// Returns the start of the first occurrence at or after `from`.
    func find(_ b: UnsafeBufferPointer<UInt8>, from: Int) -> Int? {
        let len = needle.count
        let n = b.count
        guard len > 0, from + len <= n else { return nil }
        let base = b.baseAddress!
        var scan = from + anchor
        let lastScan = n - len + anchor  // inclusive
        return needle.withUnsafeBufferPointer { nd in
            lowered.withUnsafeBufferPointer { lw in
                while scan <= lastScan {
                    let remaining = lastScan - scan + 1
                    var p: Int
                    if anchorA == anchorB {
                        guard let q = memchr(base + scan, Int32(anchorA), remaining) else { return nil }
                        p = base.distance(to: q.assumingMemoryBound(to: UInt8.self))
                    } else {
                        // Case-insensitive letter: (byte | 0x20) == lowercase letter.
                        guard let q = memchrFolded(base + scan, remaining, anchorA) else { return nil }
                        p = scan + q
                    }
                    let start = p - anchor
                    if caseInsensitive {
                        var ok = true
                        var k = 0
                        while k < len {
                            if asciiLower(base[start + k]) != lw[k] { ok = false; break }
                            k += 1
                        }
                        if ok { return start }
                    } else if memcmp(base + start, nd.baseAddress!, len) == 0 {
                        return start
                    }
                    scan = p + 1
                }
                return nil
            }
        }
    }
}

/// Finds the first byte `x` with `x | 0x20 == lower` (`lower` must be an ASCII lowercase letter).
@inline(__always)
func memchrFolded(_ p: UnsafePointer<UInt8>, _ n: Int, _ lower: UInt8) -> Int? {
    var i = 0
    let target = SIMD16<UInt8>(repeating: lower)
    let fold = SIMD16<UInt8>(repeating: 0x20)
    let raw = UnsafeRawPointer(p)
    while i + 32 <= n {
        let v0 = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self) | fold
        let v1 = raw.loadUnaligned(fromByteOffset: i + 16, as: SIMD16<UInt8>.self) | fold
        let m0 = v0 .== target
        let m1 = v1 .== target
        if any(m0 .| m1) {
            if any(m0) {
                for k in 0..<16 where m0[k] { return i + k }
            }
            for k in 0..<16 where m1[k] { return i + 16 + k }
        }
        i += 32
    }
    while i < n {
        if p[i] | 0x20 == lower { return i }
        i += 1
    }
    return nil
}

/// Searches several project folders as one project. With more than one root, each result's
/// `relativePath` is prefixed with its folder's name (`Folder/path/to/file`).
public struct MultiRootSearch: Sendable {
    public let searches: [ProjectSearch]

    public init(roots: [URL], options: SearchOptions) {
        searches = roots.map { ProjectSearch(root: $0, options: options) }
    }

    private var prefixes: Bool { searches.count > 1 }

    private func labeled(_ r: FileSearchResult, _ s: ProjectSearch) -> FileSearchResult {
        guard prefixes else { return r }
        return FileSearchResult(url: r.url, relativePath: s.root.lastPathComponent + "/" + r.relativePath, matches: r.matches)
    }

    /// Streams results from every root in turn. A missing root is skipped unless it is the only one.
    public func run(overrides: [URL: String] = [:]) -> AsyncThrowingStream<FileSearchResult, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: FileSearchResult.self)
        let cancel = CancelFlag()
        continuation.onTermination = { _ in cancel.cancel() }
        let me = self
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try me.execute(overrides: overrides, cancel: cancel) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// Synchronous variant, sorted by (prefixed) relative path.
    public func search(overrides: [URL: String] = [:]) throws -> [FileSearchResult] {
        let out = Mutex<[FileSearchResult]>([])
        try execute(overrides: overrides, cancel: CancelFlag()) { r in out.withLock { $0.append(r) } }
        return out.withLock { $0 }.sorted { $0.relativePath < $1.relativePath }
    }

    func execute(overrides: [URL: String], cancel: CancelFlag, emit: @escaping @Sendable (FileSearchResult) -> Void) throws {
        for s in searches {
            if cancel.isCancelled { return }
            do {
                try s.execute(overrides: overrides, cancel: cancel) { emit(labeled($0, s)) }
            } catch SearchError.rootNotFound(let p) {
                if searches.count == 1 { throw SearchError.rootNotFound(p) }
            }
        }
    }
}
