import Foundation

/// One key press with modifiers. `key` is normalized lowercase: `"a"`, `"1"`, `"enter"`, `"tab"`,
/// `"escape"`, `"space"`, `"backspace"`, `"delete"` (forward delete), arrows, `"home"`, `"end"`,
/// `"pageup"`, `"pagedown"`, `"f1"`…`"f20"`, or punctuation such as `"["`, `"/"`, `"`"`, `"="`.
public struct KeyStroke: Hashable, Sendable, CustomStringConvertible {
    public var command: Bool
    public var control: Bool
    public var option: Bool
    public var shift: Bool
    public var function: Bool
    public var key: String

    public init(key: String, command: Bool = false, control: Bool = false, option: Bool = false, shift: Bool = false, function: Bool = false) {
        self.key = KeyStroke.normalizeKey(key) ?? key.lowercased()
        self.command = command
        self.control = control
        self.option = option
        self.shift = shift
        self.function = function
    }

    static let namedKeys: Set<String> = [
        "enter", "tab", "escape", "space", "backspace", "delete", "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown", "insert", "help", "clear", "keypad_enter",
    ]

    static let keyAliases: [String: String] = [
        "return": "enter", "ret": "enter", "esc": "escape", "del": "delete", "forward_delete": "delete",
        "forwarddelete": "delete", "page_up": "pageup", "page_down": "pagedown", "pgup": "pageup", "pgdn": "pagedown",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right", " ": "space",
        "plus": "=", "minus": "-", "equals": "=", "equal": "=", "comma": ",", "period": ".", "slash": "/",
        "backslash": "\\", "semicolon": ";", "quote": "'", "backquote": "`", "backtick": "`", "grave": "`",
        "bracketleft": "[", "bracketright": "]", "↩": "enter", "⇥": "tab", "⎋": "escape", "⌫": "backspace",
        "⌦": "delete", "↑": "up", "↓": "down", "←": "left", "→": "right",
    ]

    static func normalizeKey(_ raw: String) -> String? {
        let k = raw.lowercased()
        if let alias = keyAliases[k] { return alias }
        if namedKeys.contains(k) { return k }
        if k.count == 1 { return k }
        if k.hasPrefix("f"), let n = Int(k.dropFirst()), (1...20).contains(n) { return k }
        return nil
    }

    /// Parses `"cmd+shift+p"`, `"ctrl+`"`, `"super+k"` (= cmd), `"alt"`/`"option"`/`"opt"`, `"fn"`.
    /// Case-insensitive. Returns nil for unknown modifiers or keys.
    public static func parse(_ string: String) -> KeyStroke? {
        let s = string.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        var parts = s.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" → key "+" (treated as "=" since that is the physical key)
        if s.hasSuffix("++") { parts.removeLast(2); parts.append("+") }
        else if s == "+" { parts = ["+"] }
        guard let keyPart = parts.popLast(), !keyPart.isEmpty else { return nil }
        var stroke = KeyStroke(key: "")
        for m in parts {
            switch m.lowercased() {
            case "cmd", "command", "super", "meta", "⌘": stroke.command = true
            case "ctrl", "control", "⌃": stroke.control = true
            case "alt", "option", "opt", "⌥": stroke.option = true
            case "shift", "⇧": stroke.shift = true
            case "fn", "function": stroke.function = true
            default: return nil
            }
        }
        guard let key = keyPart == "+" ? "=" : normalizeKey(keyPart) else { return nil }
        stroke.key = key
        return stroke
    }

    /// Canonical text form, e.g. `"ctrl+alt+shift+cmd+p"`.
    public var description: String {
        var parts: [String] = []
        if function { parts.append("fn") }
        if control { parts.append("ctrl") }
        if option { parts.append("alt") }
        if shift { parts.append("shift") }
        if command { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    /// macOS menu-style display, modifiers in ⌃⌥⇧⌘ order: `"⇧⌘P"`, `"⌃`"`, `"⌘↩"`.
    public var displayString: String {
        var s = ""
        if function { s += "fn " }
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        return s + Self.displayKey(key)
    }

    static func displayKey(_ key: String) -> String {
        switch key {
        case "enter": "↩"
        case "keypad_enter": "⌤"
        case "tab": "⇥"
        case "escape": "⎋"
        case "space": "Space"
        case "backspace": "⌫"
        case "delete": "⌦"
        case "up": "↑"
        case "down": "↓"
        case "left": "←"
        case "right": "→"
        case "home": "↖"
        case "end": "↘"
        case "pageup": "⇞"
        case "pagedown": "⇟"
        default: key.count > 1 ? key.uppercased() : key.uppercased()
        }
    }
}

/// A chord: one or more strokes, e.g. `"cmd+k cmd+u"`.
public struct KeySequence: Hashable, Sendable, CustomStringConvertible {
    public var strokes: [KeyStroke]

    public init(_ strokes: [KeyStroke]) { self.strokes = strokes }

    /// Parses whitespace-separated strokes. Nil if empty or any stroke is invalid.
    public static func parse(_ string: String) -> KeySequence? {
        let parts = string.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !parts.isEmpty else { return nil }
        var strokes: [KeyStroke] = []
        for p in parts {
            guard let k = KeyStroke.parse(String(p)) else { return nil }
            strokes.append(k)
        }
        return KeySequence(strokes)
    }

    public var description: String { strokes.map(\.description).joined(separator: " ") }
    /// `"⌘K ⌘U"`
    public var displayString: String { strokes.map(\.displayString).joined(separator: " ") }
}

/// A keymap entry as stored in JSON.
public struct Keybinding: Codable, Sendable, Hashable {
    public var keys: String
    public var command: String
    /// Command arguments. Non-string JSON scalars are converted to strings when decoding.
    public var args: [String: String]?
    public var when: String?

    public init(keys: String, command: String, args: [String: String]? = nil, when: String? = nil) {
        self.keys = keys
        self.command = command
        self.args = args
        self.when = when
    }

    enum CodingKeys: String, CodingKey { case keys, command, args, when }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keys = try c.decode(String.self, forKey: .keys)
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        when = try c.decodeIfPresent(String.self, forKey: .when)
        if let raw = try c.decodeIfPresent([String: JSONValue].self, forKey: .args) {
            args = raw.mapValues { v in
                switch v {
                case .string(let s): s
                case .null: ""
                default: v.jsonText
                }
            }
        } else {
            args = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(keys, forKey: .keys)
        try c.encode(command, forKey: .command)
        try c.encodeIfPresent(args, forKey: .args)
        try c.encodeIfPresent(when, forKey: .when)
    }

    /// Parses a JSONC keymap file (an array of bindings).
    public static func parseList(_ data: Data) throws -> [Keybinding] {
        let value = try JSONC.parseValue(data)
        guard case .array = value else { throw JSONCError("Keymap file must contain a JSON array") }
        let json = try JSONEncoder().encode(value)
        do {
            return try JSONDecoder().decode([Keybinding].self, from: json)
        } catch let DecodingError.keyNotFound(key, ctx) {
            throw JSONCError("Missing \"\(key.stringValue)\" in keymap entry \(ctx.codingPath.first?.intValue.map { "#\($0 + 1)" } ?? "")")
        } catch let DecodingError.typeMismatch(_, ctx) {
            throw JSONCError("Wrong value type in keymap at \(ctx.codingPath.map { $0.intValue.map { "#\($0 + 1)" } ?? $0.stringValue }.joined(separator: "."))")
        }
    }
}

/// Evaluates `when` clauses: identifiers, `!`, `&&`, `||`, parentheses, and `true`/`false`.
/// An identifier is true iff it is in the context set. Malformed expressions evaluate to false;
/// an empty expression is true.
public enum WhenExpression {
    public static func evaluate(_ expr: String, context: Set<String>) -> Bool {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        var p = Parser(tokens: tokenize(trimmed), context: context)
        guard let tokensOK = p.tokensValid, tokensOK, let v = p.parseOr(), p.atEnd else { return false }
        return v
    }

    /// True if the expression parses.
    public static func isValid(_ expr: String) -> Bool {
        let trimmed = expr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        var p = Parser(tokens: tokenize(trimmed), context: [])
        guard p.tokensValid == true, p.parseOr() != nil else { return false }
        return p.atEnd
    }

    enum Token: Equatable { case ident(String), not, and, or, lparen, rparen, invalid }

    static func tokenize(_ s: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(s)
        var i = 0
        func isIdent(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "." || c == ":" || c == "-" }
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            switch c {
            case "!": tokens.append(.not); i += 1
            case "(": tokens.append(.lparen); i += 1
            case ")": tokens.append(.rparen); i += 1
            case "&":
                if i + 1 < chars.count, chars[i + 1] == "&" { tokens.append(.and); i += 2 } else { tokens.append(.invalid); i += 1 }
            case "|":
                if i + 1 < chars.count, chars[i + 1] == "|" { tokens.append(.or); i += 2 } else { tokens.append(.invalid); i += 1 }
            default:
                if isIdent(c) {
                    var j = i
                    while j < chars.count, isIdent(chars[j]) { j += 1 }
                    tokens.append(.ident(String(chars[i..<j])))
                    i = j
                } else {
                    tokens.append(.invalid); i += 1
                }
            }
        }
        return tokens
    }

    struct Parser {
        let tokens: [Token]
        let context: Set<String>
        var pos = 0

        var tokensValid: Bool? { !tokens.contains(.invalid) }
        var atEnd: Bool { pos == tokens.count }

        mutating func parseOr() -> Bool? {
            guard var lhs = parseAnd() else { return nil }
            while pos < tokens.count, tokens[pos] == .or {
                pos += 1
                guard let rhs = parseAnd() else { return nil }
                lhs = lhs || rhs
            }
            return lhs
        }

        mutating func parseAnd() -> Bool? {
            guard var lhs = parseUnary() else { return nil }
            while pos < tokens.count, tokens[pos] == .and {
                pos += 1
                guard let rhs = parseUnary() else { return nil }
                lhs = lhs && rhs
            }
            return lhs
        }

        mutating func parseUnary() -> Bool? {
            guard pos < tokens.count else { return nil }
            switch tokens[pos] {
            case .not:
                pos += 1
                return parseUnary().map { !$0 }
            case .lparen:
                pos += 1
                guard let v = parseOr(), pos < tokens.count, tokens[pos] == .rparen else { return nil }
                pos += 1
                return v
            case .ident(let name):
                pos += 1
                switch name {
                case "true": return true
                case "false": return false
                default: return context.contains(name)
                }
            default:
                return nil
            }
        }
    }
}

/// Resolves key strokes to commands from layered default + user keybindings.
public struct KeymapResolver: Sendable {
    public enum Result: Sendable, Equatable {
        case command(Keybinding)
        /// The strokes are a prefix of at least one chord; wait for the next stroke.
        case prefix
        case none
    }

    struct Entry: Sendable {
        let sequence: KeySequence
        let binding: Keybinding
    }

    private let entries: [Entry]
    private let byFirstStroke: [KeyStroke: [Int]]
    /// User/default entries whose `keys` failed to parse.
    public let invalidBindings: [Keybinding]

    /// `user` entries override `defaults`:
    /// - a user binding for a command replaces all of that command's default bindings (to keep
    ///   a default shortcut as well, list it in the user keymap too);
    /// - an entry with the same keys and `when` replaces the earlier one;
    /// - an entry whose command is `""` removes earlier bindings with the same keys (and the same
    ///   `when`, if it specifies one);
    /// - an entry whose command is `"-name"` removes earlier bindings of `name` with the same keys
    ///   (and the same `when`, if it specifies one).
    public init(defaults: [Keybinding], user: [Keybinding] = []) {
        var list: [Entry] = []
        var invalid: [Keybinding] = []
        // Commands the user has rebound; only valid bindings count, so a typo in keymap.json
        // doesn't leave a command with no shortcut at all.
        let rebound = Set(user.filter { !$0.command.isEmpty && !$0.command.hasPrefix("-") && KeySequence.parse($0.keys) != nil }
            .map(\.command))
        for b in defaults.filter({ !rebound.contains($0.command) }) + user {
            guard let seq = KeySequence.parse(b.keys) else { invalid.append(b); continue }
            let when = Self.normalizedWhen(b.when)
            if b.command.isEmpty || b.command.hasPrefix("-") {
                let target = b.command.isEmpty ? nil : String(b.command.dropFirst())
                list.removeAll { e in
                    e.sequence == seq
                        && (target == nil || e.binding.command == target)
                        && (when == nil || Self.normalizedWhen(e.binding.when) == when)
                }
                continue
            }
            list.removeAll { $0.sequence == seq && Self.normalizedWhen($0.binding.when) == when }
            list.append(Entry(sequence: seq, binding: b))
        }
        var index: [KeyStroke: [Int]] = [:]
        for (i, e) in list.enumerated() { index[e.sequence.strokes[0], default: []].append(i) }
        entries = list
        byFirstStroke = index
        invalidBindings = invalid
    }

    static func normalizedWhen(_ when: String?) -> String? {
        guard let w = when?.filter({ !$0.isWhitespace }), !w.isEmpty else { return nil }
        return w
    }

    /// Exact matches win over chord prefixes; among exact matches whose `when` passes, the
    /// last-defined wins.
    public func resolve(_ strokes: [KeyStroke], context: Set<String>) -> Result {
        guard let first = strokes.first, let candidates = byFirstStroke[first] else { return .none }
        var isPrefix = false
        for i in candidates.reversed() {
            let e = entries[i]
            let seq = e.sequence.strokes
            if seq.count < strokes.count { continue }
            guard Array(seq.prefix(strokes.count)) == strokes else { continue }
            guard WhenExpression.evaluate(e.binding.when ?? "", context: context) else { continue }
            if seq.count == strokes.count { return .command(e.binding) }
            isPrefix = true
        }
        return isPrefix ? .prefix : .none
    }

    /// Key sequences bound to a command, most recently defined (i.e. user) first, de-duplicated.
    public func bindings(forCommand command: String) -> [KeySequence] {
        var seen = Set<KeySequence>()
        var result: [KeySequence] = []
        for e in entries.reversed() where e.binding.command == command && !seen.contains(e.sequence) {
            seen.insert(e.sequence)
            result.append(e.sequence)
        }
        return result
    }

    /// All effective bindings in definition order.
    public var allBindings: [Keybinding] { entries.map(\.binding) }
}

/// Which keys a focused terminal gives to Fien. Shells and terminal programs rely on Control and
/// Option keys (⌃R, ⌃G, ⌥B…), so only these reach Fien's keymap:
/// - keys with Command (⌘W, ⌘P, the ⌘K chords);
/// - bindings whose `when` names `terminalFocus` (a user's way to claim any key);
/// - a few commands for leaving a terminal: ⌃Tab, ⌃⇧Tab and ⌃`.
/// Everything else goes to the shell. To give a key back to the shell, unbind it with `-command`.
public enum TerminalKeys {
    public static let context = "terminalFocus"

    /// Commands that keep their non-Command keys inside a terminal.
    public static let leaveCommands: Set<String> = ["next_tab_mru", "prev_tab_mru", "toggle_terminal"]

    /// True if Fien runs `binding` for a key sequence starting with `first` while a terminal has focus.
    public static func fienHandles(first: KeyStroke, binding: Keybinding) -> Bool {
        first.command || namesTerminal(binding.when) || leaveCommands.contains(binding.command)
    }

    /// True if `first` may start a chord in a terminal (the chord's bindings are checked when it ends).
    public static func mayStartChord(_ first: KeyStroke) -> Bool { first.command }

    static func namesTerminal(_ when: String?) -> Bool {
        guard let when else { return false }
        return WhenExpression.tokenize(when).contains(.ident(context))
    }
}
