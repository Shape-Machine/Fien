import Foundation
import FienBuffer

/// What to fold when a file opens (the `fold_on_open` setting, resolved per language).
public struct AutoFold: Sendable, Hashable {
    /// Fold the import block (`import`, `use`, `#include`, …) near the top of the file.
    public var imports = false
    /// Fold the header comment (license, file docs) and long comment blocks elsewhere.
    public var comments = false
    /// Fold every region at this indentation depth (1 = top level). `0` folds everything.
    public var level: Int?

    public init(imports: Bool = false, comments: Bool = false, level: Int? = nil) {
        self.imports = imports
        self.comments = comments
        self.level = level
    }

    public var isEmpty: Bool { !imports && !comments && level == nil }

    /// Comment runs of at least this many lines are folded (the header comment needs only 2).
    public static let longCommentLines = 4
    /// Files with more lines than this are never folded automatically.
    public static let maxLines = 200_000
    /// How far from the top the import block may start.
    static let importSearchLines = 300
}

extension Language {
    /// Line prefixes (after indentation) that start an import in this language.
    public var importPrefixes: [String] {
        switch id {
        case "swift": ["import ", "@testable import ", "@_exported import ", "@preconcurrency import "]
        case "python": ["import ", "from "]
        case "javascript", "javascriptreact", "typescript", "typescriptreact": ["import ", "import{", "export * from ", "export { default } from "]
        case "go": ["import ", "import("]
        case "rust": ["use ", "pub use ", "pub(crate) use ", "extern crate "]
        case "c", "cpp": ["#include ", "#include<", "#include\"", "#import ", "@import "]
        case "java", "kotlin", "scala", "groovy", "dart": ["import "]
        case "csharp": ["using "]
        case "ruby": ["require ", "require_relative "]
        case "php": ["use ", "require ", "require_once ", "include ", "include_once "]
        case "elixir": ["import ", "alias ", "require ", "use "]
        case "haskell", "elm", "purescript": ["import "]
        default: []
        }
    }
}

extension Editor {
    /// The folds `rule` asks for, without applying them.
    public func autoFolds(_ rule: AutoFold, language: Language) -> [Fold] {
        guard !rule.isEmpty, buffer.lineCount <= AutoFold.maxLines else { return [] }
        var out: [Fold] = []
        if let level = rule.level { out += levelFolds(level: level == 0 ? nil : level) }
        if rule.imports, let f = importBlock(language: language) { out.append(f) }
        if rule.comments { out += commentFolds(language: language) }
        return out
    }

    /// Applies `rule` to a freshly opened document. Lines with carets stay visible.
    public func applyAutoFold(_ rule: AutoFold, language: Language) {
        let folds = autoFolds(rule, language: language)
        guard !folds.isEmpty else { return }
        for f in folds where display.fold(atHeader: f.header) == nil { display.fold(f) }
        revealCaretsQuietly()
        notifyDisplayChanged()
    }

    /// Replaces the folds with `folds` (restoring remembered state). Invalid ranges are skipped.
    public func restoreFolds(_ folds: [Fold]) {
        display.unfoldAll()
        let n = buffer.lineCount
        for f in folds where f.header >= 0 && f.end > f.header && f.end < n { display.fold(f) }
        revealCaretsQuietly()
        notifyDisplayChanged()
    }

    /// Unfolds folds hiding a caret, without notifying (callers notify once).
    private func revealCaretsQuietly() {
        for s in selections.all {
            let l = buffer.line(at: s.head)
            if display.isHidden(l) { display.unfold(containing: l) }
        }
    }

    /// Indentation regions at `level` (1 = top level), or every outermost region when nil.
    public func levelFolds(level: Int?) -> [Fold] {
        let tab = config.tabSize
        var out: [Fold] = []
        var levelWidths: [Int] = []
        var l = 0
        while l < buffer.lineCount {
            if let w = Editor.indentWidth(buffer.lineBytes(l), tabSize: tab) {
                while let last = levelWidths.last, last > w { levelWidths.removeLast() }
                if levelWidths.last != w { levelWidths.append(w) }
                if level == nil || levelWidths.count == level!, let f = foldRange(at: l) {
                    out.append(f)
                    if level == nil { l = f.end + 1; continue }
                }
            }
            l += 1
        }
        return out
    }

    // MARK: Imports

    /// The first block of imports near the top of the file: import lines, their continuation
    /// lines (an open `(`/`{`, or a trailing `\`), and blank or comment lines between them.
    /// Needs at least two lines; the first import line stays visible.
    public func importBlock(language: Language) -> Fold? {
        let prefixes = language.importPrefixes
        guard !prefixes.isEmpty else { return nil }
        let n = buffer.lineCount
        var first: Int?
        var last = -1
        var depth = 0
        var continued = false
        var l = 0
        while l < n {
            let text = trimmedLine(l)
            if depth > 0 || continued {
                // Inside a multi-line import.
                depth = max(0, depth + Self.bracketDelta(text))
                continued = text.hasSuffix("\\")
                last = l
            } else if prefixes.contains(where: { text.hasPrefix($0) }) {
                if first == nil { first = l }
                depth = Self.bracketDelta(text)
                continued = text.hasSuffix("\\")
                last = l
            } else if first != nil {
                // Blank lines and comments may sit between imports; anything else ends the block.
                if !(text.isEmpty || isCommentLine(text, language: language)) { break }
            } else if l >= AutoFold.importSearchLines {
                return nil
            }
            l += 1
        }
        guard let first, last > first else { return nil }
        return Fold(header: first, end: last)
    }

    /// Opening minus closing brackets in an import line, ignoring brackets inside quotes.
    static func bracketDelta(_ s: String) -> Int {
        var d = 0
        var quote: Character?
        for c in s {
            if let q = quote { if c == q { quote = nil }; continue }
            switch c {
            case "\"", "'", "`": quote = c
            case "(", "{", "[": d += 1
            case ")", "}", "]": d -= 1
            default: break
            }
        }
        return d
    }

    // MARK: Comments

    /// The header comment (2+ lines at the top, after a shebang) and every other comment run of
    /// `AutoFold.longCommentLines` or more lines. Each fold keeps its first line visible.
    public func commentFolds(language: Language) -> [Fold] {
        let n = buffer.lineCount
        var out: [Fold] = []
        var l = 0
        var atTop = true
        while l < n {
            let text = trimmedLine(l)
            if text.isEmpty { l += 1; continue }
            if atTop && l == 0 && text.hasPrefix("#!") { l += 1; continue }
            if let end = commentRunEnd(from: l, language: language) {
                let lines = end - l + 1
                if lines >= (atTop ? 2 : AutoFold.longCommentLines) { out.append(Fold(header: l, end: end)) }
                atTop = false
                l = end + 1
                continue
            }
            atTop = false
            l += 1
        }
        return out
    }

    /// If a comment starts at `line`, the last line of it: a run of line comments, or a block
    /// comment through its closing token. Nil if `line` is not a comment.
    func commentRunEnd(from line: Int, language: Language) -> Int? {
        let n = buffer.lineCount
        let text = trimmedLine(line)
        if let (open, close) = language.blockComment, text.hasPrefix(open) {
            let rest = text.dropFirst(open.count)
            if rest.contains(close) {
                // A one-line block comment: may begin a run of them (`/* … */` per line is rare).
                return line
            }
            var l = line + 1
            while l < n {
                if trimmedLine(l).contains(close) { return l }
                l += 1
            }
            return n - 1
        }
        if let lc = language.lineComment, text.hasPrefix(lc) {
            var l = line
            while l + 1 < n, trimmedLine(l + 1).hasPrefix(lc) { l += 1 }
            return l
        }
        // Python module docstrings act as the header comment.
        if language.id == "python", line == firstNonBlankLine(), let q = ["\"\"\"", "'''"].first(where: { text.hasPrefix($0) }) {
            if text.dropFirst(3).contains(q) { return line }
            var l = line + 1
            while l < n {
                if trimmedLine(l).contains(q) { return l }
                l += 1
            }
        }
        return nil
    }

    private func firstNonBlankLine() -> Int {
        var l = 0
        while l < buffer.lineCount, trimmedLine(l).isEmpty || (l == 0 && trimmedLine(0).hasPrefix("#!")) { l += 1 }
        return l
    }

    func isCommentLine(_ trimmed: String, language: Language) -> Bool {
        if let lc = language.lineComment, trimmed.hasPrefix(lc) { return true }
        if let (open, _) = language.blockComment, trimmed.hasPrefix(open) { return true }
        if trimmed.hasPrefix("*") && language.blockComment?.0 == "/*" { return true }
        return false
    }

    /// The line without leading/trailing whitespace (long lines are cut at 4 KB: only prefixes matter).
    func trimmedLine(_ l: Int) -> String {
        let bytes = buffer.lineBytes(l)
        let cut = bytes.count > 4096 ? Array(bytes.prefix(4096)) : bytes
        return String(decoding: cut, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
