import Foundation

/// Parses LSP / TextMate snippet syntax into plain text plus tab stops.
///
/// Supports `$1`, `${1}`, `${1:placeholder}` (nested), `${1|a,b|}` (first choice),
/// `$0`, transforms (ignored; treated as mirrors), variables (`$TM_FILENAME`,
/// `${VAR:default}`) and `\` escapes. Mirrors without content take the text of
/// the first placeholder with the same index. If there is no `$0`, an empty
/// final tab stop is appended at the end of the text.
public enum SnippetParser {
    public typealias TabStop = (index: Int, ranges: [Range<Int>])

    /// - Parameters:
    ///   - snippet: snippet source.
    ///   - variables: values for known variables (e.g. `TM_FILENAME`); unknown variables
    ///     resolve to their default, or to empty.
    /// - Returns: expanded text and tab stops sorted by index (`$0` last). Ranges are UTF-8 offsets in `text`.
    public static func parse(_ snippet: String, variables: [String: String] = [:]) -> (text: String, tabStops: [TabStop]) {
        var parser = Parser(chars: Array(snippet.unicodeScalars))
        let nodes = parser.parseNodes(terminators: [])

        // Collect default text for each tab stop index.
        var defaults: [Int: [Node]] = [:]
        func collect(_ nodes: [Node]) {
            for n in nodes {
                switch n {
                case .tabStop(let i, let children):
                    if defaults[i] == nil, !children.isEmpty { defaults[i] = children }
                    collect(children)
                case .variable(_, let children): collect(children)
                case .text: break
                }
            }
        }
        collect(nodes)

        var out: [UInt8] = []
        var stops: [Int: [Range<Int>]] = [:]
        var order: [Int] = []
        func render(_ nodes: [Node], depth: Int) {
            guard depth < 32 else { return }
            for n in nodes {
                switch n {
                case .text(let s): out.append(contentsOf: s.utf8)
                case .tabStop(let i, let children):
                    let start = out.count
                    let content = children.isEmpty ? (defaults[i] ?? []) : children
                    render(content, depth: depth + 1)
                    if stops[i] == nil { order.append(i) }
                    stops[i, default: []].append(start..<out.count)
                case .variable(let name, let children):
                    if let v = variables[name] { out.append(contentsOf: v.utf8) } else { render(children, depth: depth + 1) }
                }
            }
        }
        render(nodes, depth: 0)

        if stops[0] == nil { stops[0] = [out.count..<out.count] }
        let indices = stops.keys.sorted { a, b in
            if a == 0 { return false }
            if b == 0 { return true }
            return a < b
        }
        let text = String(decoding: out, as: UTF8.self)
        return (text, indices.map { (index: $0, ranges: stops[$0]!) })
    }

    indirect enum Node {
        case text(String)
        case tabStop(Int, [Node])
        case variable(String, [Node])
    }

    struct Parser {
        let chars: [Unicode.Scalar]
        var i = 0

        init(chars: [Unicode.Scalar]) { self.chars = chars }

        var atEnd: Bool { i >= chars.count }
        func peek(_ o: Int = 0) -> Unicode.Scalar? { i + o < chars.count ? chars[i + o] : nil }

        mutating func parseNodes(terminators: Set<Unicode.Scalar>) -> [Node] {
            var nodes: [Node] = []
            var text = String.UnicodeScalarView()
            func flush() {
                if !text.isEmpty { nodes.append(.text(String(text))); text = String.UnicodeScalarView() }
            }
            while let c = peek() {
                if terminators.contains(c) { break }
                if c == "\\", let n = peek(1), n == "$" || n == "}" || n == "\\" || n == "," || n == "|" {
                    text.append(n)
                    i += 2
                    continue
                }
                if c == "$" {
                    let save = i
                    if let node = parseDollar() {
                        flush()
                        nodes.append(node)
                        continue
                    }
                    i = save + 1
                    text.append("$")
                    continue
                }
                text.append(c)
                i += 1
            }
            flush()
            return nodes
        }

        mutating func parseInt() -> Int? {
            var v = 0, any = false
            while let c = peek(), let d = Int(String(c)), c.isASCII {
                v = v &* 10 &+ d
                any = true
                i += 1
            }
            return any ? v : nil
        }

        mutating func parseName() -> String? {
            var s = String.UnicodeScalarView()
            while let c = peek(), c == "_" || (c.isASCII && (c.properties.isAlphabetic || ("0"..."9").contains(c))) {
                if s.isEmpty, ("0"..."9").contains(c) { break }
                s.append(c)
                i += 1
            }
            return s.isEmpty ? nil : String(s)
        }

        /// Result of `parseDollar` per start offset. Parsing at a `$` depends only on its position,
        /// so caching both successes and failures makes the parse linear: without it, unterminated
        /// nested placeholders (`${1:${2:${3:...`) are re-parsed after each enclosing failure,
        /// which is exponential in the nesting depth.
        var dollarMemo: [Int: (node: Node?, end: Int)] = [:]

        /// Parses after `$`. Returns nil if not a valid construct (caller treats `$` literally).
        mutating func parseDollar() -> Node? {
            let start = i
            if let cached = dollarMemo[start] {
                i = cached.end
                return cached.node
            }
            let node = parseDollarUncached()
            dollarMemo[start] = (node, i)
            return node
        }

        mutating func parseDollarUncached() -> Node? {
            i += 1 // '$'
            guard let c = peek() else { return nil }
            if c != "{" {
                if let n = parseInt() { return .tabStop(n, []) }
                if let name = parseName() { return .variable(name, []) }
                return nil
            }
            i += 1 // '{'
            if let n = parseInt() {
                switch peek() {
                case "}":
                    i += 1
                    return .tabStop(n, [])
                case ":":
                    i += 1
                    let children = parseNodes(terminators: ["}"])
                    guard peek() == "}" else { return nil }
                    i += 1
                    return .tabStop(n, children)
                case "|":
                    i += 1
                    var choices: [String] = []
                    var cur = String.UnicodeScalarView()
                    while let ch = peek() {
                        if ch == "\\", let nx = peek(1) {
                            cur.append(nx)
                            i += 2
                            continue
                        }
                        if ch == "," { choices.append(String(cur)); cur = String.UnicodeScalarView(); i += 1; continue }
                        if ch == "|", peek(1) == "}" {
                            choices.append(String(cur))
                            i += 2
                            return .tabStop(n, choices.first.map { $0.isEmpty ? [] : [.text($0)] } ?? [])
                        }
                        cur.append(ch)
                        i += 1
                    }
                    return nil
                case "/":
                    guard skipTransform() else { return nil }
                    return .tabStop(n, [])
                default:
                    return nil
                }
            }
            if let name = parseName() {
                switch peek() {
                case "}":
                    i += 1
                    return .variable(name, [])
                case ":":
                    i += 1
                    let children = parseNodes(terminators: ["}"])
                    guard peek() == "}" else { return nil }
                    i += 1
                    return .variable(name, children)
                case "/":
                    guard skipTransform() else { return nil }
                    return .variable(name, [])
                default:
                    return nil
                }
            }
            return nil
        }

        /// Skips `/regex/format/options}`; positioned at the first `/`.
        mutating func skipTransform() -> Bool {
            i += 1 // first '/'
            // regex
            while let c = peek(), c != "/" { i += c == "\\" ? 2 : 1 }
            guard peek() == "/" else { return false }
            i += 1
            // format (may contain ${1:/upcase} etc.)
            var depth = 0
            while let c = peek() {
                if c == "\\" { i += 2; continue }
                if c == "$", peek(1) == "{" { depth += 1; i += 2; continue }
                if c == "}", depth > 0 { depth -= 1; i += 1; continue }
                if c == "/", depth == 0 { break }
                i += 1
            }
            guard peek() == "/" else { return false }
            i += 1
            // options
            while let c = peek(), c != "}" { i += 1 }
            guard peek() == "}" else { return false }
            i += 1
            return true
        }
    }
}
