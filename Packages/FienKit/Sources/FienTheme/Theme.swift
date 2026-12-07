import Foundation

/// Resolved style for a syntax token. `nil` colors mean "use the editor default".
public struct TokenStyle: Sendable, Hashable {
    public var foreground: ThemeColor?
    public var background: ThemeColor?
    public var bold: Bool
    public var italic: Bool
    public var underline: Bool
    public var strikethrough: Bool

    public init(
        foreground: ThemeColor? = nil, background: ThemeColor? = nil,
        bold: Bool = false, italic: Bool = false, underline: Bool = false, strikethrough: Bool = false
    ) {
        self.foreground = foreground
        self.background = background
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strikethrough = strikethrough
    }
}

/// One TextMate-style scope rule from a theme (`tokenColors` entry / tmTheme `settings` item).
public struct ThemeRule: Sendable, Hashable {
    /// Scope selectors, split on top-level commas and trimmed. Each keeps its descendant elements
    /// and exclusions (e.g. `"source.python string - string.quoted.docstring"`).
    public var selectors: [String] { didSet { compiled = selectors.compactMap(ScopeSelector.parse) } }
    /// `selectors`, parsed.
    public private(set) var compiled: [ScopeSelector]
    public var foreground: ThemeColor?
    public var background: ThemeColor?
    /// Raw font style (`"bold italic"`, `""` = explicit reset); `nil` when the rule does not set it.
    public var fontStyle: String?

    public init(selectors: [String], foreground: ThemeColor? = nil, background: ThemeColor? = nil, fontStyle: String? = nil) {
        self.selectors = selectors
        self.compiled = selectors.compactMap(ScopeSelector.parse)
        self.foreground = foreground
        self.background = background
        self.fontStyle = fontStyle
    }

    /// Parses a raw TextMate scope string such as `"source.js meta.tag, -comment, string.quoted"`.
    public init(scope: String, foreground: ThemeColor? = nil, background: ThemeColor? = nil, fontStyle: String? = nil) {
        self.init(selectors: ScopeMatcher.parseSelectorList(scope), foreground: foreground, background: background, fontStyle: fontStyle)
    }
}

/// Editor UI color slots. Used by the loaders and for fallback derivation.
public enum ThemeColorKey: String, CaseIterable, Sendable {
    case background, foreground, selection, inactiveSelection, caret, lineHighlight
    case gutterBackground, gutterForeground, gutterActiveForeground
    case indentGuide, activeIndentGuide, whitespace
    case findMatch, findMatchActive, findMatchBorder
    case bracketMatch, wordHighlight, ruler, foldPlaceholder
    case diagnosticError, diagnosticWarning, diagnosticInfo, diagnosticHint
    case gitAdded, gitModified, gitDeleted, accent
}

/// Interface ("workbench") colors a theme may define for the window around the editor. Unlike
/// `ThemeColorKey` these have no derived fallback: a missing one means "derive it in the UI".
public enum WorkbenchColor: String, CaseIterable, Sendable {
    case sidebarBackground, sidebarForeground, sidebarBorder
    case tabBarBackground, activeTabBackground, activeTabForeground, inactiveTabBackground, inactiveTabForeground, tabBorder
    case statusBarBackground, statusBarForeground, statusBarBorder
    case panelBackground, panelBorder
    case listActiveSelectionBackground, listActiveSelectionForeground, listInactiveSelectionBackground, listHoverBackground
    case widgetBackground, inputBackground, inputBorder, border, descriptionForeground, badgeBackground, badgeForeground

    /// VS Code color ids, most specific first.
    public var vscodeKeys: [String] {
        switch self {
        case .sidebarBackground: ["sideBar.background"]
        case .sidebarForeground: ["sideBar.foreground", "foreground"]
        case .sidebarBorder: ["sideBar.border", "panel.border"]
        case .tabBarBackground: ["editorGroupHeader.tabsBackground", "tab.inactiveBackground"]
        case .activeTabBackground: ["tab.activeBackground"]
        case .activeTabForeground: ["tab.activeForeground"]
        case .inactiveTabBackground: ["tab.inactiveBackground"]
        case .inactiveTabForeground: ["tab.inactiveForeground"]
        case .tabBorder: ["editorGroupHeader.tabsBorder", "tab.border"]
        case .statusBarBackground: ["statusBar.background"]
        case .statusBarForeground: ["statusBar.foreground"]
        case .statusBarBorder: ["statusBar.border"]
        case .panelBackground: ["panel.background"]
        case .panelBorder: ["panel.border"]
        case .listActiveSelectionBackground: ["list.activeSelectionBackground"]
        case .listActiveSelectionForeground: ["list.activeSelectionForeground"]
        case .listInactiveSelectionBackground: ["list.inactiveSelectionBackground"]
        case .listHoverBackground: ["list.hoverBackground"]
        case .widgetBackground: ["quickInput.background", "editorWidget.background"]
        case .inputBackground: ["input.background"]
        case .inputBorder: ["input.border"]
        case .border: ["panel.border", "sideBar.border", "editorGroup.border"]
        case .descriptionForeground: ["descriptionForeground"]
        case .badgeBackground: ["badge.background"]
        case .badgeForeground: ["badge.foreground"]
        }
    }
}

/// Why a theme can't be loaded. The text is the reason part of an error message
/// (`Can't import x.json: <reason>.`): lowercase start, no trailing period.
public enum ThemeError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    case invalidFormat(String)
    case unsupportedFileType(String)

    public var description: String {
        switch self {
        case .invalidFormat(let m): m
        case .unsupportedFileType(let ext): "unsupported file type .\(ext) (use .vsix, .json, .tmTheme or .sublime-color-scheme)"
        }
    }
    public var errorDescription: String? { description }
}

/// A fully resolved editor theme. Cheap to copy: token-style lookups are memoized in a shared,
/// lock-protected cache box.
public struct Theme: Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let isDark: Bool

    public let background: ThemeColor
    public let foreground: ThemeColor
    public let selection: ThemeColor
    public let inactiveSelection: ThemeColor
    public let caret: ThemeColor
    public let lineHighlight: ThemeColor
    public let gutterBackground: ThemeColor
    public let gutterForeground: ThemeColor
    public let gutterActiveForeground: ThemeColor
    public let indentGuide: ThemeColor
    public let activeIndentGuide: ThemeColor
    public let whitespace: ThemeColor
    public let findMatch: ThemeColor
    /// The current (active) find match.
    public let findMatchActive: ThemeColor
    public let findMatchBorder: ThemeColor
    public let bracketMatch: ThemeColor
    public let wordHighlight: ThemeColor
    public let ruler: ThemeColor
    public let foldPlaceholder: ThemeColor
    public let diagnosticError: ThemeColor
    public let diagnosticWarning: ThemeColor
    public let diagnosticInfo: ThemeColor
    public let diagnosticHint: ThemeColor
    public let gitAdded: ThemeColor
    public let gitModified: ThemeColor
    public let gitDeleted: ThemeColor
    public let accent: ThemeColor

    /// Token rules in theme order (later rules win specificity ties).
    public let rules: [ThemeRule]

    /// Interface colors the theme defines (only those it defines).
    public let workbench: [WorkbenchColor: ThemeColor]

    private let cache: StyleCache

    /// Builds a theme from a (possibly partial) set of UI colors; missing colors are derived from
    /// `background` / `foreground`. If `isDark` is nil it is inferred from background luminance.
    public init(name: String, isDark: Bool? = nil, colors: [ThemeColorKey: ThemeColor], rules: [ThemeRule],
                workbench: [WorkbenchColor: ThemeColor] = [:]) {
        let dark = isDark ?? (colors[.background].map { $0.luminance < 0.4 } ?? true)
        let c = ThemeFallbacks.complete(colors, isDark: dark)
        self.name = name
        self.isDark = dark
        background = c[.background]!
        foreground = c[.foreground]!
        selection = c[.selection]!
        inactiveSelection = c[.inactiveSelection]!
        caret = c[.caret]!
        lineHighlight = c[.lineHighlight]!
        gutterBackground = c[.gutterBackground]!
        gutterForeground = c[.gutterForeground]!
        gutterActiveForeground = c[.gutterActiveForeground]!
        indentGuide = c[.indentGuide]!
        activeIndentGuide = c[.activeIndentGuide]!
        whitespace = c[.whitespace]!
        findMatch = c[.findMatch]!
        findMatchActive = c[.findMatchActive]!
        findMatchBorder = c[.findMatchBorder]!
        bracketMatch = c[.bracketMatch]!
        wordHighlight = c[.wordHighlight]!
        ruler = c[.ruler]!
        foldPlaceholder = c[.foldPlaceholder]!
        diagnosticError = c[.diagnosticError]!
        diagnosticWarning = c[.diagnosticWarning]!
        diagnosticInfo = c[.diagnosticInfo]!
        diagnosticHint = c[.diagnosticHint]!
        gitAdded = c[.gitAdded]!
        gitModified = c[.gitModified]!
        gitDeleted = c[.gitDeleted]!
        accent = c[.accent]!
        self.rules = rules
        self.workbench = workbench
        self.cache = StyleCache()
    }

    /// The same theme under another name and, optionally, a forced light/dark kind. Used for themes
    /// installed from a package, which are known by the label the package gives them.
    public func renamed(_ newName: String, isDark dark: Bool? = nil) -> Theme {
        var colors: [ThemeColorKey: ThemeColor] = [:]
        for k in ThemeColorKey.allCases { colors[k] = color(k) }
        return Theme(name: newName, isDark: dark ?? isDark, colors: colors, rules: rules, workbench: workbench)
    }

    /// True when both values come from the same load of the same theme (copies share their style
    /// cache). Lets callers skip a re-render when a lookup hands back the theme already in use.
    public func isSameInstance(as other: Theme) -> Bool { cache === other.cache }

    /// Returns the UI color for a slot.
    public func color(_ key: ThemeColorKey) -> ThemeColor {
        switch key {
        case .background: background
        case .foreground: foreground
        case .selection: selection
        case .inactiveSelection: inactiveSelection
        case .caret: caret
        case .lineHighlight: lineHighlight
        case .gutterBackground: gutterBackground
        case .gutterForeground: gutterForeground
        case .gutterActiveForeground: gutterActiveForeground
        case .indentGuide: indentGuide
        case .activeIndentGuide: activeIndentGuide
        case .whitespace: whitespace
        case .findMatch: findMatch
        case .findMatchActive: findMatchActive
        case .findMatchBorder: findMatchBorder
        case .bracketMatch: bracketMatch
        case .wordHighlight: wordHighlight
        case .ruler: ruler
        case .foldPlaceholder: foldPlaceholder
        case .diagnosticError: diagnosticError
        case .diagnosticWarning: diagnosticWarning
        case .diagnosticInfo: diagnosticInfo
        case .diagnosticHint: diagnosticHint
        case .gitAdded: gitAdded
        case .gitModified: gitModified
        case .gitDeleted: gitDeleted
        case .accent: accent
        }
    }

    /// Style for a tree-sitter highlight capture name (e.g. `"function.method"`), or nil when the
    /// theme has no rule for it (render with `foreground`). Thread-safe and memoized.
    ///
    /// Without a language, selectors that name an ancestor scope (`source.python string`) never
    /// match; pass the language so they apply to it (and only to it).
    public func style(forCapture captureName: String) -> TokenStyle? {
        style(forCapture: captureName, languageScope: nil)
    }

    /// Style for a capture in a language given by its editor language id (`"python"`).
    public func style(forCapture captureName: String, languageID: String?) -> TokenStyle? {
        style(forCapture: captureName, languageScope: languageID.flatMap(ScopeMatcher.languageScope(forLanguageID:)))
    }

    /// Style for a capture under a TextMate root scope (`"source.python"`). Thread-safe and memoized.
    public func style(forCapture captureName: String, languageScope: String?) -> TokenStyle? {
        let key = languageScope.map { $0 + "\u{0}" + captureName } ?? captureName
        if let hit = cache.lookup(key) { return hit.style }
        let style = Theme.resolveCapture(captureName, languageScope: languageScope, rules: rules)
        cache.store(key, style)
        return style
    }

    /// Style for an explicit TextMate scope (e.g. `"entity.name.function"`). Not cached.
    public func style(forScope scope: String) -> TokenStyle? {
        ScopeMatcher.style(forScope: scope, rules: rules)
    }

    /// Style for a scope stack, root first (e.g. `["source.python", "string.quoted.double"]`). Not cached.
    public func style(forScopes stack: [String]) -> TokenStyle? {
        ScopeMatcher.style(forScopes: stack, rules: rules)
    }
}

/// Lock-protected memo table shared by copies of a `Theme`.
final class StyleCache: @unchecked Sendable {
    struct Entry { let style: TokenStyle? }
    private let lock = NSLock()
    private var table: [String: Entry] = [:]

    func lookup(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return table[key]
    }

    func store(_ key: String, _ style: TokenStyle?) {
        lock.lock(); defer { lock.unlock() }
        table[key] = Entry(style: style)
    }
}

enum ThemeFallbacks {
    static func complete(_ input: [ThemeColorKey: ThemeColor], isDark dark: Bool) -> [ThemeColorKey: ThemeColor] {
        var c = input
        let bg = (c[.background] ?? ThemeColor(hex: dark ? "#1E1E1E" : "#FFFFFF")).withAlpha(1)
        let fg = c[.foreground] ?? ThemeColor(hex: dark ? "#D4D4D4" : "#1F1F1F")
        c[.background] = bg
        c[.foreground] = fg
        func mix(_ alpha: Double) -> ThemeColor { fg.withAlpha(alpha).blended(over: bg) }
        func fill(_ k: ThemeColorKey, _ v: @autoclosure () -> ThemeColor) { if c[k] == nil { c[k] = v() } }

        fill(.accent, ThemeColor(hex: dark ? "#6E9EFF" : "#1F6FEB"))
        fill(.selection, c[.accent]!.withAlpha(dark ? 0.32 : 0.22).blended(over: bg))
        fill(.inactiveSelection, c[.selection]!.withAlpha(c[.selection]!.a * 0.55))
        fill(.caret, fg)
        fill(.lineHighlight, mix(dark ? 0.045 : 0.035))
        fill(.gutterBackground, bg)
        fill(.gutterForeground, mix(0.38))
        fill(.gutterActiveForeground, mix(0.85))
        fill(.indentGuide, mix(0.09))
        fill(.activeIndentGuide, mix(0.22))
        fill(.whitespace, mix(0.25))
        fill(.findMatch, ThemeColor(hex: dark ? "#E6C07B40" : "#F5D76E70"))
        fill(.findMatchActive, ThemeColor(hex: dark ? "#E6A85080" : "#F2A93B90"))
        fill(.findMatchBorder, c[.findMatchActive]!.withAlpha(1))
        fill(.bracketMatch, mix(0.16))
        fill(.wordHighlight, mix(0.10))
        fill(.ruler, mix(0.10))
        fill(.foldPlaceholder, mix(0.5))
        fill(.diagnosticError, ThemeColor(hex: dark ? "#F07178" : "#D1242F"))
        fill(.diagnosticWarning, ThemeColor(hex: dark ? "#E5B567" : "#B07B00"))
        fill(.diagnosticInfo, ThemeColor(hex: dark ? "#6CB6FF" : "#0969DA"))
        fill(.diagnosticHint, mix(0.55))
        fill(.gitAdded, ThemeColor(hex: dark ? "#7FBF6A" : "#2DA44E"))
        fill(.gitModified, ThemeColor(hex: dark ? "#6CA7F0" : "#2F81F7"))
        fill(.gitDeleted, ThemeColor(hex: dark ? "#E8676B" : "#CF222E"))
        return c
    }
}
