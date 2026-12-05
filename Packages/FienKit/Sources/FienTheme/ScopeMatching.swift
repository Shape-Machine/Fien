import Foundation

/// TextMate scope-selector matching.
///
/// A selector component matches a target scope when it is a dot-component prefix of it
/// (`keyword.control` matches `keyword.control.import`, not `keyword.controlx`). Specificity is the
/// number of dot components in the selector; the higher wins, and later rules win ties. Each
/// attribute (foreground, background, font style) is resolved independently, as TextMate does.
public enum ScopeMatcher {
    /// Splits a selector list (`"a.b, c d, -e"`) into simple selectors: comma-separated, descendant
    /// selectors reduced to their last component, exclusions (`-x`) and `|` alternations handled.
    public static func parseSelectorList(_ scope: String) -> [String] {
        var result: [String] = []
        for part in scope.split(whereSeparator: { $0 == "," || $0 == "|" }) {
            // Drop exclusions: "source.js -comment" → "source.js"
            var text = String(part)
            if let dash = text.range(of: " -") { text = String(text[..<dash.lowerBound]) }
            text = text.replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ")
            let components = text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == ">" || $0 == "\n" })
                .map(String.init)
                .filter { !$0.hasPrefix("-") && !$0.isEmpty }
            if let last = components.last {
                // Strip left/right anchors like "L:" / "R:" used in some Sublime themes.
                let cleaned = last.hasPrefix("L:") || last.hasPrefix("R:") || last.hasPrefix("B:") ? String(last.dropFirst(2)) : last
                if !cleaned.isEmpty { result.append(cleaned) }
            }
        }
        return result
    }

    /// Specificity of `selector` against `scope`, or nil when it does not match.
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

    /// Resolves a single TextMate scope against rules. Returns nil when no rule sets anything.
    public static func style(forScope scope: String, rules: [ThemeRule]) -> TokenStyle? {
        resolve(scope: scope, rules: rules)?.style
    }

    /// Resolves and also reports the highest specificity that contributed.
    static func resolve(scope: String, rules: [ThemeRule]) -> (style: TokenStyle, score: Int)? {
        var fg: (Int, Int, ThemeColor)?
        var bg: (Int, Int, ThemeColor)?
        var font: (Int, Int, String)?
        func better(_ a: (Int, Int)?, _ b: (Int, Int)) -> Bool {
            guard let a else { return true }
            return b.0 > a.0 || (b.0 == a.0 && b.1 >= a.1)
        }
        for (index, rule) in rules.enumerated() {
            var best: Int?
            for sel in rule.selectors {
                if let s = matchScore(selector: sel, scope: scope), s > (best ?? -1) { best = s }
            }
            guard let score = best else { continue }
            if let c = rule.foreground, better(fg.map { ($0.0, $0.1) }, (score, index)) { fg = (score, index, c) }
            if let c = rule.background, better(bg.map { ($0.0, $0.1) }, (score, index)) { bg = (score, index, c) }
            if let f = rule.fontStyle, better(font.map { ($0.0, $0.1) }, (score, index)) { font = (score, index, f) }
        }
        if fg == nil && bg == nil && font == nil { return nil }
        var style = TokenStyle(foreground: fg?.2, background: bg?.2)
        if let f = font?.2 {
            let words = f.lowercased().split(separator: " ")
            style.bold = words.contains("bold")
            style.italic = words.contains("italic")
            style.underline = words.contains("underline")
            style.strikethrough = words.contains("strikethrough")
        }
        // A rule with only an explicit empty fontStyle resets but sets nothing visible.
        if style == TokenStyle() { return nil }
        let score = max(fg?.0 ?? 0, bg?.0 ?? 0, font?.0 ?? 0)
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
    /// *strong* match (rule specificity ≥ min(2, candidate components)); otherwise the first
    /// candidate with any match. This keeps a generic `variable` rule from shadowing a precise
    /// `support.variable.property` rule for `property`.
    static func resolveCapture(_ capture: String, rules: [ThemeRule]) -> TokenStyle? {
        let candidates = CaptureScopes.scopes(forCapture: capture)
        var weak: TokenStyle?
        for scope in candidates {
            guard let (style, score) = ScopeMatcher.resolve(scope: scope, rules: rules) else { continue }
            if score >= min(2, ScopeMatcher.componentCount(scope)) { return style }
            if weak == nil { weak = style }
        }
        return weak
    }
}
