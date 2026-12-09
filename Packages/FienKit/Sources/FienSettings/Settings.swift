import Foundation

public enum WordWrap: String, Codable, Sendable, CaseIterable { case off, on }
public enum RenderWhitespace: String, Codable, Sendable, CaseIterable { case none, selection, all }
/// Where editor tabs are shown relative to the editor. Left/right lists them vertically.
public enum TabPlacement: String, Codable, Sendable, CaseIterable {
    case left, right, top, bottom
    public var isVertical: Bool { self == .left || self == .right }
}
/// What to fold when a file opens. JSON: `"none"`, one of `"imports"`, `"comments"`, `"level_1"`,
/// `"level_2"`, `"level_3"`, `"all"`, or a list of them (`["imports", "comments"]`).
public struct FoldOnOpen: Sendable, Hashable {
    public static let knownModes = ["imports", "comments", "level_1", "level_2", "level_3", "all"]
    /// The modes, in the order given; unknown names are dropped.
    public var modes: [String]

    public init(_ modes: [String] = []) {
        self.modes = modes.filter { Self.knownModes.contains($0) }
    }

    public static let none = FoldOnOpen()
    public var isNone: Bool { modes.isEmpty }
    public var imports: Bool { modes.contains("imports") }
    public var comments: Bool { modes.contains("comments") }
    /// Indentation depth to fold: 1–3, 0 for everything, nil for none (the deepest wins over `all`).
    public var level: Int? {
        let levels = modes.compactMap { m -> Int? in m == "all" ? 0 : (m.hasPrefix("level_") ? Int(m.dropFirst(6)) : nil) }
        return levels.filter { $0 > 0 }.max() ?? levels.first
    }
}

/// How a diff tab lays out its two sides: two columns, or one column with removed lines above added ones.
public enum DiffLayoutMode: String, Codable, Sendable, CaseIterable { case sideBySide = "side_by_side", unified }

/// Which side of the window the file sidebar sits on.
public enum SidebarPosition: String, Codable, Sendable, CaseIterable { case left, right }

public struct LSPServerOverride: Codable, Sendable, Hashable {
    public var path: String?
    public var args: [String]?
    public var enabled: Bool?

    public init(path: String? = nil, args: [String]? = nil, enabled: Bool? = nil) {
        self.path = path
        self.args = args
        self.enabled = enabled
    }
}

/// Typed editor settings. JSON keys are snake_case (`font_size`, `word_wrap`, …).
///
/// Decoding is lenient: every key is optional (missing → default), values of the wrong type are
/// ignored (default kept), unknown keys are preserved in `unknownKeys`, and per-language blocks
/// (`"[markdown]": { … }`) are kept in `languageOverrides`. Encoding writes all of them back.
public struct Settings: Sendable, Hashable {
    // Font
    public var fontFamily: String = ""          // "" = system monospaced (SF Mono)
    public var fontSize: Double = 13
    public var lineHeight: Double = 1.45        // multiplier of font size
    public var fontLigatures: Bool = true
    // Interface font (sidebar, tabs, palette, status, find bar)
    public var uiFontFamily: String = ""        // "" = system font (SF Pro)
    public var uiFontSize: Double = 13
    // Indentation & wrapping
    public var tabSize: Int = 4
    public var insertSpaces: Bool = true
    public var detectIndentation: Bool = true
    public var wordWrap: WordWrap = .off
    public var rulers: [Int] = []
    // Display
    public var showLineNumbers: Bool = true
    public var highlightCurrentLine: Bool = true
    public var renderWhitespace: RenderWhitespace = .selection
    public var showIndentGuides: Bool = true
    public var cursorBlink: Bool = true
    public var scrollPastEnd: Bool = true
    // Editing
    public var autoCloseBrackets: Bool = true
    public var autoIndent: Bool = true
    public var trimTrailingWhitespaceOnSave: Bool = false
    public var ensureNewlineAtEOF: Bool = true
    // Folding
    public var foldOnOpen: FoldOnOpen = .none
    // Layout
    public var tabPlacement: TabPlacement = .top
    public var sidebarPosition: SidebarPosition = .left
    public var sidebarRowHeight: Double = 24     // points per file row in the sidebar
    // Themes
    public var themeLight: String = "GitHub Light Default"
    public var themeDark: String = "GitHub Dark Default"
    // Session
    public var hotExit: Bool = true
    public var restoreSession: Bool = true
    // Files & search
    public var fileExcludePatterns: [String] = [".git", ".DS_Store", ".svn", ".hg"]
    public var searchExcludePatterns: [String] = ["node_modules", ".build", "build", "dist", "DerivedData"]
    public var respectGitignore: Bool = true
    /// Glob pattern → language id or name, e.g. "*.html": "django-html", "templates/**/*.txt": "jinja".
    public var fileAssociations: FileAssociations = FileAssociations()
    // Prose
    public var spellCheck: Bool = true
    /// Render Markdown inline while editing (headings, emphasis, links, images, tables...);
    /// the raw syntax shows on the lines with a caret or selection.
    public var markdownLivePreview: Bool = true
    // Terminal
    public var terminalShell: String = ""       // "" = $SHELL
    public var terminalFontSize: Double = 0       // 0 = the editor's font_size
    public var terminalFontFamily: String = ""  // "" = the editor's font_family
    /// The font family terminals draw in: `terminal_font_family`, else the editor's `font_family`.
    public var effectiveTerminalFontFamily: String { terminalFontFamily.isEmpty ? fontFamily : terminalFontFamily }
    /// The terminal's font size: `terminalFontSize`, or the editor's when that is 0.
    public var effectiveTerminalFontSize: Double { terminalFontSize > 0 ? terminalFontSize : fontSize }
    // Limits
    public var largeFileThresholdMB: Double = 50
    public var syntaxMaxFileMB: Double = 20
    public var lspMaxFileMB: Double = 10
    // Language servers
    public var lsp: [String: LSPServerOverride] = [:]
    // Misc
    public var gitGutter: Bool = true
    public var diffLayout: DiffLayoutMode = .sideBySide
    public var completionAutoTrigger: Bool = true
    public var wordCompletion: Bool = true

    /// Keys not recognized by this version (preserved on write).
    public var unknownKeys: [String: JSONValue] = [:]
    /// Raw per-language overrides keyed by language id (from `"[id]"` / `"[id1, id2]"` blocks).
    public var languageOverrides: [String: [String: JSONValue]] = [:]

    public init() {}

    /// Builds settings from a decoded JSON object.
    ///
    /// Language blocks are merged deterministically: multi-language blocks (`"[a, b]"`) first,
    /// then single-language blocks (`"[a]"`), so a single-language block always wins over a
    /// shared one. Among blocks of the same kind the later one in the file wins (`keyOrder`, the
    /// file's top-level keys in document order); keys missing from `keyOrder` sort by name first.
    public init(json: [String: JSONValue], keyOrder: [String] = []) {
        self.init()
        var blocks: [(key: String, ids: [String], block: [String: JSONValue])] = []
        for (key, value) in json {
            if key.hasPrefix("["), key.hasSuffix("]") {
                guard case .object(let block) = value else { unknownKeys[key] = value; continue }
                blocks.append((key, Self.languageIDs(inOverrideKey: key), block))
            } else if let field = Self.fieldsByKey[key] {
                _ = field.set(&self, value)   // wrong-typed values are ignored
            } else {
                unknownKeys[key] = value
            }
        }
        var position: [String: Int] = [:]
        for (i, k) in keyOrder.enumerated() { position[k] = i }   // the last occurrence counts
        blocks.sort { a, b in
            let aMulti = a.ids.count > 1, bMulti = b.ids.count > 1
            if aMulti != bMulti { return aMulti }
            let pa = position[a.key] ?? -1, pb = position[b.key] ?? -1
            if pa != pb { return pa < pb }
            return a.key < b.key
        }
        for b in blocks {
            for id in b.ids {
                languageOverrides[id, default: [:]].merge(b.block) { _, new in new }
            }
        }
    }

    /// Typed values (all known keys) plus unknown keys and language blocks.
    public func toJSON() -> [String: JSONValue] {
        var d = unknownKeys
        for f in Self.fields { d[f.key] = f.get(self) }
        for (id, block) in languageOverrides { d["[\(id)]"] = .object(block) }
        return d
    }

    /// Returns a copy with the known keys in `dict` applied (others ignored).
    public func applying(_ dict: [String: JSONValue]) -> Settings {
        var s = self
        for (k, v) in dict { if let f = Self.fieldsByKey[k] { _ = f.set(&s, v) } }
        return s
    }

    /// Effective settings for a language. Layering (lowest → highest):
    /// built-in defaults → user global → built-in language defaults → user `"[lang]"` block.
    /// (Same precedence as VS Code: language-specific defaults beat global user values.)
    public func resolved(forLanguage id: String) -> Settings {
        let lang = id.lowercased()
        var s = self
        if let builtIn = Self.builtInLanguageDefaults[lang] { s = s.applying(builtIn) }
        if let user = languageOverrides[lang] { s = s.applying(user) }
        return s
    }

    /// Built-in per-language defaults (snake_case keys).
    public static let builtInLanguageDefaults: [String: [String: JSONValue]] = {
        let twoSpaces: [String: JSONValue] = ["tab_size": .number(2)]
        var d: [String: [String: JSONValue]] = [
            "plaintext": ["word_wrap": .string("on")],
            "go": ["insert_spaces": .bool(false), "tab_size": .number(4)],
            "makefile": ["insert_spaces": .bool(false)],
        ]
        for id in ["yaml", "json", "jsonc", "javascript", "typescript", "javascriptreact", "typescriptreact", "tsx", "ruby", "html", "css"] {
            d[id] = twoSpaces
        }
        return d
    }()

    static func languageIDs(inOverrideKey key: String) -> [String] {
        key.dropFirst().dropLast()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    // MARK: Key table

    struct Field: @unchecked Sendable {
        let key: String
        let keyPath: PartialKeyPath<Settings>
        let get: @Sendable (Settings) -> JSONValue
        let set: @Sendable (inout Settings, JSONValue) -> Bool
    }

    private static func field<V: SettingValue>(_ key: String, _ kp: WritableKeyPath<Settings, V>) -> Field {
        nonisolated(unsafe) let kp = kp
        return Field(
            key: key,
            keyPath: kp,
            get: { $0[keyPath: kp].jsonValue },
            set: { s, v in
                guard let value = V(jsonValue: v) else { return false }
                s[keyPath: kp] = value
                return true
            }
        )
    }

    /// Every known key, in documentation order.
    static let fields: [Field] = [
        field("font_family", \.fontFamily),
        field("font_size", \.fontSize),
        field("line_height", \.lineHeight),
        field("font_ligatures", \.fontLigatures),
        field("ui_font_family", \.uiFontFamily),
        field("ui_font_size", \.uiFontSize),
        field("tab_size", \.tabSize),
        field("insert_spaces", \.insertSpaces),
        field("detect_indentation", \.detectIndentation),
        field("word_wrap", \.wordWrap),
        field("rulers", \.rulers),
        field("show_line_numbers", \.showLineNumbers),
        field("highlight_current_line", \.highlightCurrentLine),
        field("render_whitespace", \.renderWhitespace),
        field("show_indent_guides", \.showIndentGuides),
        field("cursor_blink", \.cursorBlink),
        field("scroll_past_end", \.scrollPastEnd),
        field("auto_close_brackets", \.autoCloseBrackets),
        field("auto_indent", \.autoIndent),
        field("trim_trailing_whitespace_on_save", \.trimTrailingWhitespaceOnSave),
        field("ensure_newline_at_eof", \.ensureNewlineAtEOF),
        field("fold_on_open", \.foldOnOpen),
        field("tab_placement", \.tabPlacement),
        field("sidebar_position", \.sidebarPosition),
        field("sidebar_row_height", \.sidebarRowHeight),
        field("theme_light", \.themeLight),
        field("theme_dark", \.themeDark),
        field("hot_exit", \.hotExit),
        field("restore_session", \.restoreSession),
        field("file_exclude_patterns", \.fileExcludePatterns),
        field("search_exclude_patterns", \.searchExcludePatterns),
        field("respect_gitignore", \.respectGitignore),
        field("file_associations", \.fileAssociations),
        field("spell_check", \.spellCheck),
        field("markdown_live_preview", \.markdownLivePreview),
        field("terminal_shell", \.terminalShell),
        field("terminal_font_size", \.terminalFontSize),
        field("terminal_font_family", \.terminalFontFamily),
        field("large_file_threshold_mb", \.largeFileThresholdMB),
        field("syntax_max_file_mb", \.syntaxMaxFileMB),
        field("lsp_max_file_mb", \.lspMaxFileMB),
        field("lsp", \.lsp),
        field("git_gutter", \.gitGutter),
        field("diff_layout", \.diffLayout),
        field("completion_auto_trigger", \.completionAutoTrigger),
        field("word_completion", \.wordCompletion),
    ]

    static let fieldsByKey: [String: Field] = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0) })

    /// All known snake_case keys.
    public static var knownKeys: [String] { fields.map(\.key) }

    /// The snake_case JSON key for a settings key path, if it is a persisted setting.
    public static func jsonKey(for keyPath: PartialKeyPath<Settings>) -> String? {
        fields.first { $0.keyPath == keyPath }?.key
    }

    /// JSON value of the setting at `key` (snake_case), if known.
    public func jsonValue(forKey key: String) -> JSONValue? {
        Self.fieldsByKey[key]?.get(self)
    }
}

extension Settings: Codable {
    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        guard case .object(let dict) = value else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Settings must be a JSON object"))
        }
        self.init(json: dict)
    }

    public func encode(to encoder: Encoder) throws {
        try JSONValue.object(toJSON()).encode(to: encoder)
    }

    /// Parses a JSONC settings file.
    public static func parse(_ data: Data) throws -> Settings {
        let value = try JSONC.parseValue(data)
        guard case .object(let dict) = value else { throw JSONCError("Settings file must contain a JSON object") }
        let order = String(data: data, encoding: .utf8).flatMap { JSONCEditor.scan($0) }?.members.map(\.key) ?? []
        return Settings(json: dict, keyOrder: order)
    }
}

// MARK: - Value conversion

protocol SettingValue: SendableMetatype {
    init?(jsonValue: JSONValue)
    var jsonValue: JSONValue { get }
}

extension Bool: SettingValue {
    init?(jsonValue v: JSONValue) { guard let b = v.boolValue else { return nil }; self = b }
    var jsonValue: JSONValue { .bool(self) }
}

extension Int: SettingValue {
    init?(jsonValue v: JSONValue) { guard let i = v.intValue else { return nil }; self = i }
    var jsonValue: JSONValue { .number(Double(self)) }
}

extension Double: SettingValue {
    init?(jsonValue v: JSONValue) { guard let d = v.doubleValue else { return nil }; self = d }
    var jsonValue: JSONValue { .number(self) }
}

extension String: SettingValue {
    init?(jsonValue v: JSONValue) { guard let s = v.stringValue else { return nil }; self = s }
    var jsonValue: JSONValue { .string(self) }
}

extension Array: SettingValue where Element: SettingValue {
    init?(jsonValue v: JSONValue) {
        guard let a = v.arrayValue else { return nil }
        var out: [Element] = []
        for item in a { guard let e = Element(jsonValue: item) else { return nil }; out.append(e) }
        self = out
    }
    var jsonValue: JSONValue { .array(map(\.jsonValue)) }
}

extension WordWrap: SettingValue {
    init?(jsonValue v: JSONValue) {
        if let b = v.boolValue { self = b ? .on : .off; return }
        guard let s = v.stringValue, let w = WordWrap(rawValue: s.lowercased()) else { return nil }
        self = w
    }
    var jsonValue: JSONValue { .string(rawValue) }
}

extension RenderWhitespace: SettingValue {
    init?(jsonValue v: JSONValue) {
        if let b = v.boolValue { self = b ? .all : .none; return }
        guard let s = v.stringValue, let w = RenderWhitespace(rawValue: s.lowercased()) else { return nil }
        self = w
    }
    var jsonValue: JSONValue { .string(rawValue) }
}

/// The `file_associations` setting: glob pattern → language id or name.
public struct FileAssociations: Sendable, Hashable {
    public var patterns: [String: String]
    public init(_ patterns: [String: String] = [:]) { self.patterns = patterns }
}

extension FileAssociations: SettingValue {
    init?(jsonValue v: JSONValue) {
        guard let o = v.objectValue else { return nil }
        self.init(o.compactMapValues(\.stringValue))
    }
    var jsonValue: JSONValue { .object(patterns.mapValues { .string($0) }) }
}

extension Dictionary: SettingValue where Key == String, Value == LSPServerOverride {
    init?(jsonValue v: JSONValue) {
        guard let o = v.objectValue else { return nil }
        var out: [String: LSPServerOverride] = [:]
        for (name, entry) in o {
            guard let e = entry.objectValue else { continue }
            out[name] = LSPServerOverride(
                path: e["path"]?.stringValue,
                args: e["args"].flatMap { [String](jsonValue: $0) },
                enabled: e["enabled"]?.boolValue
            )
        }
        self = out
    }
    var jsonValue: JSONValue {
        .object(mapValues { o in
            var d: [String: JSONValue] = [:]
            if let p = o.path { d["path"] = .string(p) }
            if let a = o.args { d["args"] = a.jsonValue }
            if let e = o.enabled { d["enabled"] = .bool(e) }
            return .object(d)
        })
    }
}

extension DiffLayoutMode: SettingValue {
    init?(jsonValue v: JSONValue) {
        guard let s = v.stringValue?.lowercased() else { return nil }
        switch s {
        case "side_by_side", "side-by-side", "sidebyside", "split": self = .sideBySide
        case "unified", "inline": self = .unified
        default: return nil
        }
    }
    var jsonValue: JSONValue { .string(rawValue) }
}

extension TabPlacement: SettingValue {
    init?(jsonValue v: JSONValue) {
        guard let s = v.stringValue, let p = TabPlacement(rawValue: s.lowercased()) else { return nil }
        self = p
    }
    var jsonValue: JSONValue { .string(rawValue) }
}

extension FoldOnOpen: SettingValue {
    init?(jsonValue v: JSONValue) {
        switch v {
        case .string(let s):
            let m = s.trimmingCharacters(in: .whitespaces).lowercased()
            if m == "none" || m.isEmpty { self = .none; return }
            guard Self.knownModes.contains(m) else { return nil }
            self.init([m])
        case .array(let items):
            var modes: [String] = []
            for item in items {
                guard case .string(let s) = item else { return nil }
                let m = s.trimmingCharacters(in: .whitespaces).lowercased()
                if m == "none" { continue }
                guard Self.knownModes.contains(m) else { return nil }
                if !modes.contains(m) { modes.append(m) }
            }
            self.init(modes)
        default:
            return nil
        }
    }

    var jsonValue: JSONValue {
        switch modes.count {
        case 0: .string("none")
        case 1: .string(modes[0])
        default: .array(modes.map { .string($0) })
        }
    }
}

extension SidebarPosition: SettingValue {
    init?(jsonValue v: JSONValue) {
        guard let s = v.stringValue, let p = SidebarPosition(rawValue: s.lowercased()) else { return nil }
        self = p
    }
    var jsonValue: JSONValue { .string(rawValue) }
}
