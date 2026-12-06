import Foundation
import FienBuffer

extension Editor {
    static func indentWidth(_ bytes: [UInt8], tabSize: Int) -> Int? {
        var w = 0
        for b in bytes {
            if b == 32 { w += 1 } else if b == 9 { w += tabSize - w % tabSize } else { return w }
        }
        return nil  // blank line
    }

    /// Indentation-based fold region starting at `line` (Sublime-style), including a closing-bracket line.
    public func foldRange(at line: Int) -> Fold? {
        guard line < buffer.lineCount - 1 else { return nil }
        if let f = indentFoldRange(at: line) { return f }
        return templateFoldRange(at: line)
    }

    private func indentFoldRange(at line: Int) -> Fold? {
        let tab = config.tabSize
        guard let base = Editor.indentWidth(buffer.lineBytes(line), tabSize: tab) else { return nil }
        var last = line
        var l = line + 1
        var sawBody = false
        let maxScan = min(buffer.lineCount, line + 200_000)
        while l < maxScan {
            let b = buffer.lineBytes(l)
            if let w = Editor.indentWidth(b, tabSize: tab) {
                if w <= base {
                    // Include a closing bracket/keyword line at the same indentation.
                    let trimmed = b.drop { $0 == 32 || $0 == 9 }
                    if w == base, sawBody, let f = trimmed.first, [41, 93, 125].contains(f) || trimmed.starts(with: Array("end".utf8)) || trimmed.starts(with: Array("</".utf8))
                        || templateClosers.contains(where: { trimmed.starts(with: $0) }) {
                        last = l
                    }
                    break
                }
                sawBody = true
                last = l
            }
            l += 1
        }
        guard sawBody, last > line else { return nil }
        return Fold(header: line, end: last)
    }

    /// Line starts that close a template block (`{% endif`, `{{/each`, `@endforeach`), from the
    /// language's dedent hints.
    var templateClosers: [[UInt8]] {
        guard !language.templateTags.isEmpty else { return [] }
        return language.dedentStart.filter { $0.contains("end") || $0.contains("/") || $0.hasSuffix("}") }.map { Array($0.utf8) }
    }

    /// `{% tag %}` names that never take an `{% endtag %}`: they must not open a fold (scanning
    /// for `endinclude` would walk thousands of lines for nothing). Intermediate tags (`else`,
    /// `elif`, `empty`, `when`...) are listed too: they continue a block rather than open one.
    static let nonBlockTemplateTags: Set<String> = [
        "include", "include_relative", "load", "extends", "url", "csrf_token", "static", "import",
        "from", "cycle", "resetcycle", "now", "trans", "translate", "firstof", "render", "assign",
        "echo", "layout", "section", "sections", "increment", "decrement", "break", "continue",
        "else", "elif", "elsif", "elseif", "empty", "when", "do", "use", "flush", "debug", "lorem",
        "widthratio", "templatetag", "regroup", "querystring", "liquid", "content_for", "deprecated",
    ]

    /// Every `{% name … %}` tag on a line, in order: (name, starts the line, block-relevant).
    /// Not block-relevant: tags in `nonBlockTemplateTags` and the assignment form of `set`
    /// (`{% set x = 1 %}`; the capturing `{% set x %}…{% endset %}` is a block).
    private func templateTags(_ bytes: [UInt8]) -> [(name: String, atStart: Bool, block: Bool)] {
        guard language.templateTags.contains(where: { $0.0.hasPrefix("{%") }) else { return [] }
        var out: [(name: String, atStart: Bool, block: Bool)] = []
        let n = bytes.count
        let firstNonWS = bytes.firstIndex { $0 != 32 && $0 != 9 } ?? n
        var i = 0
        while i + 1 < n {
            guard bytes[i] == 123, bytes[i + 1] == 37 else { i += 1; continue }   // {%
            let tagStart = i
            var j = i + 2
            if j < n, bytes[j] == 45 || bytes[j] == 126 { j += 1 }               // - or ~
            while j < n, bytes[j] == 32 || bytes[j] == 9 { j += 1 }
            let w0 = j
            while j < n, (bytes[j] >= 97 && bytes[j] <= 122) || (bytes[j] >= 65 && bytes[j] <= 90) || bytes[j] == 95 { j += 1 }
            // Find the closing `%}` (or the line end).
            var k = j
            while k + 1 < n, !(bytes[k] == 37 && bytes[k + 1] == 125) { k += 1 }
            if j > w0 {
                let name = String(decoding: bytes[w0..<j], as: UTF8.self)
                var block = !Editor.nonBlockTemplateTags.contains(name)
                if name == "set" && bytes[j..<min(k, n)].contains(61) { block = false }   // `=`
                out.append((name, tagStart == firstNonWS, block))
            }
            i = k + 2
        }
        return out
    }

    /// The block tag a line starts with (e.g. `if` for `{% if x %}`), when it opens a block.
    private func templateOpener(_ tags: [(name: String, atStart: Bool, block: Bool)]) -> String? {
        guard let first = tags.first, first.atStart, first.block, !first.name.hasPrefix("end") else { return nil }
        return first.name
    }

    /// A `{% tag %}` … `{% endtag %}` block whose contents aren't indented. Counts every tag on
    /// each line, so one-line blocks (`{% if a %}x{% endif %}`) net out and don't fold.
    private func templateFoldRange(at line: Int, maxLines: Int = 5_000) -> Fold? {
        let headerTags = templateTags(buffer.lineBytes(line))
        guard let name = templateOpener(headerTags) else { return nil }
        let end = "end" + name
        func step(_ depth: inout Int, _ tags: [(name: String, atStart: Bool, block: Bool)]) -> Bool {
            for t in tags where t.block {
                if t.name == name { depth += 1 } else if t.name == end { depth -= 1; if depth == 0 { return true } }
            }
            return false
        }
        var depth = 0
        if step(&depth, headerTags) || depth <= 0 { return nil }   // closed on its own line
        var l = line + 1
        let limit = min(buffer.lineCount, line + maxLines)
        while l < limit {
            if step(&depth, templateTags(buffer.lineBytes(l))) {
                return l > line + 1 ? Fold(header: line, end: l) : nil
            }
            l += 1
        }
        return nil
    }

    public func isFoldable(line: Int) -> Bool {
        guard line + 1 < buffer.lineCount else { return false }
        // Called for every visible line on each edit: keep the template scan bounded. The
        // indentation case below covers indented template blocks.
        if templateOpener(templateTags(buffer.lineBytes(line))) != nil,
           templateFoldRange(at: line, maxLines: 2_000) != nil { return true }
        let tab = config.tabSize
        guard let base = Editor.indentWidth(buffer.lineBytes(line), tabSize: tab) else { return false }
        var l = line + 1
        while l < min(buffer.lineCount, line + 50) {
            if let w = Editor.indentWidth(buffer.lineBytes(l), tabSize: tab) { return w > base }
            l += 1
        }
        return false
    }

    /// The innermost foldable region containing `line`.
    public func enclosingFold(of line: Int) -> Fold? {
        if let f = foldRange(at: line) { return f }
        let tab = config.tabSize
        let own = Editor.indentWidth(buffer.lineBytes(line), tabSize: tab) ?? Int.max
        var indentFold: Fold?
        var l = line - 1
        while l >= 0 && l > line - 100_000 {
            if let w = Editor.indentWidth(buffer.lineBytes(l), tabSize: tab), w < own {
                if let f = foldRange(at: l), f.end >= line { indentFold = f }
                break
            }
            l -= 1
        }
        // Template blocks needn't be indented: look for an enclosing `{% tag %}` opener between
        // the line and the indentation fold's header (anything found there is more inner).
        if !language.templateTags.isEmpty {
            let floor = max(indentFold?.header ?? -1, line - 5_000)
            var t = line - 1
            while t > floor {
                if templateOpener(templateTags(buffer.lineBytes(t))) != nil,
                   let f = templateFoldRange(at: t), f.end >= line { return f }
                t -= 1
            }
        }
        return indentFold
    }

    public func foldAtCarets() {
        for s in selections.all {
            let l = buffer.line(at: s.head)
            if let f = enclosingFold(of: l) { display.fold(f) }
        }
        moveCaretsOutOfFolds()
        notifyDisplayChanged()
    }

    public func unfoldAtCarets() {
        for s in selections.all { display.unfold(containing: buffer.line(at: s.head)) }
        notifyDisplayChanged()
    }

    public func toggleFold(line: Int) {
        if display.fold(atHeader: line) != nil {
            display.unfold(containing: line)
        } else if let f = foldRange(at: line) {
            display.fold(f)
            moveCaretsOutOfFolds()
        }
        notifyDisplayChanged()
    }

    /// Folds all regions at a given indentation level (1 = top level).
    public func foldAll(level: Int? = nil) {
        guard buffer.lineCount < 500_000 else { return }
        display.unfoldAll()
        for f in levelFolds(level: level) { display.fold(f) }
        moveCaretsOutOfFolds()
        notifyDisplayChanged()
    }

    public func unfoldAll() {
        display.unfoldAll()
        notifyDisplayChanged()
    }

    func moveCaretsOutOfFolds() {
        let moved = selections.map { s -> Selection in
            let l = buffer.line(at: s.head)
            let v = display.visibleLine(for: l)
            if v != l { return Selection(caret: buffer.lineRange(v).upperBound) }
            return s
        }
        setSelections(moved)
    }

    /// Ensures lines containing carets are not hidden (called after edits and jumps).
    public func revealCarets() {
        var changed = false
        for s in selections.all {
            let l = buffer.line(at: s.head)
            if display.isHidden(l) { display.unfold(containing: l); changed = true }
        }
        if changed { notifyDisplayChanged() }
    }

    func notifyDisplayChanged() {
        for o in displayObservers.values { o() }
    }
}

// MARK: - Indentation detection

public enum IndentationDetector {
    /// Guesses (insertSpaces, tabSize) from the first lines of a buffer.
    public static func detect(_ buffer: TextBuffer, maxLines: Int = 2000) -> (insertSpaces: Bool, tabSize: Int)? {
        var tabs = 0, spaces = 0
        var deltas: [Int: Int] = [:]
        var prev = 0
        buffer.forEachLine(0..<min(buffer.lineCount, maxLines)) { _, _, b in
            guard let first = b.first, first == 32 || first == 9 || b.contains(where: { $0 != 32 && $0 != 9 }) else { return true }
            if b.allSatisfy({ $0 == 32 || $0 == 9 }) { return true }
            if first == 9 { tabs += 1; prev = 0; return true }
            let n = b.prefix { $0 == 32 }.count
            if n > 0 { spaces += 1 }
            let d = abs(n - prev)
            if d >= 2 && d <= 8 { deltas[d, default: 0] += 1 }
            prev = n
            return true
        }
        if tabs == 0 && spaces == 0 { return nil }
        if tabs > spaces { return (false, 4) }
        let best = deltas.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }?.key ?? 4
        return (true, best)
    }
}
