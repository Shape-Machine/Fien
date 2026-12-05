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
    public static func load(vscodeJSON data: Data, fallbackName: String) throws -> Theme {
        guard let text = String(data: data, encoding: .utf8) else { throw ThemeError.invalidFormat("not UTF-8") }
        let cleaned = ThemeJSONC.strip(text)
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: Data(cleaned.utf8), options: [])
        } catch {
            throw ThemeError.invalidFormat("JSON parse error: \((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)")
        }
        guard let root = object as? [String: Any] else { throw ThemeError.invalidFormat("top level is not an object") }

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
        return Theme(name: name, isDark: isDark, colors: colors, rules: rules)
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

    /// Loads a theme file by extension (`.json` / `.jsonc` → VS Code, `.tmTheme` → TextMate).
    public static func load(contentsOf url: URL) throws -> Theme {
        let data = try Data(contentsOf: url)
        let base = url.deletingPathExtension().lastPathComponent
        switch url.pathExtension.lowercased() {
        case "json", "jsonc": return try load(vscodeJSON: data, fallbackName: base)
        case "tmtheme", "plist", "xml": return try load(tmTheme: data, fallbackName: base)
        default: throw ThemeError.unsupportedFileType(url.pathExtension)
        }
    }
}

/// Minimal JSONC cleaner (comments + trailing commas), kept private to FienTheme so the module has
/// no dependency on FienSettings. Replaces removed characters with spaces to keep offsets stable.
enum ThemeJSONC {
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
