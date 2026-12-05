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
                    if w == base, sawBody, let f = trimmed.first, [41, 93, 125].contains(f) || trimmed.starts(with: Array("end".utf8)) || trimmed.starts(with: Array("</".utf8)) {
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

    public func isFoldable(line: Int) -> Bool {
        guard line + 1 < buffer.lineCount else { return false }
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
        var l = line - 1
        while l >= 0 && l > line - 100_000 {
            if let w = Editor.indentWidth(buffer.lineBytes(l), tabSize: tab), w < own {
                if let f = foldRange(at: l), f.end >= line { return f }
                return nil
            }
            l -= 1
        }
        return nil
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
        let tab = config.tabSize
        var levelWidths: [Int] = []
        var l = 0
        while l < buffer.lineCount {
            if let w = Editor.indentWidth(buffer.lineBytes(l), tabSize: tab) {
                while let last = levelWidths.last, last > w { levelWidths.removeLast() }
                if levelWidths.last != w { levelWidths.append(w) }
                let depth = levelWidths.count
                if level == nil || depth == level!, let f = foldRange(at: l) {
                    display.fold(f)
                    if level == nil { l = f.end + 1; continue }
                }
            }
            l += 1
        }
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
