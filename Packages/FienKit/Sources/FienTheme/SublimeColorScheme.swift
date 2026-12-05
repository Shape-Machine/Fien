import Foundation

extension Theme {
    /// Sublime Text 4 `globals` keys for each UI slot, in priority order.
    static let sublimeGlobalKeys: [(ThemeColorKey, [String])] = [
        (.background, ["background"]),
        (.foreground, ["foreground"]),
        (.caret, ["caret"]),
        (.selection, ["selection"]),
        (.inactiveSelection, ["inactive_selection"]),
        (.lineHighlight, ["line_highlight"]),
        (.whitespace, ["invisibles"]),
        (.gutterBackground, ["gutter"]),
        (.gutterForeground, ["gutter_foreground"]),
        (.gutterActiveForeground, ["gutter_foreground_highlight"]),
        (.indentGuide, ["guide"]),
        (.activeIndentGuide, ["active_guide", "stack_guide"]),
        (.findMatch, ["find_highlight"]),
        (.findMatchActive, ["find_highlight"]),
        (.findMatchBorder, ["find_highlight_foreground"]),
        (.bracketMatch, ["brackets_background", "bracket_contents_background"]),
        (.wordHighlight, ["highlight", "selection_border"]),
        (.ruler, ["rulers"]),
        (.accent, ["accent"]),
        (.gitAdded, ["line_diff_added"]),
        (.gitModified, ["line_diff_modified"]),
        (.gitDeleted, ["line_diff_deleted"]),
    ]

    /// Loads a Sublime Text `.sublime-color-scheme` (JSON with variables and `color()` adjusters).
    public static func load(sublimeColorScheme data: Data, fallbackName: String) throws -> Theme {
        guard let root = try jsonObject(data) as? [String: Any] else { throw ThemeError.invalidFormat("top level is not an object") }
        let rawVars = root["variables"] as? [String: Any] ?? [:]
        let colors = SublimeColor(variables: rawVars.compactMapValues { $0 as? String })

        var ui: [ThemeColorKey: ThemeColor] = [:]
        let globals = root["globals"] as? [String: Any] ?? [:]
        for (key, names) in sublimeGlobalKeys {
            for n in names {
                if let v = globals[n] as? String, let c = colors.parse(v) { ui[key] = c; break }
            }
        }
        var rules: [ThemeRule] = []
        for case let r as [String: Any] in root["rules"] as? [Any] ?? [] {
            guard let scope = r["scope"] as? String else { continue }
            // "foreground" may be a list (hashed syntax highlighting): use the first color.
            let fgRaw = (r["foreground"] as? String) ?? ((r["foreground"] as? [Any])?.first as? String)
            let fg = fgRaw.flatMap(colors.parse)
            let bg = (r["background"] as? String).flatMap(colors.parse)
            let font = r["font_style"] as? String
            let selectors = ScopeMatcher.parseSelectorList(scope)
            guard !selectors.isEmpty, fg != nil || bg != nil || font != nil else { continue }
            rules.append(ThemeRule(selectors: selectors, foreground: fg, background: bg, fontStyle: font))
        }
        guard ui[.background] != nil || ui[.foreground] != nil || !rules.isEmpty else {
            throw ThemeError.invalidFormat("no globals or rules found")
        }
        if let bg = ui[.background], bg.a < 1 {
            ui[.background] = bg.blended(over: ThemeColor(hex: bg.luminance < 0.4 ? "#000000" : "#FFFFFF"))
        }
        let name = (root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        return Theme(name: name, isDark: nil, colors: ui, rules: rules)
    }
}

/// Parses Sublime's color syntax: hex, `rgb()`/`rgba()`, `hsl()`/`hsla()`, CSS color names,
/// `var(name)` and `color(<color> alpha(…) blend(<color> p%) lightness(…) saturation(…))`.
struct SublimeColor {
    let variables: [String: String]

    func parse(_ text: String) -> ThemeColor? {
        var p = Parser(chars: Array(text), vars: variables, depth: 0)
        let c = p.color()
        p.skipSpace()
        return p.i == p.chars.count ? c : nil
    }

    struct Parser {
        let chars: [Character]
        let vars: [String: String]
        let depth: Int
        var i = 0

        init(chars: [Character], vars: [String: String], depth: Int) {
            self.chars = chars; self.vars = vars; self.depth = depth
        }

        mutating func skipSpace() { while i < chars.count, chars[i].isWhitespace { i += 1 } }

        mutating func word() -> String {
            skipSpace()
            var s = ""
            while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == "_" || chars[i] == "#" {
                s.append(chars[i]); i += 1
            }
            return s
        }

        mutating func eat(_ c: Character) -> Bool {
            skipSpace()
            if i < chars.count, chars[i] == c { i += 1; return true }
            return false
        }

        /// A number with an optional `%` (as a fraction) and optional leading `+`/`-`.
        mutating func number() -> (value: Double, percent: Bool, signed: Bool)? {
            skipSpace()
            var s = ""
            var signed = false
            if i < chars.count, chars[i] == "+" || chars[i] == "-" { signed = true; s.append(chars[i]); i += 1 }
            skipSpace()
            while i < chars.count, chars[i].isNumber || chars[i] == "." { s.append(chars[i]); i += 1 }
            guard let v = Double(s) else { return nil }
            if i < chars.count, chars[i] == "%" { i += 1; return (v / 100, true, signed) }
            if i + 2 < chars.count, String(chars[i..<i + 3]) == "deg" { i += 3 }
            return (v, false, signed)
        }

        mutating func args() -> [Double]? {
            var out: [Double] = []
            repeat {
                guard let n = number() else { return nil }
                out.append(n.value * (n.percent ? 100 : 1))
                if out.count > 4 { return nil }
            } while eat(",") || peekNumber()
            return eat(")") ? out : nil
        }

        mutating func peekNumber() -> Bool {
            skipSpace()
            guard i < chars.count else { return false }
            return chars[i].isNumber || chars[i] == "." || chars[i] == "-"
        }

        mutating func color() -> ThemeColor? {
            let w = word()
            let lower = w.lowercased()
            if w.hasPrefix("#") { return ThemeColor.parse(w) }
            switch lower {
            case "var":
                guard eat("(") else { return nil }
                let name = word()
                guard eat(")"), depth < 16, let raw = vars[name] else { return nil }
                var sub = Parser(chars: Array(raw), vars: vars, depth: depth + 1)
                return sub.color()
            case "rgb", "rgba":
                guard eat("("), let a = args(), a.count >= 3 else { return nil }
                return ThemeColor(r: a[0] / 255, g: a[1] / 255, b: a[2] / 255, a: a.count > 3 ? a[3] : 1)
            case "hsl", "hsla":
                guard eat("("), let a = args(), a.count >= 3 else { return nil }
                return Self.hsl(a[0], a[1] / 100, a[2] / 100, a.count > 3 ? a[3] : 1)
            case "color":
                guard eat("("), var base = color() else { return nil }
                while !eat(")") {
                    let mod = word().lowercased()
                    guard !mod.isEmpty, eat("(") else { return nil }
                    switch mod {
                    case "alpha", "a":
                        guard let n = number(), eat(")") else { return nil }
                        base = base.withAlpha(n.signed ? base.a + n.value : n.value)
                    case "blend", "blenda":
                        guard let other = color(), let n = number(), eat(")") else { return nil }
                        let t: Double = n.value
                        func mix(_ x: Double, _ y: Double) -> Double { x * t + y * (1 - t) }
                        let alpha: Double = mod == "blenda" ? mix(base.a, other.a) : base.a
                        base = ThemeColor(r: mix(base.r, other.r), g: mix(base.g, other.g), b: mix(base.b, other.b), a: alpha)
                    case "lightness", "l", "saturation", "s":
                        guard let n = number(), eat(")") else { return nil }
                        var (h, s, l) = Self.toHSL(base)
                        if mod.hasPrefix("l") { l = n.signed ? l + n.value : n.value } else { s = n.signed ? s + n.value : n.value }
                        base = Self.hsl(h, min(max(s, 0), 1), min(max(l, 0), 1), base.a)
                    case "min-contrast":
                        // Contrast adjustment: ignored, the base color is kept.
                        while i < chars.count, chars[i] != ")" { i += 1 }
                        guard eat(")") else { return nil }
                    default:
                        return nil
                    }
                }
                return base
            default:
                return Self.named[lower].flatMap(ThemeColor.parse)
            }
        }

        static func hsl(_ h: Double, _ s: Double, _ l: Double, _ a: Double) -> ThemeColor {
            let hh = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 360
            func f(_ n: Double) -> Double {
                let k = (n + hh * 12).truncatingRemainder(dividingBy: 12)
                return l - s * min(l, 1 - l) * max(-1, min(k - 3, 9 - k, 1))
            }
            return ThemeColor(r: f(0), g: f(8), b: f(4), a: a)
        }

        static func toHSL(_ c: ThemeColor) -> (Double, Double, Double) {
            let mx = max(c.r, c.g, c.b), mn = min(c.r, c.g, c.b)
            let l = (mx + mn) / 2
            guard mx != mn else { return (0, 0, l) }
            let d = mx - mn
            let s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
            var h: Double
            switch mx {
            case c.r: h = (c.g - c.b) / d + (c.g < c.b ? 6 : 0)
            case c.g: h = (c.b - c.r) / d + 2
            default: h = (c.r - c.g) / d + 4
            }
            h *= 60
            return (h, s, l)
        }

        static let named: [String: String] = [
            "black": "#000000", "white": "#FFFFFF", "red": "#FF0000", "green": "#008000", "blue": "#0000FF",
            "yellow": "#FFFF00", "orange": "#FFA500", "purple": "#800080", "pink": "#FFC0CB", "gray": "#808080",
            "grey": "#808080", "silver": "#C0C0C0", "maroon": "#800000", "olive": "#808000", "lime": "#00FF00",
            "aqua": "#00FFFF", "cyan": "#00FFFF", "teal": "#008080", "navy": "#000080", "fuchsia": "#FF00FF",
            "magenta": "#FF00FF", "brown": "#A52A2A", "gold": "#FFD700", "coral": "#FF7F50", "salmon": "#FA8072",
            "tomato": "#FF6347", "violet": "#EE82EE", "indigo": "#4B0082", "crimson": "#DC143C", "khaki": "#F0E68C",
            "transparent": "#00000000",
        ]
    }
}
