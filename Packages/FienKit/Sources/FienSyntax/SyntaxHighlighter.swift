import Foundation
import FienBuffer
import SwiftTreeSitter
import TreeSitter

/// A highlighted byte range with its Tree-sitter capture name (e.g. "keyword.function").
public struct HighlightSpan: Sendable, Hashable {
    public var range: Range<Int>
    public var capture: String
    public init(range: Range<Int>, capture: String) {
        self.range = range
        self.capture = capture
    }
}

public struct SyntaxSymbol: Sendable, Hashable {
    public enum Kind: String, Sendable { case function, method, `class`, interface, module, constant, type, variable, heading, other }
    public var name: String
    public var kind: Kind
    public var range: Range<Int>       // name range
    public var line: Int
    public var depth: Int
}

/// An edit description in Tree-sitter terms (byte offsets + byte-column points).
public struct SyntaxEdit: Sendable {
    public var startByte: Int, oldEndByte: Int, newEndByte: Int
    public var start: TextPosition, oldEnd: TextPosition, newEnd: TextPosition
    public init(startByte: Int, oldEndByte: Int, newEndByte: Int, start: TextPosition, oldEnd: TextPosition, newEnd: TextPosition) {
        self.startByte = startByte
        self.oldEndByte = oldEndByte
        self.newEndByte = newEndByte
        self.start = start
        self.oldEnd = oldEnd
        self.newEnd = newEnd
    }
}

final class TreeBox: @unchecked Sendable {
    let tree: MutableTree
    init(_ t: MutableTree) { tree = t }
}

final class ParserBox: @unchecked Sendable {
    let parser = Parser()
}

@inline(__always) func point(_ p: TextPosition) -> Point { Point(row: p.line, column: p.column) }

struct InjectionSlot: Hashable {
    let grammar: String
    let start: Int
}

/// LRU cache of parsed injection fragments, bounded by entry count and total text bytes.
struct InjectionCache {
    struct Entry {
        let tree: MutableTree
        let grammar: SyntaxGrammar
        let text: [UInt8]
        var lastUse = 0
    }
    var maxEntries = 512
    var maxBytes = 32 << 20
    private(set) var entries: [Int: Entry] = [:]
    private(set) var totalBytes = 0
    private var clock = 0

    mutating func get(_ key: Int) -> Entry? {
        guard var e = entries[key] else { return nil }
        clock += 1
        e.lastUse = clock
        entries[key] = e
        return e
    }

    /// Lookup without touching recency.
    func peek(_ key: Int) -> Entry? { entries[key] }

    mutating func insert(_ key: Int, _ entry: Entry) {
        if let old = entries[key] { totalBytes -= old.text.count }
        clock += 1
        var e = entry
        e.lastUse = clock
        entries[key] = e
        totalBytes += e.text.count
        trim()
    }

    /// Evicts least recently used entries until within both limits (the newest entry is kept
    /// even if it alone exceeds the byte limit).
    mutating func trim() {
        guard entries.count > maxEntries || totalBytes > maxBytes else { return }
        // Evict down to 3/4 of the limits in one pass so trimming isn't repeated per insert.
        let targetCount = max(1, maxEntries * 3 / 4), targetBytes = maxBytes * 3 / 4
        for (key, e) in entries.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            if entries.count <= targetCount && totalBytes <= targetBytes { break }
            if entries.count == 1 { break }
            entries[key] = nil
            totalBytes -= e.text.count
        }
    }

    mutating func removeAll() {
        entries.removeAll()
        totalBytes = 0
    }
}

/// Incremental Tree-sitter parsing and highlighting for one document.
@MainActor
public final class SyntaxHighlighter {
    public let grammar: SyntaxGrammar
    private let parserBox = ParserBox()
    private var tree: MutableTree? {
        didSet { treeVersion &+= 1 }
    }
    /// Bumped whenever the tree is replaced or edited in place; keys caches derived from the tree
    /// (an `ObjectIdentifier` can be reused after deallocation, and in-place edits keep identity).
    private var treeVersion = 0
    private var buffer: TextBuffer
    private var generation = 0
    private var parsing = false
    private var pendingReparse = false
    private let queue = DispatchQueue(label: "fien.syntax", qos: .userInitiated)
    /// Buffers smaller than this are parsed synchronously on edit.
    public var syncParseLimit = 1 << 20
    /// Called on the main actor when a (background) parse finished and highlights changed.
    public var onReparse: (() -> Void)?

    /// Parsed injection fragments, keyed by a hash of (grammar, content). Bounded LRU.
    private var injectionCache = InjectionCache()
    /// Last cache key parsed for an injection slot (grammar + start offset), so an edited
    /// fragment is reparsed incrementally from its previous tree instead of from scratch.
    private var injectionSlots: [InjectionSlot: Int] = [:]
    private var injectionParsers: [String: Parser] = [:]
    /// Most entries kept in the injection cache.
    public var injectionCacheMaxEntries: Int {
        get { injectionCache.maxEntries }
        set { injectionCache.maxEntries = max(1, newValue); injectionCache.trim() }
    }
    /// Most bytes of fragment text kept in the injection cache (trees are proportional to it).
    public var injectionCacheMaxBytes: Int {
        get { injectionCache.maxBytes }
        set { injectionCache.maxBytes = max(1, newValue); injectionCache.trim() }
    }
    /// Current injection cache size (test/diagnostic hook).
    public var injectionCacheUsage: (entries: Int, bytes: Int) { (injectionCache.entries.count, injectionCache.totalBytes) }
    /// Injection parses performed: from scratch, and incrementally from a previous tree (test hook).
    public private(set) var injectionFullParses = 0
    public private(set) var injectionIncrementalParses = 0
    /// Combined injections (`injection.combined`) for the current tree: every fragment of one
    /// language parsed together as a single document, e.g. the HTML between template tags.
    private var combinedCache: (version: Int, trees: [(tree: MutableTree, grammar: SyntaxGrammar)])?
    /// Last combined trees by grammar name, edited along with the document, so the next combined
    /// parse is incremental instead of reparsing every fragment on each keystroke.
    private var previousCombined: [String: MutableTree] = [:]

    public init?(grammarName: String, buffer: TextBuffer) {
        guard let g = GrammarRegistry.grammar(named: grammarName) else { return nil }
        grammar = g
        self.buffer = buffer
        do { try parserBox.parser.setLanguage(g.language) } catch { return nil }
        reparse(full: true)
    }

    public var hasTree: Bool { tree != nil }

    // MARK: Parsing

    nonisolated static func readBlock(_ buffer: TextBuffer) -> Parser.ReadBlock {
        { offset, _ in
            guard offset < buffer.length else { return nil }
            let bytes = buffer.bytes(in: offset..<min(buffer.length, offset + 64 * 1024))
            return Data(bytes)
        }
    }

    /// Replaces the buffer wholesale (no incremental edit information).
    public func reset(buffer newBuffer: TextBuffer) {
        buffer = newBuffer
        tree = nil
        injectionCache.removeAll()
        injectionSlots.removeAll()
        previousCombined.removeAll()
        combinedCache = nil
        reparse(full: true)
    }

    /// Applies edits (in application order) and reparses incrementally.
    public func apply(edits: [SyntaxEdit], newBuffer: TextBuffer) {
        buffer = newBuffer
        if let tree {
            for e in edits {
                tree.edit(InputEdit(startByte: e.startByte, oldEndByte: e.oldEndByte, newEndByte: e.newEndByte,
                                    startPoint: point(e.start), oldEndPoint: point(e.oldEnd), newEndPoint: point(e.newEnd)))
            }
        }
        // The tree was edited in place: anything derived from it is stale even if it isn't replaced.
        treeVersion &+= 1
        if let c = combinedCache {
            for (t, g) in c.trees { previousCombined[g.name] = t }
        }
        for t in previousCombined.values {
            for e in edits {
                t.edit(InputEdit(startByte: e.startByte, oldEndByte: e.oldEndByte, newEndByte: e.newEndByte,
                                 startPoint: point(e.start), oldEndPoint: point(e.oldEnd), newEndPoint: point(e.newEnd)))
            }
        }
        combinedCache = nil
        reparse(full: false)
    }

    private func reparse(full: Bool) {
        let snapshot = buffer
        generation += 1
        let gen = generation
        // The parser isn't thread-safe: while a background parse runs, even a small buffer
        // waits for it (the completion reparses with the latest text).
        if parsing { pendingReparse = true; return }
        if snapshot.length <= syncParseLimit {
            tree = parserBox.parser.parse(tree: full ? nil : tree, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(snapshot))
            return
        }
        parsing = true
        let old = (full ? nil : tree?.copy()).map { TreeBox($0.mutableCopy()!) }
        let pbox = parserBox
        queue.async { [weak self] in
            let result = pbox.parser.parse(tree: old?.tree, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(snapshot))
            let box = result.map(TreeBox.init)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.parsing = false
                    if gen == self.generation, let box { self.tree = box.tree }
                    self.onReparse?()
                    if self.pendingReparse || gen != self.generation {
                        self.pendingReparse = false
                        self.reparse(full: false)
                    }
                }
            }
        }
    }

    // MARK: Highlights

    /// Highlight spans intersecting `range`, sorted so that later spans should be painted over earlier ones.
    public func highlights(in range: Range<Int>) -> [HighlightSpan] {
        guard let tree, let query = grammar.highlights else { return [] }
        var spans = collect(query: query, tree: tree, buffer: buffer, range: range, base: 0, laterWins: grammar.laterPatternsWin)
        if grammar.injections != nil {
            spans += injectedHighlights(in: range, tree: tree)
        }
        return spans
    }

    private func collect(query: Query, tree: MutableTree, buffer: TextBuffer, range: Range<Int>, base: Int, laterWins: Bool) -> [HighlightSpan] {
        let cursor = query.execute(in: tree)
        let lo = max(0, range.lowerBound - base), hi = max(lo, range.upperBound - base)
        cursor.setByteRange(range: UInt32(lo)..<UInt32(hi))
        let context = SyntaxHighlighter.predicateContext(buffer)
        // Best capture per exact node range.
        var best: [Range<Int>: (pattern: Int, order: Int, name: String)] = [:]
        var order = 0
        while let match = cursor.next() {
            if !match.predicates.isEmpty && !match.allowed(in: context) { continue }
            for cap in match.captures {
                guard let name = cap.name, !name.hasPrefix("_"), name != "spell", name != "nospell", !name.hasPrefix("injection"), name != "conceal" else { continue }
                let br = cap.node.byteRange
                let r = (Int(br.lowerBound) + base)..<(Int(br.upperBound) + base)
                if r.isEmpty { continue }
                if let existing = best[r] {
                    let replace = laterWins ? cap.patternIndex >= existing.pattern : cap.patternIndex < existing.pattern
                    if !replace { continue }
                }
                best[r] = (cap.patternIndex, order, name)
                order += 1
            }
        }
        var spans = best.map { HighlightSpan(range: $0.key, capture: $0.value.name) }
        // Outer ranges first so inner, more specific spans paint over them.
        spans.sort { a, b in
            if a.range.lowerBound != b.range.lowerBound { return a.range.lowerBound < b.range.lowerBound }
            return a.range.count > b.range.count
        }
        return spans
    }

    /// Text provider for query predicates (`#eq?`, `#any-of?`, `#match?`...) over `buffer`.
    nonisolated static func predicateContext(_ buffer: TextBuffer) -> SwiftTreeSitter.Predicate.Context {
        SwiftTreeSitter.Predicate.Context(textProvider: { _, pr in
            let s = buffer.offset(of: TextPosition(line: Int(pr.lowerBound.row), column: Int(pr.lowerBound.column)))
            let e = buffer.offset(of: TextPosition(line: Int(pr.upperBound.row), column: Int(pr.upperBound.column)))
            return buffer.string(in: s..<max(s, e))
        })
    }

    private func injectedHighlights(in range: Range<Int>, tree: MutableTree) -> [HighlightSpan] {
        guard let inj = grammar.injections else { return [] }
        let cursor = inj.execute(in: tree)
        cursor.setByteRange(range: UInt32(range.lowerBound)..<UInt32(range.upperBound))
        let context = SyntaxHighlighter.predicateContext(buffer)
        var result: [HighlightSpan] = []
        for (sub, g) in combinedInjections(tree: tree) {
            guard let q = g.highlights else { continue }
            result += collect(query: q, tree: sub, buffer: buffer, range: range, base: 0, laterWins: g.laterPatternsWin)
        }
        while let match = cursor.next() {
            if match.metadata["injection.combined"] != nil { continue }   // handled above
            if !match.predicates.isEmpty && !match.allowed(in: context) { continue }
            var langName: String? = match.metadata["injection.language"]
            var content: Node?
            for cap in match.captures {
                switch cap.name {
                case "injection.language", "language":
                    let br = cap.node.byteRange
                    langName = buffer.string(in: Int(br.lowerBound)..<Int(br.upperBound))
                case "injection.content", "content":
                    content = cap.node
                default:
                    if let l = cap.metadata["injection.language"] { langName = l }
                }
            }
            guard let node = content, let lname = langName, let gname = GrammarRegistry.grammarName(forInjection: lname),
                  let g = GrammarRegistry.grammar(named: gname), let q = g.highlights else { continue }
            let br = node.byteRange
            let r = Int(br.lowerBound)..<Int(br.upperBound)
            guard !r.isEmpty, r.count < 2 << 20 else { continue }
            // A match can capture content outside the requested range: skip what doesn't overlap
            // before copying, hashing or parsing it. An empty local range must be skipped too —
            // an empty byte range on the query cursor means "everything".
            let lo = max(range.lowerBound, r.lowerBound), hi = min(range.upperBound, r.upperBound)
            guard lo < hi else { continue }
            let text = buffer.bytes(in: r)
            var h = Hasher()
            h.combine(gname)
            h.combine(text)
            let key = h.finalize()
            let slot = InjectionSlot(grammar: gname, start: r.lowerBound)
            let sub: MutableTree
            if let c = injectionCache.get(key) { sub = c.tree } else {
                guard let t = parseInjection(text: text, grammar: g, gname: gname, previous: injectionSlots[slot].flatMap { injectionCache.peek($0) }) else { continue }
                sub = t
                injectionCache.insert(key, InjectionCache.Entry(tree: t, grammar: g, text: text))
            }
            injectionSlots[slot] = key
            let localBuffer = TextBuffer(bytes: text)
            var spans = collect(query: q, tree: sub, buffer: localBuffer, range: lo..<hi, base: r.lowerBound, laterWins: g.laterPatternsWin)
            // Nested injection: markdown blocks inject markdown_inline per paragraph.
            if g.injections != nil && gname != grammar.name {
                spans += SyntaxHighlighter.nestedInjections(g: g, tree: sub, buffer: localBuffer, base: r.lowerBound)
            }
            result += spans
        }
        if injectionSlots.count > injectionCache.maxEntries * 4 {
            injectionSlots = injectionSlots.filter { injectionCache.peek($0.value) != nil }
        }
        return result
    }

    /// Parses an injection fragment, incrementally from `previous` (the tree last parsed at the
    /// same place) when there is one: the difference is described as a single edit (common
    /// prefix/suffix), so typing inside a large embedded block doesn't reparse it from scratch.
    private func parseInjection(text: [UInt8], grammar g: SyntaxGrammar, gname: String, previous: InjectionCache.Entry?) -> MutableTree? {
        let p: Parser
        if let existing = injectionParsers[gname] { p = existing } else {
            p = Parser()
            guard (try? p.setLanguage(g.language)) != nil else { return nil }
            injectionParsers[gname] = p
        }
        let local = TextBuffer(bytes: text)
        if let prev = previous, prev.grammar.name == g.name, let old = prev.tree.copy()?.mutableCopy() {
            let a = prev.text, b = text
            var pre = 0
            let maxPre = min(a.count, b.count)
            while pre < maxPre && a[pre] == b[pre] { pre += 1 }
            var suf = 0
            while suf < maxPre - pre && a[a.count - 1 - suf] == b[b.count - 1 - suf] { suf += 1 }
            let oldEnd = a.count - suf, newEnd = b.count - suf
            old.edit(InputEdit(startByte: pre, oldEndByte: oldEnd, newEndByte: newEnd,
                               startPoint: SyntaxHighlighter.localPoint(at: pre, in: b),
                               oldEndPoint: SyntaxHighlighter.localPoint(at: oldEnd, in: a),
                               newEndPoint: SyntaxHighlighter.localPoint(at: newEnd, in: b)))
            if let t = p.parse(tree: old, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(local)) {
                injectionIncrementalParses += 1
                return t
            }
        }
        injectionFullParses += 1
        return p.parse(tree: nil as MutableTree?, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(local))
    }

    /// Tree-sitter point (row, byte column) of byte `offset` in `text`.
    nonisolated static func localPoint(at offset: Int, in text: [UInt8]) -> Point {
        var row = 0, lineStart = 0
        for i in 0..<min(offset, text.count) where text[i] == 10 { row += 1; lineStart = i + 1 }
        return Point(row: row, column: offset - lineStart)
    }

    /// Parses each combined injection language once per tree, over all of its fragments.
    private func combinedInjections(tree: MutableTree) -> [(tree: MutableTree, grammar: SyntaxGrammar)] {
        if let c = combinedCache, c.version == treeVersion { return c.trees }
        var ranges: [String: [SwiftTreeSitter.TSRange]] = [:]
        if let inj = grammar.injections {
            let cursor = inj.execute(in: tree)
            let context = SyntaxHighlighter.predicateContext(buffer)
            while let match = cursor.next() {
                guard match.metadata["injection.combined"] != nil, let lang = match.metadata["injection.language"],
                      let gname = GrammarRegistry.grammarName(forInjection: lang) else { continue }
                if !match.predicates.isEmpty && !match.allowed(in: context) { continue }
                for cap in match.captures where cap.name == "injection.content" {
                    let n = cap.node
                    guard n.byteRange.count > 0 else { continue }
                    ranges[gname, default: []].append(SwiftTreeSitter.TSRange(points: n.pointRange, bytes: n.byteRange))
                }
            }
        }
        var out: [(tree: MutableTree, grammar: SyntaxGrammar)] = []
        for (gname, rs) in ranges.sorted(by: { $0.key < $1.key }) {
            guard let g = GrammarRegistry.grammar(named: gname) else { continue }
            let p = Parser()
            guard (try? p.setLanguage(g.language)) != nil else { continue }
            // Ranges must be ascending and must not overlap.
            var sorted: [SwiftTreeSitter.TSRange] = []
            for r in rs.sorted(by: { $0.bytes.lowerBound < $1.bytes.lowerBound })
            where sorted.last.map({ r.bytes.lowerBound >= $0.bytes.upperBound }) ?? true { sorted.append(r) }
            p.includedRanges = sorted
            if let t = p.parse(tree: previousCombined[g.name], encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(buffer)) {
                out.append((t, g))
            }
        }
        previousCombined.removeAll()
        combinedCache = (treeVersion, out)
        return out
    }

    @MainActor
    static func nestedInjections(g: SyntaxGrammar, tree: MutableTree, buffer: TextBuffer, base: Int) -> [HighlightSpan] {
        []  // one level of injection is enough for the supported grammars
    }

    // MARK: Structure

    /// Smallest named node strictly containing `range` (for expand-selection).
    public func expandSelection(_ range: Range<Int>) -> Range<Int>? {
        guard let root = tree?.rootNode else { return nil }
        guard var node = root.descendant(in: UInt32(range.lowerBound)..<UInt32(range.upperBound)) else { return nil }
        while true {
            let br = node.byteRange
            let r = Int(br.lowerBound)..<Int(br.upperBound)
            if (r.lowerBound < range.lowerBound || r.upperBound > range.upperBound) && r.lowerBound <= range.lowerBound && r.upperBound >= range.upperBound {
                return r
            }
            guard let p = node.parent else { return nil }
            node = p
        }
    }

    /// Capture name at an offset (e.g. to decide whether we're inside a comment/string for spell checking).
    public func captures(at offset: Int) -> [String] {
        highlights(in: offset..<(offset + 1)).filter { $0.range.contains(offset) }.map(\.capture)
    }

    /// Symbols from the grammar's tags query (or markdown headings).
    public func symbols() -> [SyntaxSymbol] {
        guard let tree else { return [] }
        if grammar.name == "markdown" { return SyntaxHighlighter.markdownHeadings(buffer) }
        if TemplateNavigation.isTemplate(grammar: grammar.name) { return TemplateNavigation.symbols(grammar: grammar.name, text: buffer.string) }
        guard let tags = grammar.tags else { return [] }
        let cursor = tags.execute(in: tree)
        let snapshot = buffer
        let context = Predicate.Context(textProvider: { _, pr in
            let s = snapshot.offset(of: TextPosition(line: Int(pr.lowerBound.row), column: Int(pr.lowerBound.column)))
            let e = snapshot.offset(of: TextPosition(line: Int(pr.upperBound.row), column: Int(pr.upperBound.column)))
            return snapshot.string(in: s..<max(s, e))
        })
        var out: [SyntaxSymbol] = []
        var seen = Set<Int>()
        var stack: [Range<Int>] = []
        while let match = cursor.next() {
            if !match.predicates.isEmpty && !match.allowed(in: context) { continue }
            var nameRange: Range<Int>?
            var kind: SyntaxSymbol.Kind?
            var defRange: Range<Int>?
            for cap in match.captures {
                guard let n = cap.name else { continue }
                let br = cap.node.byteRange
                let r = Int(br.lowerBound)..<Int(br.upperBound)
                if n == "name" { nameRange = r }
                if n.hasPrefix("definition.") {
                    defRange = r
                    switch n.dropFirst("definition.".count) {
                    case "function": kind = .function
                    case "method": kind = .method
                    case "class", "struct", "enum": kind = .class
                    case "interface": kind = .interface
                    case "module", "namespace": kind = .module
                    case "constant": kind = .constant
                    case "type", "macro": kind = .type
                    default: kind = .other
                    }
                }
            }
            guard let nr = nameRange, let k = kind, seen.insert(nr.lowerBound).inserted else { continue }
            let d = defRange ?? nr
            while let top = stack.last, !(top.lowerBound <= d.lowerBound && d.upperBound <= top.upperBound) { stack.removeLast() }
            let name = snapshot.string(in: nr).replacingOccurrences(of: "\n", with: " ")
            out.append(SyntaxSymbol(name: name, kind: k, range: nr, line: snapshot.line(at: nr.lowerBound), depth: stack.count))
            stack.append(d)
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    public static func markdownHeadings(_ buffer: TextBuffer) -> [SyntaxSymbol] {
        var out: [SyntaxSymbol] = []
        var inFence = false
        buffer.forEachLine(0..<buffer.lineCount) { line, start, bytes in
            if bytes.starts(with: Array("```".utf8)) || bytes.starts(with: Array("~~~".utf8)) { inFence.toggle(); return true }
            guard !inFence, bytes.first == 35 else { return true }
            let level = bytes.prefix { $0 == 35 }.count
            guard level <= 6, bytes.count > level, bytes[level] == 32 else { return true }
            let title = String(decoding: bytes[(level + 1)...], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            out.append(SyntaxSymbol(name: title, kind: .heading, range: (start + level + 1)..<(start + bytes.count), line: line, depth: level - 1))
            return true
        }
        return out
    }
}
