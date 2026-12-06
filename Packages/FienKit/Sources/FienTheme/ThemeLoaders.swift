import Foundation

extension Theme {
    // MARK: VS Code

    /// VS Code color-theme JSON key(s) for each UI slot, in priority order.
    static let vscodeColorKeys: [(ThemeColorKey, [String])] = [
        (.background, ["editor.background"]),
        (.foreground, ["editor.foreground", "foreground"]),
        (.selection, ["editor.selectionBackground"]),
        (.inactiveSelection, ["editor.inactiveSelectionBackground"]),
        (.caret, ["editorCursor.foreground"]),
        (.lineHighlight, ["editor.lineHighlightBackground"]),
        (.gutterBackground, ["editorGutter.background"]),
        (.gutterForeground, ["editorLineNumber.foreground"]),
        (.gutterActiveForeground, ["editorLineNumber.activeForeground"]),
        (.indentGuide, ["editorIndentGuide.background1", "editorIndentGuide.background"]),
        (.activeIndentGuide, ["editorIndentGuide.activeBackground1", "editorIndentGuide.activeBackground"]),
        (.whitespace, ["editorWhitespace.foreground"]),
        (.findMatch, ["editor.findMatchHighlightBackground"]),
        (.findMatchActive, ["editor.findMatchBackground"]),
        (.findMatchBorder, ["editor.findMatchBorder", "editor.findMatchHighlightBorder"]),
        (.bracketMatch, ["editorBracketMatch.background"]),
        (.wordHighlight, ["editor.wordHighlightBackground", "editor.selectionHighlightBackground"]),
        (.ruler, ["editorRuler.foreground"]),
        (.foldPlaceholder, ["editorGutter.foldingControlForeground", "editorCodeLens.foreground"]),
        (.diagnosticError, ["editorError.foreground", "errorForeground"]),
        (.diagnosticWarning, ["editorWarning.foreground"]),
        (.diagnosticInfo, ["editorInfo.foreground"]),
        (.diagnosticHint, ["editorHint.foreground"]),
        (.gitAdded, ["editorGutter.addedBackground", "gitDecoration.addedResourceForeground", "gitDecoration.untrackedResourceForeground"]),
        (.gitModified, ["editorGutter.modifiedBackground", "gitDecoration.modifiedResourceForeground"]),
        (.gitDeleted, ["editorGutter.deletedBackground", "gitDecoration.deletedResourceForeground"]),
        (.accent, ["focusBorder", "button.background", "activityBarBadge.background", "textLink.foreground"]),
    ]

    /// Loads a VS Code color theme (`*-color-theme.json`). Tolerates comments and trailing commas.
    ///
    /// `include` reads another file by a path relative to this one. It is needed for themes that
    /// extend a base theme (`"include": "./base.json"`) or keep their token colors in a separate
    /// file (`"tokenColors": "./tokens.tmTheme"`). Without it those references are ignored.
    public static func load(vscodeJSON data: Data, fallbackName: String,
                            include: ((String) throws -> Data)? = nil) throws -> Theme {
        let root = try vscodeRoot(data, include: include, depth: 0)
        return try theme(fromVSCode: root, fallbackName: fallbackName)
    }

    static func jsonObject(_ data: Data) throws -> Any {
        guard let text = String(data: data, encoding: .utf8) else { throw ThemeError.invalidFormat("not UTF-8") }
        // Some files start with a byte-order mark.
        let cleaned = ThemeJSONC.strip(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text)
        guard ThemeJSONC.nestingDepth(cleaned) <= ThemeJSONC.maxNesting else {
            throw ThemeError.invalidFormat("JSON is nested too deeply")
        }
        do {
            return try JSONSerialization.jsonObject(with: Data(cleaned.utf8), options: [])
        } catch {
            throw ThemeError.invalidFormat("JSON parse error: \((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)")
        }
    }

    static func isPlistPath(_ path: String) -> Bool {
        ["tmtheme", "plist", "xml"].contains((path as NSString).pathExtension.lowercased())
    }

    /// The `settings` array of a tmTheme. Its entries have the same shape as VS Code `tokenColors`.
    static func tmThemeSettings(_ data: Data) throws -> [Any] {
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let root = object as? [String: Any], let settings = root["settings"] as? [Any] else {
            throw ThemeError.invalidFormat("missing settings array")
        }
        return settings
    }

    /// Reads a VS Code theme and merges everything it includes into one root object.
    static func vscodeRoot(_ data: Data, include: ((String) throws -> Data)?, depth: Int) throws -> [String: Any] {
        guard var root = try jsonObject(data) as? [String: Any] else { throw ThemeError.invalidFormat("top level is not an object") }
        guard let include, depth < 8 else { return root }
        if let path = root["tokenColors"] as? String {
            let d = try include(path)
            if isPlistPath(path) {
                root["tokenColors"] = try tmThemeSettings(d)
            } else {
                let o = try jsonObject(d)
                root["tokenColors"] = (o as? [Any]) ?? ((o as? [String: Any])?["tokenColors"] as? [Any]) ?? []
            }
        }
        if let path = root["include"] as? String {
            let d = try include(path)
            let parent: [String: Any]
            if isPlistPath(path) {
                parent = ["tokenColors": try tmThemeSettings(d)]
            } else {
                let dir = (path as NSString).deletingLastPathComponent
                parent = try vscodeRoot(d, include: { try include(ThemePath.join(dir, $0)) }, depth: depth + 1)
            }
            var colors = parent["colors"] as? [String: Any] ?? [:]
            for (k, v) in root["colors"] as? [String: Any] ?? [:] { colors[k] = v }
            root["colors"] = colors
            root["tokenColors"] = (parent["tokenColors"] as? [Any] ?? []) + (root["tokenColors"] as? [Any] ?? [])
            if root["type"] == nil { root["type"] = parent["type"] }
            root["include"] = nil
        }
        return root
    }

    static func theme(fromVSCode root: [String: Any], fallbackName: String) throws -> Theme {
        let rawColors = root["colors"] as? [String: Any] ?? [:]
        var rules: [ThemeRule] = []
        var globalFG: ThemeColor?
        var globalBG: ThemeColor?
        if let tokenColors = root["tokenColors"] as? [Any] {
            for case let entry as [String: Any] in tokenColors {
                guard let settings = entry["settings"] as? [String: Any] else { continue }
                let fg = (settings["foreground"] as? String).flatMap(ThemeColor.parse)
                let bg = (settings["background"] as? String).flatMap(ThemeColor.parse)
                let font = settings["fontStyle"] as? String
                let selectors: [String]
                switch entry["scope"] {
                case let s as String: selectors = ScopeMatcher.parseSelectorList(s)
                case let a as [Any]: selectors = a.compactMap { $0 as? String }.flatMap(ScopeMatcher.parseSelectorList)
                default: selectors = []
                }
                if selectors.isEmpty {
                    // Global settings entry (no scope).
                    if entry["scope"] == nil {
                        globalFG = globalFG ?? fg
                        globalBG = globalBG ?? bg
                    }
                    continue
                }
                if fg == nil && bg == nil && font == nil { continue }
                rules.append(ThemeRule(selectors: selectors, foreground: fg, background: bg, fontStyle: font))
            }
        }

        var colors: [ThemeColorKey: ThemeColor] = [:]
        for (key, names) in vscodeColorKeys {
            for n in names {
                if let s = rawColors[n] as? String, let c = ThemeColor.parse(s) { colors[key] = c; break }
            }
        }
        if colors[.background] == nil { colors[.background] = globalBG }
        if colors[.foreground] == nil { colors[.foreground] = globalFG }
        // Transparent colors are useless as solid backgrounds.
        if let bg = colors[.background], bg.a < 1 {
            colors[.background] = bg.blended(over: ThemeColor(hex: bg.luminance < 0.4 ? "#000000" : "#FFFFFF"))
        }

        let isDark: Bool? = switch (root["type"] as? String)?.lowercased() {
        case "dark", "hc", "hcdark", "hc-black", "vs-dark": true
        case "light", "hclight", "hc-light", "vs": false
        default: nil
        }
        let name = (root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        guard colors[.background] != nil || colors[.foreground] != nil || !rules.isEmpty else {
            throw ThemeError.invalidFormat("no colors or tokenColors found")
        }
        var workbench: [WorkbenchColor: ThemeColor] = [:]
        for w in WorkbenchColor.allCases {
            for n in w.vscodeKeys {
                if let s = rawColors[n] as? String, let c = ThemeColor.parse(s) { workbench[w] = c; break }
            }
        }
        return Theme(name: name, isDark: isDark, colors: colors, rules: rules, workbench: workbench)
    }

    // MARK: TextMate / Sublime

    static let tmThemeGlobalKeys: [(ThemeColorKey, [String])] = [
        (.background, ["background"]),
        (.foreground, ["foreground"]),
        (.caret, ["caret"]),
        (.selection, ["selection"]),
        (.inactiveSelection, ["inactiveSelection"]),
        (.lineHighlight, ["lineHighlight"]),
        (.whitespace, ["invisibles"]),
        (.gutterBackground, ["gutter"]),
        (.gutterForeground, ["gutterForeground"]),
        (.gutterActiveForeground, ["gutterForegroundHighlight"]),
        (.indentGuide, ["guide"]),
        (.activeIndentGuide, ["activeGuide", "stackGuide"]),
        (.findMatch, ["findHighlight"]),
        (.findMatchActive, ["findHighlightActive", "findHighlight"]),
        (.findMatchBorder, ["findHighlightBorder"]),
        (.bracketMatch, ["bracketContentsBackground", "bracketsBackground"]),
        (.wordHighlight, ["highlight", "selectionBorder"]),
        (.ruler, ["rulers"]),
        (.accent, ["accent"]),
        (.gitAdded, ["lineDiffAdded"]),
        (.gitModified, ["lineDiffModified"]),
        (.gitDeleted, ["lineDiffDeleted"]),
    ]

    /// Loads a TextMate / Sublime `.tmTheme` (XML property list).
    public static func load(tmTheme data: Data, fallbackName: String) throws -> Theme {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw ThemeError.invalidFormat("property list parse error: \(error.localizedDescription)")
        }
        guard let root = object as? [String: Any], let settings = root["settings"] as? [Any] else {
            throw ThemeError.invalidFormat("missing settings array")
        }
        var colors: [ThemeColorKey: ThemeColor] = [:]
        var rules: [ThemeRule] = []
        var sawGlobal = false
        for case let item as [String: Any] in settings {
            guard let s = item["settings"] as? [String: Any] else { continue }
            let scope = item["scope"] as? String
            if scope == nil || scope!.trimmingCharacters(in: .whitespaces).isEmpty {
                guard !sawGlobal else { continue }
                sawGlobal = true
                for (key, names) in tmThemeGlobalKeys {
                    for n in names {
                        if let v = s[n] as? String, let c = ThemeColor.parse(v) { colors[key] = c; break }
                    }
                }
                continue
            }
            let fg = (s["foreground"] as? String).flatMap(ThemeColor.parse)
            let bg = (s["background"] as? String).flatMap(ThemeColor.parse)
            let font = s["fontStyle"] as? String
            let selectors = ScopeMatcher.parseSelectorList(scope!)
            guard !selectors.isEmpty, fg != nil || bg != nil || font != nil else { continue }
            rules.append(ThemeRule(selectors: selectors, foreground: fg, background: bg, fontStyle: font))
        }
        guard sawGlobal || !rules.isEmpty else { throw ThemeError.invalidFormat("no settings found") }
        if let bg = colors[.background], bg.a < 1 {
            colors[.background] = bg.blended(over: ThemeColor(hex: bg.luminance < 0.4 ? "#000000" : "#FFFFFF"))
        }
        let name = (root["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        return Theme(name: name, isDark: nil, colors: colors, rules: rules)
    }

    /// Loads a theme file by extension: `.json` / `.jsonc` (VS Code), `.tmTheme` (TextMate) or `.sublime-color-scheme`.
    public static func load(contentsOf url: URL) throws -> Theme {
        let data = try Data(contentsOf: url)
        let base = url.deletingPathExtension().lastPathComponent
        switch url.pathExtension.lowercased() {
        case "json", "jsonc":
            let dir = url.deletingLastPathComponent()
            return try load(vscodeJSON: data, fallbackName: base, include: { try Data(contentsOf: dir.appendingPathComponent(ThemePath.join("", $0))) })
        case "tmtheme", "plist", "xml": return try load(tmTheme: data, fallbackName: base)
        case "sublime-color-scheme": return try load(sublimeColorScheme: data, fallbackName: base)
        default: throw ThemeError.unsupportedFileType(url.pathExtension)
        }
    }
}

/// Minimal JSONC cleaner (comments + trailing commas), kept private to FienTheme so the module has
/// no dependency on FienSettings. Replaces removed characters with spaces to keep offsets stable.
enum ThemeJSONC {
    /// Deepest `[`/`{` nesting accepted from a theme file (real themes use a handful of levels).
    static let maxNesting = 256

    /// Maximum array/object nesting outside strings.
    static func nestingDepth(_ s: String) -> Int {
        var depth = 0, deepest = 0, inString = false, escaped = false
        for c in s.utf8 {
            if inString {
                if escaped { escaped = false } else if c == UInt8(ascii: "\\") { escaped = true } else if c == UInt8(ascii: "\"") { inString = false }
                continue
            }
            switch c {
            case UInt8(ascii: "\""): inString = true
            case UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1; deepest = max(deepest, depth)
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            default: break
            }
        }
        return deepest
    }

    static func strip(_ s: String) -> String {
        var out = Array(s.utf8)
        let n = out.count
        var i = 0
        var lastSignificant = -1 // index of last non-whitespace, non-comment byte emitted
        while i < n {
            let c = out[i]
            if c == UInt8(ascii: "\"") {
                i += 1
                while i < n, out[i] != UInt8(ascii: "\"") {
                    if out[i] == UInt8(ascii: "\\") { i += 1 }
                    i += 1
                }
                lastSignificant = min(i, n - 1)
                i += 1
            } else if c == UInt8(ascii: "/"), i + 1 < n, out[i + 1] == UInt8(ascii: "/") {
                while i < n, out[i] != UInt8(ascii: "\n") { out[i] = UInt8(ascii: " "); i += 1 }
            } else if c == UInt8(ascii: "/"), i + 1 < n, out[i + 1] == UInt8(ascii: "*") {
                out[i] = UInt8(ascii: " "); out[i + 1] = UInt8(ascii: " "); i += 2
                while i < n, !(out[i] == UInt8(ascii: "*") && i + 1 < n && out[i + 1] == UInt8(ascii: "/")) {
                    if out[i] != UInt8(ascii: "\n") { out[i] = UInt8(ascii: " ") }
                    i += 1
                }
                if i < n { out[i] = UInt8(ascii: " "); if i + 1 < n { out[i + 1] = UInt8(ascii: " ") }; i += 2 }
            } else if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") {
                if lastSignificant >= 0, out[lastSignificant] == UInt8(ascii: ",") { out[lastSignificant] = UInt8(ascii: " ") }
                lastSignificant = i; i += 1
            } else {
                if !(c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) { lastSignificant = i }
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Relative path handling for files inside a theme package.
enum ThemePath {
    /// Joins `path` onto directory `dir`, resolving `.` and `..`. Never climbs above the root.
    static func join(_ dir: String, _ path: String) -> String {
        var parts = path.hasPrefix("/") ? [] : dir.split(separator: "/").map(String.init)
        for c in path.split(separator: "/") {
            if c == "." || c.isEmpty { continue }
            if c == ".." { if !parts.isEmpty { parts.removeLast() } } else { parts.append(String(c)) }
        }
        return parts.joined(separator: "/")
    }
}
