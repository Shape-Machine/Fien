import Foundation

/// A compiled TextMate scope selector (one comma-separated alternative of a rule's `scope`).
///
/// Grammar (as in TextMate / vscode-textmate):
/// - `a, b` and `a | b`: either matches (OR);
/// - `a b`: descendant: `a` must match an ancestor scope (in order) of whatever `b` matches;
/// - `-x`: exclusion: the scope stack must not contain anything `x` matches;
/// - `( … )`: grouping; operands written next to each other (`a -b (c)`) must all match (AND).
///
/// An element matches a scope when it is a dot-segment prefix of it (`keyword.control` matches
/// `keyword.control.import`, not `keyword.controlx`). `L:`/`R:`/`B:` anchors are ignored.
public indirect enum ScopeSelector: Sendable, Hashable {
    case path([String])
    case not(ScopeSelector)
    case and([ScopeSelector])
    case or([ScopeSelector])

    /// Deepest parenthesis nesting accepted (hostile theme files).
    static let maxNesting = 32

    /// Parses one selector; nil when it is empty or malformed.
    public static func parse(_ text: String) -> ScopeSelector? {
        var p = Parser(tokens: tokenize(text))
        guard let s = p.orExpr(depth: 0), p.i == p.tokens.count else { return nil }
        return s
    }

    /// Specificity of a match against a scope stack (`stack[0]` is the root, last is the token's own
    /// scope), or nil when it does not match. Index 0 of the result is the token's own scope, then
    /// its parent and so on; each value is the number of dot segments of the selector element
    /// matched at that depth. Compare with `ScopeMatcher.isMoreSpecific`.
    public func match(_ stack: [String]) -> [Int]? {
        switch self {
        case .path(let elements):
            var score = [Int](repeating: 0, count: stack.count)
            // Greedy from the leaf: each element at the deepest scope still available, so the
            // match sits as deep as possible (TextMate's ranking prefers deeper matches).
            var pos = stack.count - 1
            for element in elements.reversed() {
                var found = false
                while pos >= 0 {
                    defer { pos -= 1 }
                    if let n = ScopeMatcher.matchScore(selector: element, scope: stack[pos]) {
                        score[stack.count - 1 - pos] = n
                        found = true
                        break
                    }
                }
                if !found { return nil }
            }
            return score
        case .not(let inner):
            return inner.match(stack) == nil ? [Int](repeating: 0, count: stack.count) : nil
        case .and(let parts):
            var score = [Int](repeating: 0, count: stack.count)
            for part in parts {
                guard let s = part.match(stack) else { return nil }
                for k in score.indices { score[k] = max(score[k], s[k]) }
            }
            return score
        case .or(let parts):
            var best: [Int]?
            for part in parts {
                if let s = part.match(stack), best == nil || ScopeMatcher.isMoreSpecific(s, than: best!) { best = s }
            }
            return best
        }
    }

    enum Token: Equatable { case ident(String), comma, bar, minus, open, close }

    static func tokenize(_ text: String) -> [Token] {
        var out: [Token] = []
        var current = ""
        func flush() {
            guard !current.isEmpty else { return }
            var s = current
            current = ""
            for anchor in ["L:", "R:", "B:"] where s.hasPrefix(anchor) { s.removeFirst(2) }
            if !s.isEmpty { out.append(.ident(s)) }
        }
        for c in text {
            switch c {
            case ",": flush(); out.append(.comma)
            case "|": flush(); out.append(.bar)
            case "(": flush(); out.append(.open)
            case ")": flush(); out.append(.close)
            case "-" where current.isEmpty: out.append(.minus)
            case ">": flush()   // Sublime child combinator: treated as descendant
            default:
                if c.isWhitespace { flush() } else { current.append(c) }
            }
        }
        flush()
        return out
    }

    struct Parser {
        let tokens: [Token]
        var i = 0

        mutating func orExpr(depth: Int) -> ScopeSelector? {
            guard depth <= ScopeSelector.maxNesting else { return nil }
            var parts: [ScopeSelector] = []
            repeat {
                guard let a = andExpr(depth: depth) else { return nil }
                parts.append(a)
            } while eat(.comma) || eat(.bar)
            return parts.count == 1 ? parts[0] : .or(parts)
        }

        mutating func andExpr(depth: Int) -> ScopeSelector? {
            var parts: [ScopeSelector] = []
            while i < tokens.count, tokens[i] != .comma, tokens[i] != .bar, tokens[i] != .close {
                guard let o = operand(depth: depth) else { return nil }
                parts.append(o)
            }
            if parts.isEmpty { return nil }
            return parts.count == 1 ? parts[0] : .and(parts)
        }

        mutating func operand(depth: Int) -> ScopeSelector? {
            guard i < tokens.count, depth <= ScopeSelector.maxNesting else { return nil }
            switch tokens[i] {
            case .minus:
                i += 1
                return operand(depth: depth + 1).map { .not($0) }
            case .open:
                i += 1
                guard let inner = orExpr(depth: depth + 1), eat(.close) else { return nil }
                return inner
            case .ident:
                var path: [String] = []
                while i < tokens.count, case .ident(let s) = tokens[i] { path.append(s); i += 1 }
                return .path(path)
            default:
                return nil
            }
        }

        mutating func eat(_ t: Token) -> Bool {
            if i < tokens.count, tokens[i] == t { i += 1; return true }
            return false
        }
    }
}

/// TextMate scope-selector matching and theme rule resolution.
///
/// Rules are matched against a scope *stack* (root first, e.g. `["source.python", "string.quoted"]`).
/// Ranking follows TextMate: a match on a deeper scope wins; at equal depth the longer (more dot
/// segments) element wins; then matches on ancestor scopes break the tie, deepest first; later rules
/// win full ties. Each attribute (foreground, background, font style) is resolved independently.
public enum ScopeMatcher {
    /// Splits a rule's scope string into its comma-separated selectors (commas inside parentheses
    /// stay), trimmed. Selectors that do not parse are dropped.
    public static func parseSelectorList(_ scope: String) -> [String] {
        var result: [String] = []
        var depth = 0
        var current = ""
        func flush() {
            let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
            current = ""
            if !t.isEmpty, ScopeSelector.parse(t) != nil { result.append(t) }
        }
        for c in scope {
            switch c {
            case "(": depth += 1; current.append(c)
            case ")": depth = max(0, depth - 1); current.append(c)
            case "," where depth == 0: flush()
            default: current.append(c)
            }
        }
        flush()
        return result
    }

    /// Specificity of one selector *element* against one scope (dot segments of the element), or nil.
    @inline(__always)
    public static func matchScore(selector: String, scope: String) -> Int? {
        if selector == scope { return componentCount(selector) }
        if scope.count > selector.count, scope.hasPrefix(selector),
           scope[scope.index(scope.startIndex, offsetBy: selector.count)] == "." {
            return componentCount(selector)
        }
        return nil
    }

    static func componentCount(_ s: String) -> Int {
        s.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: ".") ? 1 : 0) }
    }

    /// TextMate ranking of two match scores (see `ScopeSelector.match`): leaf first, then ancestors.
    public static func isMoreSpecific(_ a: [Int], than b: [Int]) -> Bool {
        for k in 0..<max(a.count, b.count) {
            let x = k < a.count ? a[k] : 0, y = k < b.count ? b[k] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// The TextMate root scope for an editor language id (`python` → `source.python`).
    public static func languageScope(forLanguageID id: String) -> String? {
        let known: [String: String] = [
            "swift": "source.swift", "javascript": "source.js", "javascriptreact": "source.js.jsx",
            "typescript": "source.ts", "typescriptreact": "source.tsx", "python": "source.python",
            "go": "source.go", "rust": "source.rust", "json": "source.json", "html": "text.html.basic",
            "xml": "text.xml", "css": "source.css", "scss": "source.css.scss", "less": "source.css.less",
            "shellscript": "source.shell", "markdown": "text.html.markdown", "yaml": "source.yaml",
            "toml": "source.toml", "c": "source.c", "cpp": "source.cpp", "objective-c": "source.objc",
            "makefile": "source.makefile", "dockerfile": "source.dockerfile", "ruby": "source.ruby",
            "sql": "source.sql", "ini": "source.ini", "diff": "source.diff", "git-commit": "text.git-commit",
            "java": "source.java", "kotlin": "source.kotlin", "php": "source.php", "lua": "source.lua",
            "plaintext": "text.plain",
        ]
        if let s = known[id] { return s }
        let trimmed = id.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return "source." + trimmed
    }

    /// Resolves a single TextMate scope against rules. Returns nil when no rule sets anything.
    public static func style(forScope scope: String, rules: [ThemeRule]) -> TokenStyle? {
        resolve(stack: [scope], rules: rules)?.style
    }

    /// Resolves a scope stack (root first) against rules.
    public static func style(forScopes stack: [String], rules: [ThemeRule]) -> TokenStyle? {
        resolve(stack: stack, rules: rules)?.style
    }

    static func resolve(scope: String, rules: [ThemeRule]) -> (style: TokenStyle, score: Int)? {
        resolve(stack: [scope], rules: rules)
    }

    /// Resolves and also reports the highest specificity on the token's own scope that contributed
    /// (dot segments of the winning element; 0 when only ancestor scopes matched).
    static func resolve(stack: [String], rules: [ThemeRule]) -> (style: TokenStyle, score: Int)? {
        guard !stack.isEmpty else { return nil }
        var fg: ([Int], ThemeColor)?
        var bg: ([Int], ThemeColor)?
        var font: ([Int], String)?
        // Rules are scanned in order, so `>=` lets a later rule win a full tie.
        func better(_ a: [Int]?, _ b: [Int]) -> Bool {
            guard let a else { return true }
            return !isMoreSpecific(a, than: b)
        }
        for rule in rules {
            var best: [Int]?
            for sel in rule.compiled {
                if let s = sel.match(stack), best == nil || isMoreSpecific(s, than: best!) { best = s }
            }
            guard let score = best else { continue }
            if let c = rule.foreground, better(fg?.0, score) { fg = (score, c) }
            if let c = rule.background, better(bg?.0, score) { bg = (score, c) }
            if let f = rule.fontStyle, better(font?.0, score) { font = (score, f) }
        }
        if fg == nil && bg == nil && font == nil { return nil }
        var style = TokenStyle(foreground: fg?.1, background: bg?.1)
        if let f = font?.1 {
            let words = f.lowercased().split(separator: " ")
            style.bold = words.contains("bold")
            style.italic = words.contains("italic")
            style.underline = words.contains("underline")
            style.strikethrough = words.contains("strikethrough")
        }
        // A rule with only an explicit empty fontStyle resets but sets nothing visible.
        if style == TokenStyle() { return nil }
        let score = max(fg?.0.first ?? 0, bg?.0.first ?? 0, font?.0.first ?? 0)
        return (style, score)
    }
}

/// Maps tree-sitter highlight capture names (nvim / helix / tree-sitter conventions) to a
/// prioritized list of TextMate scopes.
public enum CaptureScopes {
    /// Captures that never receive styling.
    static let ignored: Set<String> = ["spell", "nospell", "none", "conceal", "text", "markup", "_"]

    static let table: [String: [String]] = {
        let keyword = ["keyword", "storage.type", "storage.modifier"]
        let control = ["keyword.control", "keyword"]
        let property = ["variable.other.property", "support.variable.property", "variable.other.object.property",
                        "variable.other.member", "meta.object-literal.key", "support.type.property-name"]
        let parameter = ["variable.parameter"]
        let heading = ["markup.heading", "entity.name.section"]
        let bold = ["markup.bold"]
        let italic = ["markup.italic"]
        let url = ["markup.underline.link", "string.other.link"]
        let linkLabel = ["string.other.link", "markup.link", "markup.underline.link"]
        let raw = ["markup.inline.raw", "markup.raw", "markup.fenced_code", "string"]
        let atRule = ["keyword.control.at-rule", "keyword.control", "keyword"]
        let function = ["entity.name.function", "support.function"]
        let method = ["entity.name.function.member", "entity.name.function", "support.function"]
        let macro = ["entity.name.function.macro", "entity.name.function.preprocessor", "support.function.macro", "entity.name.function"]
        let namespace = ["entity.name.namespace", "entity.name.module", "entity.name.type.module", "support.module", "entity.name.type"]
        let number = ["constant.numeric"]
        let escape = ["constant.character.escape"]
        let regex = ["string.regexp"]
        let delimiter = ["punctuation.separator", "punctuation.terminator", "punctuation.delimiter", "punctuation"]

        return [
            // Keywords
            "keyword": keyword,
            "keyword.function": ["keyword.function", "storage.type.function", "keyword", "storage.type"],
            "keyword.return": ["keyword.control.return", "keyword.control.flow", "keyword.control", "keyword"],
            "keyword.operator": ["keyword.operator.word", "keyword.operator", "keyword"],
            "keyword.control": control,
            "keyword.conditional": ["keyword.control.conditional", "keyword.control", "keyword"],
            "keyword.conditional.ternary": ["keyword.operator.ternary", "keyword.operator", "keyword"],
            "keyword.repeat": ["keyword.control.loop", "keyword.control", "keyword"],
            "keyword.import": ["keyword.control.import", "keyword.control", "keyword"],
            "keyword.include": ["keyword.control.import", "keyword.control", "keyword"],
            "keyword.export": ["keyword.control.export", "keyword.control", "keyword"],
            "keyword.exception": ["keyword.control.exception", "keyword.control.trycatch", "keyword.control", "keyword"],
            "keyword.coroutine": ["keyword.control.flow", "keyword.control", "keyword"],
            "keyword.directive": ["keyword.control.directive", "meta.preprocessor", "keyword.control", "keyword"],
            "keyword.type": ["storage.type", "keyword.type", "keyword"],
            "keyword.modifier": ["storage.modifier", "keyword"],
            "keyword.storage": ["storage.modifier", "storage.type", "keyword"],
            "keyword.debug": control,
            "keyword.special": keyword,
            "conditional": ["keyword.control.conditional", "keyword.control", "keyword"],
            "repeat": ["keyword.control.loop", "keyword.control", "keyword"],
            "include": ["keyword.control.import", "keyword.control", "keyword"],
            "exception": ["keyword.control.exception", "keyword.control", "keyword"],
            "storageclass": ["storage.modifier", "keyword"],
            // CSS at-rules (captured as bare names by some grammars)
            "media": atRule, "charset": atRule, "keyframes": atRule, "supports": atRule,
            "import": ["keyword.control.import", "keyword.control.at-rule", "keyword"],

            // Strings & characters
            "string": ["string"],
            "string.special": ["string.other", "constant.other.symbol", "string"],
            "string.special.key": ["support.type.property-name", "meta.object-literal.key", "string"],
            "string.special.symbol": ["constant.other.symbol", "string"],
            "string.special.url": url + ["string"],
            "string.special.path": ["string.other.path", "string"],
            "string.escape": escape,
            "string.regex": regex,
            "string.regexp": regex,
            "string.documentation": ["comment.block.documentation", "string"],
            "escape": escape,
            "character": ["constant.character", "string"],
            "character.special": ["constant.character.escape", "constant.character"],

            // Comments
            "comment": ["comment"],
            "comment.documentation": ["comment.block.documentation", "comment"],

            // Numbers & constants
            "number": number, "number.float": number, "float": number,
            "boolean": ["constant.language.boolean", "constant.language"],
            "constant": ["constant.other", "variable.other.constant", "constant"],
            "constant.builtin": ["constant.language", "support.constant"],
            "constant.macro": ["constant.other.macro", "support.constant", "constant"],

            // Functions
            "function": function,
            "function.call": function,
            "function.builtin": ["support.function.builtin", "support.function", "entity.name.function"],
            "function.method": method,
            "function.method.call": method,
            "function.macro": macro,
            "function.special": macro,
            "method": method,
            "method.call": method,
            "constructor": ["entity.name.function.constructor", "entity.name.type.class", "entity.name.class",
                            "entity.name.type", "support.class", "entity.name.function"],

            // Types
            "type": ["entity.name.type", "entity.name.class", "support.type", "storage.type"],
            "type.builtin": ["support.type.builtin", "support.type", "storage.type", "entity.name.type"],
            "type.definition": ["entity.name.type", "entity.name.class", "support.type"],
            "type.qualifier": ["storage.modifier", "keyword"],
            "type.parameter": ["entity.name.type.parameter", "entity.name.type"],

            // Variables & members
            "variable": ["variable"],
            "variable.builtin": ["variable.language"],
            "variable.parameter": parameter,
            "variable.parameter.builtin": ["variable.language", "variable.parameter"],
            "variable.member": property,
            "parameter": parameter,
            "property": property,
            "field": property,
            "attribute": ["entity.other.attribute-name", "meta.decorator", "storage.type.annotation"],
            "attribute.builtin": ["entity.other.attribute-name", "meta.decorator"],
            "label": ["entity.name.label", "punctuation.definition.label"],
            "namespace": namespace,
            "module": namespace,
            "module.builtin": ["support.module"] + namespace,

            // Operators & punctuation
            "operator": ["keyword.operator"],
            "punctuation": ["punctuation"],
            "punctuation.bracket": ["punctuation.bracket", "punctuation.section.brackets", "meta.brace", "punctuation"],
            "punctuation.delimiter": delimiter,
            "delimiter": delimiter,
            "punctuation.special": ["punctuation.section.embedded", "punctuation.definition.template-expression",
                                    "punctuation.special", "punctuation"],

            // Markup / tags
            "tag": ["entity.name.tag"],
            "tag.builtin": ["entity.name.tag"],
            "tag.attribute": ["entity.other.attribute-name"],
            "tag.delimiter": ["punctuation.definition.tag"],
            "tag.error": ["invalid", "entity.name.tag"],
            "embedded": ["meta.embedded"],
            "error": ["invalid"],
            "text.title": heading, "markup.heading": heading,
            "text.strong": bold, "markup.strong": bold, "markup.bold": bold,
            "text.emphasis": italic, "markup.italic": italic, "markup.emphasis": italic,
            "text.strike": ["markup.strikethrough"], "markup.strikethrough": ["markup.strikethrough"],
            "text.underline": ["markup.underline"], "markup.underline": ["markup.underline"],
            "text.uri": url, "markup.link.url": url,
            "markup.link": ["markup.link", "string.other.link"],
            "text.reference": linkLabel, "markup.link.label": linkLabel, "markup.link.text": linkLabel,
            "text.literal": raw, "markup.raw": raw,
            "markup.list": ["punctuation.definition.list", "markup.list", "beginning.punctuation.definition.list"],
            "markup.quote": ["markup.quote"], "text.quote": ["markup.quote"],
            "text.math": ["markup.math", "string"], "markup.math": ["markup.math", "string"],
            "text.diff.add": ["markup.inserted"], "diff.plus": ["markup.inserted"], "text.diff.delete": ["markup.deleted"],
            "diff.minus": ["markup.deleted"], "diff.delta": ["markup.changed"],
        ]
    }()

    /// Roots whose tree-sitter capture names mirror TextMate scope names, so an unknown, more
    /// specific capture (e.g. `keyword.control.import`, `markup.heading.1`) is first tried verbatim.
    static let verbatimRoots: Set<String> = ["keyword", "markup"]

    /// Prioritized TextMate scopes for a capture. Unknown dotted captures fall back to their longest
    /// known prefix (`function.method.call.x` → `function.method.call` → `function.method` → …).
    public static func scopes(forCapture rawName: String) -> [String] {
        let name = rawName.hasPrefix("@") ? String(rawName.dropFirst()) : rawName
        if name.isEmpty || ignored.contains(name) { return [] }
        if let exact = table[name] { return exact }
        var prefix = Substring(name)
        while let dot = prefix.lastIndex(of: ".") {
            prefix = prefix[..<dot]
            if ignored.contains(String(prefix)) { return [] }
            if let scopes = table[String(prefix)] {
                let root = name.prefix { $0 != "." }
                return verbatimRoots.contains(String(root)) ? [name] + scopes : scopes
            }
        }
        return []
    }
}

extension Theme {
    /// Two-pass resolution over a capture's candidate scopes: first take the first candidate with a
    /// *strong* match (rule specificity on the token's own scope ≥ min(2, candidate components));
    /// otherwise the first candidate with the best weak match. This keeps a generic `variable` rule from
    /// shadowing a precise `support.variable.property` rule for `property`.
    ///
    /// `languageScope` (e.g. `source.python`) is the root of the scope stack, so language-specific
    /// selectors (`source.python string`) apply only to that language.
    static func resolveCapture(_ capture: String, languageScope: String? = nil, rules: [ThemeRule]) -> TokenStyle? {
        let candidates = CaptureScopes.scopes(forCapture: capture)
        var weak: (style: TokenStyle, score: Int)?
        for scope in candidates {
            let stack = languageScope.map { [$0, scope] } ?? [scope]
            guard let (style, score) = ScopeMatcher.resolve(stack: stack, rules: rules) else { continue }
            if score >= min(2, ScopeMatcher.componentCount(scope)) { return style }
            // A candidate matched on its own scope beats one matched only through the language root.
            if weak == nil || score > weak!.score { weak = (style, score) }
        }
        return weak?.style
    }
}
