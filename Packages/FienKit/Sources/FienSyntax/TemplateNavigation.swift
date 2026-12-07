import Foundation

/// Text-level navigation for templating languages: the blocks and macros a template defines
/// (Go to symbol) and the other templates it names (Go to definition on `extends`, `include`,
/// `render` …). Keyed by the grammar name, so it works for every template grammar alike.
public enum TemplateNavigation {
    static let templateGrammars: Set<String> = [
        "htmldjango", "jinja", "twig", "liquid", "gotmpl", "gotmpl_yaml", "blade", "glimmer", "erb", "ejs",
    ]

    public static func isTemplate(grammar: String?) -> Bool { grammar.map(templateGrammars.contains) ?? false }

    // MARK: Symbols

    /// (pattern, kind, opens a nesting level). The name is capture group 1.
    private static func symbolPatterns(_ grammar: String) -> [(NSRegularExpression, SyntaxSymbol.Kind)] {
        let defs: [(String, SyntaxSymbol.Kind)]
        switch grammar {
        case "htmldjango", "jinja", "twig":
            defs = [(#"\{%-?\s*block\s+([A-Za-z_][\w.]*)"#, .module),
                    (#"\{%-?\s*macro\s+([A-Za-z_]\w*)"#, .function)]
        case "liquid":
            defs = [(#"\{%-?\s*(?:block|capture)\s+['"]?([\w-]+)"#, .module),
                    (#"\{%-?\s*schema\s*-?%\}()"#, .other)]
        case "gotmpl", "gotmpl_yaml":
            defs = [(#"\{\{-?\s*(?:define|block)\s+"([^"]+)""#, .module)]
        case "blade":
            defs = [(#"@(?:section|push|prepend|fragment)\s*\(\s*['"]([^'"]+)['"]"#, .module)]
        case "glimmer":
            defs = [(#"\{\{#\*inline\s+["']([^"']+)["']"#, .module)]
        case "erb":
            defs = [(#"<%-?=?\s*content_for\s*\(?\s*[:'"](\w+)"#, .module)]
        default:
            defs = []
        }
        return defs.compactMap { p, k in (try? NSRegularExpression(pattern: p)).map { ($0, k) } }
    }

    private static func endPattern(_ grammar: String) -> NSRegularExpression? {
        switch grammar {
        case "htmldjango", "jinja", "twig", "liquid": return try? NSRegularExpression(pattern: #"\{%-?\s*end(?:block|macro|capture)\b"#)
        case "gotmpl", "gotmpl_yaml": return nil
        case "blade": return try? NSRegularExpression(pattern: #"@(?:endsection|show|stop|endpush|endprepend|endfragment)\b"#)
        default: return nil
        }
    }

    /// The blocks, sections and macros `text` defines, nested by their end tags.
    public static func symbols(grammar: String, text: String) -> [SyntaxSymbol] {
        let patterns = symbolPatterns(grammar)
        guard !patterns.isEmpty else { return [] }
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        // Events in document order: opens (with symbol) and ends.
        var events: [(loc: Int, symbol: (String, SyntaxSymbol.Kind, NSRange)?)] = []
        for (re, kind) in patterns {
            for m in re.matches(in: text, range: all) {
                let r = m.range(at: 1)
                let name = r.length > 0 ? ns.substring(with: r) : "schema"
                events.append((m.range.location, (name, kind, r.length > 0 ? r : m.range)))
            }
        }
        if let end = endPattern(grammar) {
            for m in end.matches(in: text, range: all) { events.append((m.range.location, nil)) }
        }
        events.sort { $0.loc < $1.loc }
        // UTF-16 → UTF-8 offsets, walked once in order.
        let utf16 = Array(text.utf16)
        var u8 = 0, u16 = 0, line = 0
        func advance(to target: Int) {
            while u16 < target && u16 < utf16.count {
                let c = utf16[u16]
                if c == 10 { line += 1 }
                if c < 0x80 { u8 += 1 } else if c < 0x800 { u8 += 2 } else if UTF16.isLeadSurrogate(c) { u8 += 4; u16 += 1 } else { u8 += 3 }
                u16 += 1
            }
        }
        let nests = endPattern(grammar) != nil
        var depth = 0
        var out: [SyntaxSymbol] = []
        for e in events {
            guard let (name, kind, r) = e.symbol else { depth = max(0, depth - 1); continue }
            advance(to: r.location)
            let start = u8, startLine = line
            advance(to: r.location + r.length)
            out.append(SyntaxSymbol(name: name, kind: kind, range: start..<u8, line: startLine, depth: depth))
            // Blade's one-line `@section('title', 'Home')` has no end tag.
            if nests && !(grammar == "blade" && isInlineBladeSection(ns, after: r)) && kind != .other { depth += 1 }
        }
        return out
    }

    private static func isInlineBladeSection(_ ns: NSString, after r: NSRange) -> Bool {
        let rest = ns.substring(from: min(ns.length, r.location + r.length + 1)).prefix(200)
        return rest.drop { $0 == " " }.first == ","
    }

    // MARK: References

    /// The template named at `column` (UTF-8 bytes) of `line`, when the caret is on the name in an
    /// `extends`/`include`/`render`… tag.
    public static func reference(grammar: String, line: String, column: Int) -> String? {
        let bytes = Array(line.utf8)
        guard column <= bytes.count else { return nil }
        // Handlebars partials: {{> name}} with an unquoted name.
        if grammar == "glimmer", let re = try? NSRegularExpression(pattern: #"\{\{~?>\s*([\w./-]+)"#) {
            for m in re.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                let r = m.range(at: 1)
                let lo = (line as NSString).substring(to: r.location).utf8.count
                let hi = lo + (line as NSString).substring(with: r).utf8.count
                if column >= lo && column <= hi { return (line as NSString).substring(with: r) }
            }
        }
        // The quoted string around the caret.
        var lo = column, hi = column
        while lo > 0, bytes[lo - 1] != 34, bytes[lo - 1] != 39 { lo -= 1 }
        while hi < bytes.count, bytes[hi] != 34, bytes[hi] != 39 { hi += 1 }
        guard lo > 0, hi < bytes.count, bytes[lo - 1] == bytes[hi], hi > lo else { return nil }
        let name = String(decoding: bytes[lo..<hi], as: UTF8.self)
        let before = String(decoding: bytes[..<(lo - 1)], as: UTF8.self)
        let range = NSRange(location: 0, length: (before as NSString).length)
        guard referencePrefix.firstMatch(in: before, range: range) != nil else { return nil }
        return name
    }

    /// The text before a template name's opening quote must end with a reference keyword, as a
    /// whole word, right before the string: `extends "`, `include('`, `@include('`,
    /// `render partial: "`, `:layout => "`, `{% include ['a.html', "` …
    /// (A keyword merely somewhere earlier on the line — `user` for `use` — doesn't count.)
    private static let referencePrefix: NSRegularExpression = {
        let keywords = ["extends", "include", "includeIf", "includeFirst", "include_once", "import", "from",
                        "embed", "use", "render", "partial", "template", "section", "layout", "component",
                        "each", "sprite"].joined(separator: "|")
        let earlierItems = #"(?:\[\s*(?:(?:"[^"]*"|'[^']*')\s*,\s*)*)?"#          // array of names
        let pattern = #"(?<![\w$.])(?<!\w-)(?:"# + keywords + #")\s*(?:\(\s*|:\s*|=>\s*|=\s*)?"# + earlierItems + "$"
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    /// Absolute paths, best first, where `name` may live relative to the referencing document's
    /// own folder (`include('./header')`, `render "form"` next to the view, `../layouts/base.html`).
    public static func documentRelativeCandidates(grammar: String, name: String, documentPath: String) -> [String] {
        guard !documentPath.isEmpty, !name.hasPrefix("/") else { return [] }
        let dir = (documentPath as NSString).deletingLastPathComponent
        var seen = Set<String>()
        return candidatePaths(grammar: grammar, name: name).compactMap { cand in
            let p = ((dir as NSString).appendingPathComponent(cand) as NSString).standardizingPath
            return seen.insert(p).inserted ? p : nil
        }
    }

    /// Relative paths the named template may live at, best first. A file whose project-relative
    /// path ends with one of these is a match.
    public static func candidatePaths(grammar: String, name: String) -> [String] {
        var n = name
        if n.hasPrefix("/") { n.removeFirst() }
        if n.hasPrefix("./") { n.removeFirst(2) }
        let hasExt = !(n as NSString).pathExtension.isEmpty
        switch grammar {
        case "blade":
            if let r = n.range(of: "::") { n = String(n[r.upperBound...]) }   // package::view
            let p = n.replacingOccurrences(of: ".", with: "/")
            return [p + ".blade.php", "components/" + p + ".blade.php", p + "/index.blade.php"]
        case "erb":
            let dir = (n as NSString).deletingLastPathComponent
            let file = (n as NSString).lastPathComponent
            let partial = (dir.isEmpty ? "" : dir + "/") + "_" + file
            if hasExt { return [partial, n] }
            return [partial + ".html.erb", partial + ".erb", partial + ".turbo_stream.erb", n + ".html.erb", n + ".erb"]
        case "liquid":
            if hasExt { return [n] }
            return ["snippets/" + n + ".liquid", "sections/" + n + ".liquid", "_includes/" + n + ".liquid",
                    "templates/" + n + ".liquid", "layout/" + n + ".liquid", n + ".liquid", "_includes/" + n + ".html"]
        case "glimmer":
            if hasExt { return [n] }
            return [n + ".hbs", n + ".handlebars", "partials/" + n + ".hbs", "partials/" + n + ".handlebars"]
        case "ejs":
            return hasExt ? [n] : [n + ".ejs", n]
        default:
            return hasExt ? [n] : [n, n + ".html"]
        }
    }

    /// The best file for `name` among `files` (project-relative "/" paths): the first candidate
    /// that matches, preferring files in template folders and nearest to `from`.
    public static func resolve(grammar: String, name: String, files: [String], from: String) -> [String] {
        for cand in candidatePaths(grammar: grammar, name: name) {
            let hits = files.filter { $0 == cand || $0.hasSuffix("/" + cand) }
            if !hits.isEmpty {
                return hits.sorted { score($0, from: from) > score($1, from: from) }
            }
        }
        return []
    }

    private static func score(_ path: String, from: String) -> Int {
        let a = path.split(separator: "/"), b = from.split(separator: "/")
        let common = zip(a, b).prefix { $0 == $1 }.count
        let templateDir = a.contains { ["templates", "views", "layouts", "_includes", "snippets"].contains($0) } ? 100 : 0
        return templateDir + common * 10 - a.count
    }
}
