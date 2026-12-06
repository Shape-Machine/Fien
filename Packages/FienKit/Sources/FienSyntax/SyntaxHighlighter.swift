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

/// Incremental Tree-sitter parsing and highlighting for one document.
@MainActor
public final class SyntaxHighlighter {
    public let grammar: SyntaxGrammar
    private let parserBox = ParserBox()
    private var tree: MutableTree?
    private var buffer: TextBuffer
    private var generation = 0
    private var parsing = false
    private var pendingReparse = false
    private let queue = DispatchQueue(label: "fien.syntax", qos: .userInitiated)
    /// Buffers smaller than this are parsed synchronously on edit.
    public var syncParseLimit = 1 << 20
    /// Called on the main actor when a (background) parse finished and highlights changed.
    public var onReparse: (() -> Void)?

    private var injectionCache: [Int: (tree: MutableTree, grammar: SyntaxGrammar)] = [:]
    /// Combined injections (`injection.combined`) for the current tree: every fragment of one
    /// language parsed together as a single document, e.g. the HTML between template tags.
    private var combinedCache: (tree: ObjectIdentifier, trees: [(tree: MutableTree, grammar: SyntaxGrammar)])?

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
        reparse(full: false)
    }

    private func reparse(full: Bool) {
        let snapshot = buffer
        generation += 1
        let gen = generation
        if snapshot.length <= syncParseLimit {
            tree = parserBox.parser.parse(tree: full ? nil : tree, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(snapshot))
            return
        }
        if parsing { pendingReparse = true; return }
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
        let context = Predicate.Context(textProvider: { _, pr in
            let s = buffer.offset(of: TextPosition(line: Int(pr.lowerBound.row), column: Int(pr.lowerBound.column)))
            let e = buffer.offset(of: TextPosition(line: Int(pr.upperBound.row), column: Int(pr.upperBound.column)))
            return buffer.string(in: s..<max(s, e))
        })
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

    private func injectedHighlights(in range: Range<Int>, tree: MutableTree) -> [HighlightSpan] {
        guard let inj = grammar.injections else { return [] }
        let cursor = inj.execute(in: tree)
        cursor.setByteRange(range: UInt32(range.lowerBound)..<UInt32(range.upperBound))
        var result: [HighlightSpan] = []
        var used = Set<Int>()
        for (sub, g) in combinedInjections(tree: tree) {
            guard let q = g.highlights else { continue }
            result += collect(query: q, tree: sub, buffer: buffer, range: range, base: 0, laterWins: g.laterPatternsWin)
        }
        while let match = cursor.next() {
            if match.metadata["injection.combined"] != nil { continue }   // handled above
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
            let text = buffer.bytes(in: r)
            var h = Hasher()
            h.combine(gname)
            h.combine(text)
            let key = h.finalize()
            used.insert(key)
            let sub: MutableTree
            if let c = injectionCache[key] { sub = c.tree } else {
                let p = Parser()
                guard (try? p.setLanguage(g.language)) != nil else { continue }
                let local = TextBuffer(bytes: text)
                guard let t = p.parse(tree: nil as MutableTree?, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(local)) else { continue }
                sub = t
                injectionCache[key] = (t, g)
            }
            let localBuffer = TextBuffer(bytes: text)
            var spans = collect(query: q, tree: sub, buffer: localBuffer, range: max(range.lowerBound, r.lowerBound)..<min(range.upperBound, r.upperBound), base: r.lowerBound, laterWins: g.laterPatternsWin)
            // Nested injection: markdown blocks inject markdown_inline per paragraph.
            if g.injections != nil && gname != grammar.name {
                spans += SyntaxHighlighter.nestedInjections(g: g, tree: sub, buffer: localBuffer, base: r.lowerBound)
            }
            result += spans
        }
        if injectionCache.count > 2000 {
            injectionCache = injectionCache.filter { used.contains($0.key) }
        }
        return result
    }

    /// Parses each combined injection language once per tree, over all of its fragments.
    private func combinedInjections(tree: MutableTree) -> [(tree: MutableTree, grammar: SyntaxGrammar)] {
        let id = ObjectIdentifier(tree)
        if let c = combinedCache, c.tree == id { return c.trees }
        var ranges: [String: [SwiftTreeSitter.TSRange]] = [:]
        if let inj = grammar.injections {
            let cursor = inj.execute(in: tree)
            while let match = cursor.next() {
                guard match.metadata["injection.combined"] != nil, let lang = match.metadata["injection.language"],
                      let gname = GrammarRegistry.grammarName(forInjection: lang) else { continue }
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
            if let t = p.parse(tree: nil as MutableTree?, encoding: TSInputEncodingUTF8, readBlock: SyntaxHighlighter.readBlock(buffer)) {
                out.append((t, g))
            }
        }
        combinedCache = (id, out)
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
