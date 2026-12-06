import Foundation
import FienBuffer

// MARK: - Movement

public enum Motion: Sendable {
    case left, right, wordLeft, wordRight, subwordLeft, subwordRight
    case lineStart, lineEnd, up, down, pageUp(rows: Int), pageDown(rows: Int), documentStart, documentEnd
    case paragraphUp, paragraphDown
}

extension Editor {
    struct CaretContext {
        let line: Int
        let lineStart: Int
        let bytes: [UInt8]
        let column: Int
    }

    func context(_ offset: Int) -> CaretContext {
        let line = buffer.line(at: offset)
        let start = buffer.lineStart(line)
        let bytes = buffer.lineBytes(line)
        return CaretContext(line: line, lineStart: start, bytes: bytes, column: min(offset - start, bytes.count))
    }

    /// Start of the line break that ends just before `lineStart`: treats a raw `\r\n` (kept in
    /// memory-mapped or mixed-ending buffers) as one unit so carets never land between them.
    func lineBreakStart(before lineStart: Int) -> Int {
        guard lineStart > 0 else { return 0 }
        if lineStart >= 2, buffer.byte(at: lineStart - 1) == 10, buffer.byte(at: lineStart - 2) == 13 {
            return lineStart - 2
        }
        return lineStart - 1
    }

    /// Line break to insert at `offset`: `\r\n` when the surrounding line already uses a raw
    /// CRLF (raw buffers aren't normalized), otherwise `\n` (converted on save).
    func lineBreak(near offset: Int) -> String {
        let line = buffer.line(at: offset)
        func endsWithCRLF(_ l: Int) -> Bool {
            guard l >= 0, l + 1 < buffer.lineCount else { return false }
            let next = buffer.lineStart(l + 1)
            return next >= 2 && buffer.byte(at: next - 2) == 13
        }
        if line + 1 < buffer.lineCount { return endsWithCRLF(line) ? "\r\n" : "\n" }
        return endsWithCRLF(line - 1) ? "\r\n" : "\n"
    }

    /// Moves (or extends) all selections.
    public func move(_ motion: Motion, extend: Bool) {
        let newSet = selections.map { sel -> Selection in
            // Collapsing a non-empty selection with left/right moves to its edge.
            if !extend && !sel.isEmpty {
                switch motion {
                case .left: return Selection(caret: sel.lower)
                case .right: return Selection(caret: sel.upper)
                default: break
                }
            }
            let (target, goal) = self.target(of: motion, from: sel.head, goal: sel.goalColumn)
            if extend { return Selection(anchor: sel.anchor, head: target, goalColumn: goal) }
            return Selection(anchor: target, head: target, goalColumn: goal)
        }
        setSelections(newSet)
    }

    func target(of motion: Motion, from offset: Int, goal: Int?) -> (Int, Int?) {
        switch motion {
        case .left:
            let c = context(offset)
            if c.column == 0 { return (lineBreakStart(before: c.lineStart), nil) }
            return (c.lineStart + TextUnicode.previousGraphemeBoundary(in: c.bytes, before: c.column), nil)
        case .right:
            let c = context(offset)
            if c.column >= c.bytes.count {
                return (c.line + 1 < buffer.lineCount ? buffer.lineStart(c.line + 1) : buffer.length, nil)
            }
            return (c.lineStart + TextUnicode.nextGraphemeBoundary(in: c.bytes, after: c.column), nil)
        case .wordLeft:
            let c = context(offset)
            if c.column == 0 { return (lineBreakStart(before: c.lineStart), nil) }
            return (c.lineStart + TextUnicode.previousWordBoundary(in: c.bytes, from: c.column), nil)
        case .wordRight:
            let c = context(offset)
            if c.column >= c.bytes.count {
                return (c.line + 1 < buffer.lineCount ? buffer.lineStart(c.line + 1) : buffer.length, nil)
            }
            return (c.lineStart + TextUnicode.nextWordBoundary(in: c.bytes, from: c.column), nil)
        case .subwordLeft:
            let c = context(offset)
            if c.column == 0 { return (lineBreakStart(before: c.lineStart), nil) }
            return (c.lineStart + Editor.subwordBoundary(c.bytes, from: c.column, forward: false), nil)
        case .subwordRight:
            let c = context(offset)
            if c.column >= c.bytes.count { return target(of: .right, from: offset, goal: nil) }
            return (c.lineStart + Editor.subwordBoundary(c.bytes, from: c.column, forward: true), nil)
        case .lineStart:
            let c = context(offset)
            let rows = display.breaks(forLine: c.line, bytes: c.bytes).starts
            let rowIdx = (rows.lastIndex { $0 <= c.column }) ?? 0
            if rowIdx > 0 {
                let start = rows[rowIdx]
                return (c.lineStart + (c.column == start ? rows[rowIdx - 1] : start), nil)
            }
            let firstNonWS = c.bytes.firstIndex { $0 != 32 && $0 != 9 } ?? c.bytes.count
            return (c.lineStart + (c.column == firstNonWS ? 0 : firstNonWS), nil)
        case .lineEnd:
            let c = context(offset)
            let rows = display.breaks(forLine: c.line, bytes: c.bytes).starts
            let rowIdx = (rows.lastIndex { $0 <= c.column }) ?? 0
            if rowIdx + 1 < rows.count {
                let end = TextUnicode.previousGraphemeBoundary(in: c.bytes, before: rows[rowIdx + 1])
                if c.column != end { return (c.lineStart + end, nil) }
            }
            return (c.lineStart + c.bytes.count, Int.max)
        case .up: return vertical(from: offset, rows: -1, goal: goal)
        case .down: return vertical(from: offset, rows: 1, goal: goal)
        case .pageUp(let n): return vertical(from: offset, rows: -max(1, n), goal: goal)
        case .pageDown(let n): return vertical(from: offset, rows: max(1, n), goal: goal)
        case .documentStart: return (0, nil)
        case .documentEnd: return (buffer.length, nil)
        case .paragraphUp:
            var l = buffer.line(at: offset) - 1
            while l > 0 && buffer.lineRange(l).isEmpty { l -= 1 }
            while l > 0 && !buffer.lineRange(l).isEmpty { l -= 1 }
            return (buffer.lineStart(max(0, l)), nil)
        case .paragraphDown:
            var l = buffer.line(at: offset) + 1
            let n = buffer.lineCount
            while l < n - 1 && buffer.lineRange(l).isEmpty { l += 1 }
            while l < n - 1 && !buffer.lineRange(l).isEmpty { l += 1 }
            return (l >= n - 1 ? buffer.length : buffer.lineStart(l), nil)
        }
    }

    /// Visual-row-aware vertical motion with a sticky display-column goal.
    func vertical(from offset: Int, rows delta: Int, goal: Int?) -> (Int, Int?) {
        let c = context(offset)
        let tab = config.tabSize
        let br = display.breaks(forLine: c.line, bytes: c.bytes)
        let sub = (br.starts.lastIndex { $0 <= c.column }) ?? 0
        let rowStartCol = TextUnicode.displayColumn(ofByte: br.starts[sub], in: c.bytes, tabSize: tab)
        let curCol = TextUnicode.displayColumn(ofByte: c.column, in: c.bytes, tabSize: tab) - rowStartCol + (sub > 0 ? br.indent : 0)
        let goalCol = goal ?? curCol
        let row = display.row(forLine: c.line) + sub + delta
        if row < 0 { return (0, goalCol) }
        if row >= display.rowCount { return (buffer.length, goalCol) }
        let (line2, sub2) = display.location(ofRow: row)
        let bytes2 = buffer.lineBytes(line2)
        let br2 = display.breaks(forLine: line2, bytes: bytes2)
        let s2 = min(sub2, br2.starts.count - 1)
        let start2 = br2.starts[s2]
        let startCol2 = TextUnicode.displayColumn(ofByte: start2, in: bytes2, tabSize: tab)
        let wanted = goalCol == Int.max ? Int.max / 2 : goalCol - (s2 > 0 ? br2.indent : 0) + startCol2
        var col = TextUnicode.byteColumn(forDisplayColumn: max(startCol2, wanted), in: bytes2, tabSize: tab)
        if s2 + 1 < br2.starts.count {
            col = min(col, TextUnicode.previousGraphemeBoundary(in: bytes2, before: br2.starts[s2 + 1]))
        }
        col = max(col, start2)
        return (buffer.lineStart(line2) + col, goalCol)
    }

    static func subwordBoundary(_ b: [UInt8], from col: Int, forward: Bool) -> Int {
        func kind(_ c: UInt8) -> Int {
            if c >= 65 && c <= 90 { return 1 }      // upper
            if c >= 97 && c <= 122 { return 2 }     // lower
            if c >= 48 && c <= 57 { return 3 }      // digit
            if c == 32 || c == 9 { return 0 }
            if c == 95 || c == 45 { return 4 }      // _ -
            return c >= 0x80 ? 2 : 5
        }
        if forward {
            var i = col
            while i < b.count && kind(b[i]) == 0 { i += 1 }
            guard i < b.count else { return b.count }
            let k = kind(b[i])
            if k == 4 || k == 5 { while i < b.count && kind(b[i]) == k { i += 1 }; return i }
            if k == 1 {
                i += 1
                if i < b.count && kind(b[i]) == 1 {
                    while i < b.count && kind(b[i]) == 1 { i += 1 }
                    if i < b.count && kind(b[i]) == 2 { i -= 1 }  // "HTTPServer" → "HTTP|Server"
                    return i
                }
            }
            while i < b.count && kind(b[i]) == (k == 1 ? 2 : k) { i += 1 }
            return i
        } else {
            var i = col
            while i > 0 && kind(b[i - 1]) == 0 { i -= 1 }
            guard i > 0 else { return 0 }
            let k = kind(b[i - 1])
            if k == 4 || k == 5 { while i > 0 && kind(b[i - 1]) == k { i -= 1 }; return i }
            if k == 2 {
                while i > 0 && kind(b[i - 1]) == 2 { i -= 1 }
                if i > 0 && kind(b[i - 1]) == 1 { i -= 1 }
                return i
            }
            while i > 0 && kind(b[i - 1]) == k { i -= 1 }
            return i
        }
    }
}

// MARK: - Selection commands

extension Editor {
    public func selectAll() {
        setSelections(SelectionSet([Selection(anchor: 0, head: buffer.length)]))
    }

    /// Escape: collapse to the primary selection.
    public func singleSelection() {
        if selections.count > 1 {
            setSelections(selections.single)
        } else if !selections.primary.isEmpty {
            setSelections(SelectionSet(caret: selections.primary.head))
        }
    }

    /// Cmd+L: expand each selection to whole lines (repeat to extend downward).
    public func expandToLine() {
        setSelections(selections.map { sel in
            let l0 = buffer.line(at: sel.lower)
            var l1 = buffer.line(at: sel.upper)
            let s = buffer.lineStart(l0)
            if !sel.isEmpty && sel.upper == buffer.lineStart(l1) && l1 > l0 { l1 -= 1 }
            var e = l1 + 1 < buffer.lineCount ? buffer.lineStart(l1 + 1) : buffer.length
            if sel.lower == s && sel.upper == e && l1 + 1 < buffer.lineCount {
                e = l1 + 2 < buffer.lineCount ? buffer.lineStart(l1 + 2) : buffer.length
            }
            return Selection(anchor: s, head: e)
        })
    }

    public func wordRange(at offset: Int) -> Range<Int> {
        let c = context(offset)
        let r = TextUnicode.wordRange(in: c.bytes, at: c.column)
        return (c.lineStart + r.lowerBound)..<(c.lineStart + r.upperBound)
    }

    public func selectWord() {
        setSelections(selections.map { sel in
            guard sel.isEmpty else { return sel }
            let r = wordRange(at: sel.head)
            return Selection(anchor: r.lowerBound, head: r.upperBound)
        })
    }

    /// Cmd+D. First press selects the word under each caret; later presses add the next occurrence.
    public func addNextOccurrence(skipCurrent: Bool = false) {
        if selections.all.allSatisfy({ $0.isEmpty }) {
            wholeWordOccurrenceMode = true
            selectWord()
            return
        }
        let primary = selections.primary
        let needle = buffer.bytes(in: primary.range)
        guard !needle.isEmpty else { return }
        let lastSel = selections.all.max { $0.upper < $1.upper }!
        let searchFrom = skipCurrent ? primary.upper : lastSel.upper
        let existing = Set(selections.all.map(\.range))
        let found = InBufferSearch.findNext(in: buffer, needle: needle, from: searchFrom, wrap: true,
                                            wholeWord: wholeWordOccurrenceMode, caseSensitive: true) { !existing.contains($0) }
        guard let r = found else { return }
        var all = selections.all
        if skipCurrent { all.remove(at: selections.primaryIndex) }
        all.append(Selection(anchor: r.lowerBound, head: r.upperBound))
        setSelections(SelectionSet(all, primary: all.count - 1))
    }

    /// Ctrl+Cmd+G: select all occurrences of the current selection/word.
    public func selectAllOccurrences() {
        if selections.primary.isEmpty {
            wholeWordOccurrenceMode = true
            selectWord()
        }
        let needle = buffer.bytes(in: selections.primary.range)
        guard !needle.isEmpty else { return }
        let ranges = InBufferSearch.findAll(in: buffer, needle: needle, wholeWord: wholeWordOccurrenceMode, caseSensitive: true, limit: 100_000)
        guard !ranges.isEmpty else { return }
        let primaryRange = selections.primary.range
        let idx = ranges.firstIndex(of: primaryRange)
        setSelections(SelectionSet(ranges.map { Selection(anchor: $0.lowerBound, head: $0.upperBound) }, primary: idx))
    }

    /// Cmd+Shift+L: split multi-line selections into one caret per line (at line ends).
    public func splitIntoLines() {
        var out: [Selection] = []
        for sel in selections.all {
            let l0 = buffer.line(at: sel.lower), l1 = buffer.line(at: sel.upper)
            if l0 == l1 { out.append(sel); continue }
            for l in l0...l1 {
                let r = buffer.lineRange(l)
                let lo = max(r.lowerBound, sel.lower), hi = min(r.upperBound, sel.upper)
                if l == l1 && hi == r.lowerBound && l1 > l0 && sel.upper == r.lowerBound { continue }
                out.append(Selection(anchor: lo, head: hi))
            }
        }
        if out.isEmpty { return }
        setSelections(SelectionSet(out.map { $0.isEmpty ? $0 : Selection(anchor: $0.anchor, head: $0.head) }))
    }

    /// Ctrl+Shift+Up/Down: add a caret on the adjacent visual row.
    public func addCursor(below: Bool) {
        let edge = below ? selections.all.max { $0.head < $1.head }! : selections.all.min { $0.head < $1.head }!
        let (t, goal) = vertical(from: edge.head, rows: below ? 1 : -1, goal: edge.goalColumn)
        guard t != edge.head else { return }
        let s = Selection(anchor: t, head: t, goalColumn: goal)
        setSelections(selections.adding(s))
    }

    /// Column (box) selection between two (line, displayColumn) points.
    public func setColumnSelection(from a: (line: Int, column: Int), to b: (line: Int, column: Int)) {
        let l0 = min(a.line, b.line), l1 = max(a.line, b.line)
        let c0 = min(a.column, b.column), c1 = max(a.column, b.column)
        var out: [Selection] = []
        for l in l0...min(l1, buffer.lineCount - 1) {
            let bytes = buffer.lineBytes(l)
            let start = buffer.lineStart(l)
            let width = TextUnicode.displayWidth(of: bytes, tabSize: config.tabSize)
            if width < c0 && c0 != c1 { continue }
            let lo = TextUnicode.byteColumn(forDisplayColumn: c0, in: bytes, tabSize: config.tabSize)
            let hi = TextUnicode.byteColumn(forDisplayColumn: c1, in: bytes, tabSize: config.tabSize)
            if b.column >= a.column {
                out.append(Selection(anchor: start + lo, head: start + hi, goalColumn: b.column))
            } else {
                out.append(Selection(anchor: start + hi, head: start + lo, goalColumn: b.column))
            }
        }
        if out.isEmpty { out = [Selection(caret: buffer.offset(of: TextPosition(line: b.line, column: 0)))] }
        setSelections(SelectionSet(out))
    }

    /// Ctrl+Shift+M: select contents within the nearest enclosing brackets (repeat to include brackets).
    public func expandToBrackets() {
        setSelections(selections.map { sel in
            guard let (open, close) = enclosingBrackets(around: sel.range) else { return sel }
            let inner = (open + 1)..<close
            if sel.range == inner { return Selection(anchor: open, head: close + 1) }
            return Selection(anchor: inner.lowerBound, head: inner.upperBound)
        })
    }

    /// Ctrl+M: jump to the matching bracket.
    public func jumpToMatchingBracket() {
        setSelections(selections.map { sel in
            if let m = matchingBracket(near: sel.head) { return Selection(caret: m.target) }
            if let (o, c) = enclosingBrackets(around: sel.range) { return Selection(caret: sel.head == o ? c : o) }
            return sel
        })
    }
}

// MARK: - Brackets

extension Editor {
    static let openers: [UInt8: UInt8] = [40: 41, 91: 93, 123: 125]   // ( [ {
    static let closers: [UInt8: UInt8] = [41: 40, 93: 91, 125: 123]

    /// If a bracket is adjacent to `offset`, returns its position and its match's position.
    public func matchingBracket(near offset: Int) -> (bracket: Int, target: Int)? {
        for pos in [offset, offset - 1] where pos >= 0 && pos < buffer.length {
            guard let c = buffer.byte(at: pos) else { continue }
            if let close = Editor.openers[c], let m = scanForward(from: pos + 1, open: c, close: close) { return (pos, m) }
            if let open = Editor.closers[c], let m = scanBackward(from: pos - 1, open: open, close: c) { return (pos, m) }
        }
        return nil
    }

    func scanForward(from start: Int, open: UInt8, close: UInt8, limit: Int = 200_000) -> Int? {
        var depth = 0
        var found: Int?
        var pos = start
        buffer.forEachChunk(in: start..<min(buffer.length, start + limit)) { chunk in
            for c in chunk {
                if c == open { depth += 1 } else if c == close {
                    if depth == 0 { found = pos; return false }
                    depth -= 1
                }
                pos += 1
            }
            return true
        }
        return found
    }

    func scanBackward(from start: Int, open: UInt8, close: UInt8, limit: Int = 200_000) -> Int? {
        guard start >= 0 else { return nil }
        let lo = max(0, start - limit)
        let bytes = buffer.bytes(in: lo..<(start + 1))
        var depth = 0
        var i = bytes.count - 1
        while i >= 0 {
            let c = bytes[i]
            if c == close { depth += 1 } else if c == open {
                if depth == 0 { return lo + i }
                depth -= 1
            }
            i -= 1
        }
        return nil
    }

    public func enclosingBrackets(around range: Range<Int>) -> (Int, Int)? {
        var best: (Int, Int)?
        for (open, close) in Editor.openers {
            guard let o = scanBackwardUnbalanced(from: range.lowerBound - 1, open: open, close: close),
                  let c = scanForward(from: max(range.upperBound, o + 1), open: open, close: close) else { continue }
            if best == nil || o > best!.0 { best = (o, c) }
        }
        return best
    }

    func scanBackwardUnbalanced(from start: Int, open: UInt8, close: UInt8) -> Int? {
        scanBackward(from: start, open: open, close: close)
    }
}

// MARK: - Editing

extension Editor {
    /// Replaces each selection with the corresponding text (or the same text for all).
    public func replaceSelections(with texts: [String], kind: EditKind = .other, selectInserted: Bool = false) {
        let sels = selections.all
        var edits: [TextEdit] = []
        var newSels: [Selection] = []
        var delta = 0
        for (i, s) in sels.enumerated() {
            let t = Array((texts.count == sels.count ? texts[i] : texts.joined(separator: "\n")).utf8)
            edits.append(TextEdit(range: s.range, text: t))
            let start = s.lower + delta
            newSels.append(selectInserted ? Selection(anchor: start, head: start + t.count) : Selection(caret: start + t.count))
            delta += t.count - s.range.count
        }
        transact(edits, selections: SelectionSet(newSels, primary: selections.primaryIndex), kind: kind)
    }

    /// Typed text: handles auto-closing pairs, overtyping closers, and wrapping selections.
    public func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        let bytes = Array(text.utf8)
        if config.autoCloseBrackets, bytes.count == 1 || text.count == 1 {
            if handleTemplateTag(text) { return }
            if handleAutoPair(text) { return }
        }
        replaceSelections(with: Array(repeating: text, count: selections.count), kind: .typing)
        if config.autoIndent, let last = text.last, "})]".contains(last) || text == ":" { reindentAfterCloser() }
    }

    /// Typing the last character of a template tag opener closes the tag around the caret:
    /// `{` then `%` gives `{% | %}` (replacing the `}` auto-closed after the `{`).
    private func handleTemplateTag(_ text: String) -> Bool {
        let sels = selections.all
        guard sels.allSatisfy(\.isEmpty) else { return false }
        for (open, close) in language.templateTags {
            let trigger = open.trimmingCharacters(in: .whitespaces)
            guard trigger.hasSuffix(text), trigger.count > 1 else { continue }
            let before = Array(trigger.dropLast().utf8)
            guard sels.allSatisfy({ s in s.head >= before.count && buffer.bytes(in: (s.head - before.count)..<s.head) == before }) else { continue }
            // The closer auto-inserted after the opener's first character, if it's there.
            let autoClose = language.autoClosePairs.first { $0.0 == String(trigger.prefix(1)) }?.1
            var edits: [TextEdit] = []
            var newSels: [Selection] = []
            var delta = 0
            for s in sels {
                var upper = s.head
                if let a = autoClose, nextText(at: s.head, length: a.utf8.count) == a { upper += a.utf8.count }
                let start = s.head - before.count
                let ins = open + close
                edits.append(TextEdit(range: start..<upper, string: ins))
                newSels.append(Selection(caret: start + delta + open.utf8.count))
                delta += ins.utf8.count - (upper - start)
            }
            transact(edits, selections: SelectionSet(newSels), kind: .typing)
            return true
        }
        return false
    }

    private func handleAutoPair(_ text: String) -> Bool {
        let pairs = language.autoClosePairs
        // Overtype a closer that we would have inserted.
        if pairs.contains(where: { $0.1 == text }), selections.all.allSatisfy({ $0.isEmpty && self.nextText(at: $0.head, length: text.utf8.count) == text }) {
            if !(pairs.contains(where: { $0.0 == text && $0.1 == text }) && false) {
                setSelections(selections.map { Selection(caret: $0.head + text.utf8.count) })
                return true
            }
        }
        guard let pair = pairs.first(where: { $0.0 == text }) else { return false }
        let sels = selections.all
        // Wrap non-empty selections.
        if sels.allSatisfy({ !$0.isEmpty }) {
            // All inserts are in original offsets. Touching selections share an offset: the
            // closer of the earlier one and the opener of the next go in as one insert, in that
            // order, so each selection is wrapped on its own: `(abc)(de)`, never `(abc()de)`.
            let open = Array(pair.0.utf8), close = Array(pair.1.utf8)
            var edits: [TextEdit] = []
            var newSels: [Selection] = []
            var delta = 0
            for s in sels {
                if let last = edits.last, last.range.lowerBound == s.lower {
                    edits[edits.count - 1].text += open
                } else {
                    edits.append(TextEdit(range: s.lower..<s.lower, text: open))
                }
                edits.append(TextEdit(range: s.upper..<s.upper, text: close))
                let o = open.count
                newSels.append(Selection(anchor: s.anchor + delta + o, head: s.head + delta + o))
                delta += o + close.count
            }
            transact(edits, selections: SelectionSet(newSels, primary: selections.primaryIndex), kind: .other)
            return true
        }
        // Only auto-close when the next char is whitespace/closer/end and (for quotes) the previous isn't a word char.
        let ok = sels.allSatisfy { s in
            guard s.isEmpty else { return false }
            let next = buffer.byte(at: s.head)
            let nextOK = next == nil || next == 32 || next == 9 || next == 10 || next == 13 || [41, 93, 125, 44, 59, 58].contains(next!)
            if pair.0 == pair.1 {
                let prev = s.head > 0 ? buffer.byte(at: s.head - 1) : nil
                let prevIsWord = prev.map { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 95 || $0 >= 0x80 } ?? false
                return nextOK && !prevIsWord
            }
            return nextOK
        }
        guard ok else { return false }
        var edits: [TextEdit] = []
        var newSels: [Selection] = []
        var delta = 0
        let ins = pair.0 + pair.1
        for s in sels {
            edits.append(TextEdit(range: s.head..<s.head, string: ins))
            newSels.append(Selection(caret: s.head + delta + pair.0.utf8.count))
            delta += ins.utf8.count
        }
        transact(edits, selections: SelectionSet(newSels), kind: .typing)
        return true
    }

    func nextText(at offset: Int, length: Int) -> String {
        buffer.string(in: offset..<min(buffer.length, offset + length))
    }

    /// After typing a closing bracket on an otherwise-blank line, align it with its opener's line.
    private func reindentAfterCloser() {
        var edits: [TextEdit] = []
        for s in selections.all where s.isEmpty {
            let c = context(s.head)
            let before = c.bytes[0..<c.column]
            guard before.count >= 1 else { continue }
            let trimmed = before.drop { $0 == 32 || $0 == 9 }
            guard trimmed.count == 1, let closer = trimmed.first, let open = Editor.closers[closer],
                  let o = scanBackward(from: s.head - 2, open: open, close: closer) else { continue }
            let openLine = buffer.lineBytes(buffer.line(at: o))
            let indent = openLine.prefix { $0 == 32 || $0 == 9 }
            let current = before.prefix { $0 == 32 || $0 == 9 }
            if Array(indent) != Array(current) {
                edits.append(TextEdit(range: c.lineStart..<(c.lineStart + current.count), text: Array(indent)))
            }
        }
        if !edits.isEmpty { transact(edits, kind: .typing) }
    }

    /// Return key with auto-indent; splits `{|}` into an indented block.
    public func insertNewline() {
        var texts: [String] = []
        var extra: [Int] = []  // caret offset adjustment within inserted text
        for s in selections.all {
            let c = context(s.lower)
            let nl = lineBreak(near: s.lower)
            let before = Array(c.bytes[0..<c.column])
            let indent = String(decoding: before.prefix { $0 == 32 || $0 == 9 }, as: UTF8.self)
            guard config.autoIndent else { texts.append(nl); extra.append(0); continue }
            let trimmedBefore = String(decoding: before, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            var increase = language.indentAfter.contains { trimmedBefore.hasSuffix($0) }
            if language.id == "python" || language.id == "yaml" { increase = trimmedBefore.hasSuffix(":") || increase }
            let afterOffset = s.upper
            let nextChar = buffer.byte(at: afterOffset)
            let lastBefore = before.last { $0 != 32 && $0 != 9 }
            if let lb = lastBefore, let nc = nextChar, let closer = Editor.openers[lb], closer == nc, s.isEmpty || true {
                let inner = indent + config.indentUnit
                texts.append(nl + inner + nl + indent)
                extra.append(-(indent.utf8.count + nl.utf8.count))
                continue
            }
            texts.append(nl + indent + (increase ? config.indentUnit : ""))
            extra.append(0)
        }
        // Remove trailing whitespace on the line being left when it's whitespace-only.
        let sels = selections.all
        var edits: [TextEdit] = []
        var newSels: [Selection] = []
        var delta = 0
        for (i, s) in sels.enumerated() {
            var range = s.range
            let c = context(s.lower)
            let before = c.bytes[0..<c.column]
            if !before.isEmpty && before.allSatisfy({ $0 == 32 || $0 == 9 }) && s.isEmpty {
                range = c.lineStart..<s.upper
                // keep indentation for the new line (already in text)
            }
            let t = Array(texts[i].utf8)
            edits.append(TextEdit(range: range, text: t))
            let start = range.lowerBound + delta
            newSels.append(Selection(caret: start + t.count + extra[i]))
            delta += t.count - range.count
        }
        transact(edits, selections: SelectionSet(newSels, primary: selections.primaryIndex), kind: .typing)
    }

    /// Tab key: indent selected lines, or insert indentation at carets.
    public func insertTab() {
        if selections.all.contains(where: { !$0.isEmpty && buffer.line(at: $0.lower) != buffer.line(at: $0.upper) }) {
            indentLines()
            return
        }
        var texts: [String] = []
        for s in selections.all {
            if config.insertSpaces {
                let c = context(s.lower)
                let col = TextUnicode.displayColumn(ofByte: c.column, in: c.bytes, tabSize: config.tabSize)
                texts.append(String(repeating: " ", count: config.tabSize - col % config.tabSize))
            } else {
                texts.append("\t")
            }
        }
        replaceSelections(with: texts, kind: .typing)
    }

    func selectedLineRange(_ s: Selection) -> ClosedRange<Int> {
        let l0 = buffer.line(at: s.lower)
        var l1 = buffer.line(at: s.upper)
        if l1 > l0 && s.upper == buffer.lineStart(l1) { l1 -= 1 }
        return l0...l1
    }

    var selectedLines: [Int] {
        var set = IndexSet()
        for s in selections.all { set.insert(integersIn: selectedLineRange(s)) }
        return Array(set)
    }

    public func indentLines() {
        let unit = Array(config.indentUnit.utf8)
        // Computed once: `selectedLines` is O(lines), so evaluating it per line was O(n²).
        // and line starts are found in one sweep per run of selected lines.
        var set = IndexSet()
        for s in selections.all { set.insert(integersIn: selectedLineRange(s)) }
        let skipBlank = selections.count == 1 && set.count > 1
        var edits: [TextEdit] = []
        edits.reserveCapacity(set.count)
        for run in set.rangeView {
            buffer.forEachLine(run) { _, start, bytes in
                if !(skipBlank && bytes.isEmpty) { edits.append(TextEdit(range: start..<start, text: unit)) }
                return true
            }
        }
        transact(edits, selections: Editor.mapSelectionsForIndent(selections, edits: edits), kind: .indent)
    }

    public func outdentLines() {
        var edits: [TextEdit] = []
        for l in selectedLines {
            let b = buffer.lineBytes(l)
            let s = buffer.lineStart(l)
            if b.first == 9 { edits.append(TextEdit(range: s..<(s + 1), text: [])); continue }
            let n = b.prefix(config.tabSize).prefix { $0 == 32 }.count
            if n > 0 { edits.append(TextEdit(range: s..<(s + n), text: [])) }
        }
        transact(edits, kind: .indent)
    }

    static func mapSelectionsForIndent(_ s: SelectionSet, edits: [TextEdit]) -> SelectionSet {
        // Insertions at line starts: carets at the line start should move along with the text.
        let m = OffsetMapper(edits)
        return s.map { sel in
            Selection(anchor: m.map(sel.anchor, stickToEnd: true), head: m.map(sel.head, stickToEnd: true))
        }
    }

    public func deleteBackward() {
        if selections.all.contains(where: { !$0.isEmpty }) {
            deleteSelections(kind: .deleteBackward)
            return
        }
        var edits: [TextEdit] = []
        for s in selections.all {
            let off = s.head
            guard off > 0 else { continue }
            let c = context(off)
            if c.column == 0 {
                edits.append(TextEdit(range: lineBreakStart(before: off)..<off, text: []))
                continue
            }
            // Delete an empty auto-closed pair.
            if config.autoCloseBrackets, off < buffer.length {
                let prev = buffer.string(in: max(0, off - 1)..<off), next = buffer.string(in: off..<min(buffer.length, off + 1))
                if language.autoClosePairs.contains(where: { $0.0 == prev && $0.1 == next }) {
                    edits.append(TextEdit(range: (off - 1)..<(off + 1), text: []))
                    continue
                }
            }
            // In leading whitespace with spaces: delete back to the previous tab stop.
            let before = c.bytes[0..<c.column]
            if config.insertSpaces, before.allSatisfy({ $0 == 32 }), before.count > 0 {
                let n = (before.count - 1) % config.tabSize + 1
                edits.append(TextEdit(range: (off - n)..<off, text: []))
                continue
            }
            let p = TextUnicode.previousGraphemeBoundary(in: c.bytes, before: c.column)
            edits.append(TextEdit(range: (c.lineStart + p)..<off, text: []))
        }
        transact(dedupe(edits), kind: .deleteBackward)
    }

    public func deleteForward() {
        if selections.all.contains(where: { !$0.isEmpty }) {
            deleteSelections(kind: .deleteForward)
            return
        }
        var edits: [TextEdit] = []
        for s in selections.all {
            let (t, _) = target(of: .right, from: s.head, goal: nil)
            if t > s.head { edits.append(TextEdit(range: s.head..<t, text: [])) }
        }
        transact(dedupe(edits), kind: .deleteForward)
    }

    public func delete(by motion: Motion) {
        if selections.all.contains(where: { !$0.isEmpty }) {
            deleteSelections(kind: .deleteBackward)
            return
        }
        var edits: [TextEdit] = []
        for s in selections.all {
            let (t, _) = target(of: motion, from: s.head, goal: nil)
            let r = min(t, s.head)..<max(t, s.head)
            if !r.isEmpty { edits.append(TextEdit(range: r, text: [])) }
        }
        transact(dedupe(edits), kind: .deleteBackward)
    }

    /// Cmd+Backspace: delete to the start of the line (or the previous line break).
    public func deleteToLineStart() {
        var edits: [TextEdit] = []
        for s in selections.all {
            if !s.isEmpty { edits.append(TextEdit(range: s.range, text: [])); continue }
            let c = context(s.head)
            let start = c.column == 0 ? lineBreakStart(before: s.head) : c.lineStart
            edits.append(TextEdit(range: start..<s.head, text: []))
        }
        transact(dedupe(edits), kind: .deleteBackward)
    }

    /// Ctrl+K: delete to end of line (or the newline if already at the end).
    public func deleteToLineEnd() {
        var edits: [TextEdit] = []
        for s in selections.all {
            if !s.isEmpty { edits.append(TextEdit(range: s.range, text: [])); continue }
            let c = context(s.head)
            let end = c.column >= c.bytes.count
                ? (c.line + 1 < buffer.lineCount ? buffer.lineStart(c.line + 1) : buffer.length)
                : c.lineStart + c.bytes.count
            edits.append(TextEdit(range: s.head..<end, text: []))
        }
        transact(dedupe(edits), kind: .deleteForward)
    }

    func dedupe(_ edits: [TextEdit]) -> [TextEdit] {
        var out: [TextEdit] = []
        for e in edits.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if let last = out.last, e.range.lowerBound < last.range.upperBound {
                out[out.count - 1].range = last.range.lowerBound..<max(last.range.upperBound, e.range.upperBound)
            } else {
                out.append(e)
            }
        }
        return out
    }

    public func deleteSelections(kind: EditKind = .other) {
        transact(selections.all.filter { !$0.isEmpty }.map { TextEdit(range: $0.range, text: []) }, kind: kind)
    }

    /// Cmd+Shift+K
    public func deleteLines() {
        var ranges: [Range<Int>] = []
        var lineSet = IndexSet()
        for s in selections.all { lineSet.insert(integersIn: selectedLineRange(s)) }
        for r in lineSet.rangeView {
            let l0 = r.lowerBound, l1 = r.upperBound - 1
            var lo = buffer.lineStart(l0)
            var hi = l1 + 1 < buffer.lineCount ? buffer.lineStart(l1 + 1) : buffer.length
            if l1 + 1 >= buffer.lineCount && l0 > 0 { lo -= 1; hi = buffer.length }
            ranges.append(lo..<hi)
        }
        let goal = selections.primary.goalColumn
        transact(ranges.map { TextEdit(range: $0, text: []) }, kind: .other)
        setSelections(selections.map { s in
            let c = context(s.head)
            _ = goal
            return Selection(caret: c.lineStart + min(c.bytes.count, c.column))
        })
    }

    /// Cmd+Shift+D: duplicate selected text, or the line if the selection is empty.
    public func duplicate() {
        var edits: [TextEdit] = []
        var lineMode: [Bool] = []
        for s in selections.all {
            if s.isEmpty {
                let l = buffer.line(at: s.head)
                let r = buffer.lineRange(l)
                let text = buffer.bytes(in: r)
                edits.append(TextEdit(range: r.upperBound..<r.upperBound, text: [10] + text))
                lineMode.append(true)
            } else {
                edits.append(TextEdit(range: s.upper..<s.upper, text: buffer.bytes(in: s.range)))
                lineMode.append(false)
            }
        }
        let before = selections
        transact(edits, selections: before, kind: .other)
        // Move carets/selections onto the duplicate.
        var delta = 0
        var newSels: [Selection] = []
        for (i, s) in before.all.enumerated() {
            let added = edits[i].text.count
            if lineMode[i] {
                newSels.append(Selection(caret: s.head + delta + added))
            } else {
                newSels.append(Selection(anchor: s.anchor + delta + added, head: s.head + delta + added))
            }
            delta += added
        }
        setSelections(SelectionSet(newSels))
    }

    /// Ctrl+Cmd+Up/Down: move selected lines.
    public func moveLines(up: Bool) {
        var blocks: [ClosedRange<Int>] = []
        for s in selections.all {
            let r = selectedLineRange(s)
            if let last = blocks.last, r.lowerBound <= last.upperBound + 1 {
                blocks[blocks.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else {
                blocks.append(r)
            }
        }
        if up && blocks.first!.lowerBound == 0 { return }
        if !up && blocks.last!.upperBound >= buffer.lineCount - 1 { return }
        var edits: [TextEdit] = []
        var shift: [Int] = []
        for b in blocks {
            let blockText = (b.lowerBound...b.upperBound).map { buffer.string(in: buffer.lineRange($0)) }.joined(separator: "\n")
            if up {
                let other = b.lowerBound - 1
                let otherText = buffer.string(in: buffer.lineRange(other))
                let lo = buffer.lineStart(other), hi = buffer.lineRange(b.upperBound).upperBound
                edits.append(TextEdit(range: lo..<hi, string: blockText + "\n" + otherText))
                shift.append(-(otherText.utf8.count + 1))
            } else {
                let other = b.upperBound + 1
                let otherText = buffer.string(in: buffer.lineRange(other))
                let lo = buffer.lineStart(b.lowerBound), hi = buffer.lineRange(other).upperBound
                edits.append(TextEdit(range: lo..<hi, string: otherText + "\n" + blockText))
                shift.append(otherText.utf8.count + 1)
            }
        }
        let newSels = selections.map { s in
            let idx = blocks.firstIndex { $0.contains(buffer.line(at: s.lower)) } ?? 0
            return Selection(anchor: s.anchor + shift[idx], head: s.head + shift[idx], goalColumn: s.goalColumn)
        }
        transact(edits, selections: newSels, kind: .other)
    }

    /// Cmd+Enter / Cmd+Shift+Enter
    public func insertLine(above: Bool) {
        var edits: [TextEdit] = []
        var carets: [Int] = []
        var delta = 0
        let sorted = selections.all
        for s in sorted {
            let l = buffer.line(at: s.head)
            let bytes = buffer.lineBytes(l)
            let indent = bytes.prefix { $0 == 32 || $0 == 9 }
            var newIndent = Array(indent)
            let trimmed = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !above && language.indentAfter.contains(where: { trimmed.hasSuffix($0) }) { newIndent += Array(config.indentUnit.utf8) }
            if above {
                let pos = buffer.lineStart(l)
                edits.append(TextEdit(range: pos..<pos, text: newIndent + [10]))
                carets.append(pos + delta + newIndent.count)
            } else {
                let pos = buffer.lineRange(l).upperBound
                edits.append(TextEdit(range: pos..<pos, text: [10] + newIndent))
                carets.append(pos + delta + 1 + newIndent.count)
            }
            delta += newIndent.count + 1
        }
        transact(edits, selections: SelectionSet(carets.map { Selection(caret: $0) }), kind: .other)
    }

    /// Cmd+J
    public func joinLines() {
        var edits: [TextEdit] = []
        for s in selections.all {
            let r = selectedLineRange(s)
            let last = r.lowerBound == r.upperBound ? r.upperBound + 1 : r.upperBound
            guard last < buffer.lineCount else { continue }
            for l in r.lowerBound..<last {
                let end = buffer.lineRange(l).upperBound
                let next = buffer.lineBytes(l + 1)
                let ws = next.prefix { $0 == 32 || $0 == 9 }.count
                let prevBytes = buffer.lineBytes(l)
                let trailing = prevBytes.reversed().prefix { $0 == 32 || $0 == 9 }.count
                let sep: [UInt8] = next.count == ws || prevBytes.count == trailing ? [] : [32]
                edits.append(TextEdit(range: (end - trailing)..<(buffer.lineStart(l + 1) + ws), text: sep))
            }
        }
        transact(dedupe(edits), kind: .other)
    }

    /// Cmd+/: toggle line comments (block comment fallback).
    public func toggleLineComment() {
        guard let token = language.lineComment else {
            // A selection inside one line is wrapped; otherwise whole lines get block comments.
            let partial = selections.all.contains { !$0.isEmpty && buffer.line(at: $0.lower) == buffer.line(at: $0.upper) }
            if partial || language.blockComment == nil { toggleBlockComment() } else { toggleLineBlockComment() }
            return
        }
        let lines = selectedLines
        let nonBlank = lines.filter { !buffer.lineBytes($0).allSatisfy { $0 == 32 || $0 == 9 } }
        guard !nonBlank.isEmpty else {
            replaceSelections(with: Array(repeating: token + " ", count: selections.count))
            return
        }
        let tok = Array(token.utf8)
        let allCommented = nonBlank.allSatisfy { l in
            let b = buffer.lineBytes(l)
            let ws = b.prefix { $0 == 32 || $0 == 9 }.count
            return b.dropFirst(ws).starts(with: tok)
        }
        var edits: [TextEdit] = []
        if allCommented {
            for l in nonBlank {
                let b = buffer.lineBytes(l)
                let s = buffer.lineStart(l)
                let ws = b.prefix { $0 == 32 || $0 == 9 }.count
                var n = tok.count
                if b.count > ws + n && b[ws + n] == 32 { n += 1 }
                edits.append(TextEdit(range: (s + ws)..<(s + ws + n), text: []))
            }
        } else {
            let minIndent = nonBlank.map { l in buffer.lineBytes(l).prefix { $0 == 32 || $0 == 9 }.count }.min() ?? 0
            for l in nonBlank {
                let s = buffer.lineStart(l)
                edits.append(TextEdit(range: (s + minIndent)..<(s + minIndent), text: tok + [32]))
            }
        }
        transact(edits, kind: .other)
    }

    /// Comments each selected line with the block delimiters (`{# line #}`), or uncomments them
    /// when every non-blank line is already wrapped.
    func toggleLineBlockComment() {
        guard let (open, close) = language.blockComment else { return }
        let o = Array(open.utf8), c = Array(close.utf8)
        let isSpace: (UInt8) -> Bool = { $0 == 32 || $0 == 9 || $0 == 13 }
        // (line start, content range within the line) for each non-blank line.
        let lines: [(start: Int, lo: Int, hi: Int, bytes: [UInt8])] = selectedLines.compactMap { l in
            let b = buffer.lineBytes(l)
            guard let lo = b.firstIndex(where: { !isSpace($0) }), let last = b.lastIndex(where: { !isSpace($0) }) else { return nil }
            return (buffer.lineStart(l), lo, last + 1, b)
        }
        guard !lines.isEmpty else { toggleBlockComment(); return }
        let all = lines.allSatisfy { x in
            let t = x.bytes[x.lo..<x.hi]
            return t.count >= o.count + c.count && t.starts(with: o) && t.suffix(c.count).elementsEqual(c)
        }
        var edits: [TextEdit] = []
        for x in lines {
            if all {
                var a = x.lo + o.count, z = x.hi - c.count
                if a < z, x.bytes[a] == 32 { a += 1 }
                if z > a, x.bytes[z - 1] == 32 { z -= 1 }
                edits.append(TextEdit(range: (x.start + x.lo)..<(x.start + x.hi), text: Array(x.bytes[a..<z])))
            } else {
                edits.append(TextEdit(range: (x.start + x.hi)..<(x.start + x.hi), text: [32] + c))
                edits.append(TextEdit(range: (x.start + x.lo)..<(x.start + x.lo), text: o + [32]))
            }
        }
        edits.sort { $0.range.lowerBound < $1.range.lowerBound }
        transact(edits, kind: .other)
    }

    public func toggleBlockComment() {
        guard let (open, close) = language.blockComment ?? language.lineComment.map({ ($0, "") }) else { return }
        var edits: [TextEdit] = []
        var newSels: [Selection] = []
        var delta = 0
        for s in selections.all {
            let text = buffer.string(in: s.range)
            if !close.isEmpty, text.hasPrefix(open), text.hasSuffix(close), text.count >= open.count + close.count {
                let inner = String(text.dropFirst(open.count).dropLast(close.count))
                edits.append(TextEdit(range: s.range, string: inner))
                newSels.append(Selection(anchor: s.lower + delta, head: s.lower + delta + inner.utf8.count))
                delta += inner.utf8.count - s.range.count
            } else {
                let t = open + text + close
                edits.append(TextEdit(range: s.range, string: t))
                if s.isEmpty {
                    newSels.append(Selection(caret: s.lower + delta + open.utf8.count))
                } else {
                    newSels.append(Selection(anchor: s.lower + delta, head: s.lower + delta + t.utf8.count))
                }
                delta += t.utf8.count - s.range.count
            }
        }
        transact(edits, selections: SelectionSet(newSels), kind: .other)
    }

    public enum CaseTransform: Sendable { case upper, lower, title, swap }

    public func transformCase(_ t: CaseTransform) {
        if selections.all.allSatisfy({ $0.isEmpty }) { selectWord() }
        let texts = selections.all.map { s -> String in
            let str = buffer.string(in: s.range)
            switch t {
            case .upper: return str.uppercased()
            case .lower: return str.lowercased()
            case .title: return str.capitalized
            // A case change can produce several characters ("ß" → "SS"), so join strings.
            case .swap: return str.map { $0.isUppercase ? $0.lowercased() : $0.uppercased() }.joined()
            }
        }
        replaceSelections(with: texts, selectInserted: true)
    }

    /// Ctrl+T
    public func transpose() {
        var edits: [TextEdit] = []
        for s in selections.all where s.isEmpty {
            let c = context(s.head)
            guard !c.bytes.isEmpty else { continue }
            let col = c.column >= c.bytes.count ? TextUnicode.previousGraphemeBoundary(in: c.bytes, before: c.bytes.count) : c.column
            guard col > 0 else { continue }
            let p = TextUnicode.previousGraphemeBoundary(in: c.bytes, before: col)
            let n = TextUnicode.nextGraphemeBoundary(in: c.bytes, after: col)
            let a = Array(c.bytes[p..<col]), b = Array(c.bytes[col..<n])
            edits.append(TextEdit(range: (c.lineStart + p)..<(c.lineStart + n), text: b + a))
        }
        transact(edits, kind: .other)
    }

    /// F5: sort selected lines (or the whole document if nothing is selected).
    public func sortLines(caseSensitive: Bool = false, reverse: Bool = false, unique: Bool = false) {
        let multi = selections.all.contains { !$0.isEmpty }
        var ranges: [ClosedRange<Int>] = []
        if multi {
            // Selections sharing a line would otherwise produce overlapping edits that lose or
            // duplicate text: merge them into disjoint line ranges first.
            for r in selections.all.filter({ !$0.isEmpty }).map({ selectedLineRange($0) }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = ranges.last, r.lowerBound <= last.upperBound {
                    ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
                } else {
                    ranges.append(r)
                }
            }
        } else {
            // A trailing newline stays at the end: the empty last line isn't sorted.
            var last = buffer.lineCount - 1
            if last > 0 && buffer.lineRange(last).isEmpty { last -= 1 }
            ranges = [0...last]
        }
        var edits: [TextEdit] = []
        for r in ranges where r.count > 1 {
            // Sort line contents only (without `\r`), so a raw CRLF line keeps its break.
            var lines = r.map { buffer.lineString($0) }
            lines.sort { a, b in caseSensitive ? a < b : a.localizedStandardCompare(b) == .orderedAscending }
            if reverse { lines.reverse() }
            if unique { var seen = Set<String>(); lines = lines.filter { seen.insert($0).inserted } }
            let lo = buffer.lineStart(r.lowerBound)
            let lastStart = buffer.lineStart(r.upperBound)
            let hi = lastStart + buffer.lineBytes(r.upperBound).count
            edits.append(TextEdit(range: lo..<hi, string: lines.joined(separator: lineBreak(near: lo))))
        }
        transact(edits, kind: .other)
    }

    public func trimTrailingWhitespaceEdits() -> [TextEdit] {
        var edits: [TextEdit] = []
        buffer.forEachLine(0..<buffer.lineCount) { _, start, bytes in
            let n = bytes.reversed().prefix { $0 == 32 || $0 == 9 }.count
            if n > 0 { edits.append(TextEdit(range: (start + bytes.count - n)..<(start + bytes.count), text: [])) }
            return true
        }
        // Don't trim where a caret currently sits inside the trailing whitespace.
        return edits.filter { e in !selections.all.contains { $0.isEmpty && e.range.contains($0.head) && $0.head != e.range.lowerBound } }
    }

    /// Edits applied before saving (trailing whitespace, final newline).
    public func prepareForSave() {
        var edits: [TextEdit] = []
        if config.trimTrailingWhitespaceOnSave { edits += trimTrailingWhitespaceEdits() }
        if config.ensureNewlineAtEOF, buffer.length > 0, buffer.byte(at: buffer.length - 1) != 10 {
            edits.append(TextEdit(range: buffer.length..<buffer.length, text: [10]))
        }
        if !edits.isEmpty { transact(edits, kind: .other) }
    }

    // MARK: Clipboard semantics

    public struct ClipboardContent: Sendable {
        public var text: String
        public var pieces: [String]
        public var isLineMode: Bool
        public init(text: String, pieces: [String], isLineMode: Bool) {
            self.text = text
            self.pieces = pieces
            self.isLineMode = isLineMode
        }
    }

    /// Copy: selected text, or whole lines for empty selections (Sublime behaviour).
    public func copyContent() -> ClipboardContent {
        if selections.all.allSatisfy({ $0.isEmpty }) {
            var seen = Set<Int>()
            let pieces = selections.all.compactMap { s -> String? in
                let l = buffer.line(at: s.head)
                guard seen.insert(l).inserted else { return nil }
                return buffer.string(in: buffer.lineRange(l)) + "\n"
            }
            return ClipboardContent(text: pieces.joined(), pieces: pieces, isLineMode: true)
        }
        let pieces = selections.all.filter { !$0.isEmpty }.map { buffer.string(in: $0.range) }
        return ClipboardContent(text: pieces.joined(separator: "\n"), pieces: pieces, isLineMode: false)
    }

    public func cut() -> ClipboardContent {
        let content = copyContent()
        if content.isLineMode {
            var lines = IndexSet()
            for s in selections.all { lines.insert(buffer.line(at: s.head)) }
            let edits = lines.map { l -> TextEdit in
                let lo = buffer.lineStart(l)
                let hi = l + 1 < buffer.lineCount ? buffer.lineStart(l + 1) : buffer.length
                return TextEdit(range: (hi == buffer.length && l > 0 && l + 1 >= buffer.lineCount ? lo - 1 : lo)..<hi, text: [])
            }
            transact(edits, kind: .other)
        } else {
            deleteSelections()
        }
        return content
    }

    /// Paste: distributes pieces across carets when counts match; line-mode pastes above the caret line.
    public func paste(_ content: ClipboardContent) {
        let sels = selections.all
        if content.isLineMode && sels.allSatisfy({ $0.isEmpty }) {
            var edits: [TextEdit] = []
            let distribute = content.pieces.count == sels.count
            for (i, s) in sels.enumerated() {
                let pos = buffer.lineStart(buffer.line(at: s.head))
                edits.append(TextEdit(range: pos..<pos, string: distribute ? content.pieces[i] : content.text))
            }
            transact(edits, kind: .paste)
            return
        }
        var pieces = content.pieces
        if pieces.count != sels.count {
            let lines = content.text.components(separatedBy: "\n")
            pieces = lines.count == sels.count && sels.count > 1 ? lines : Array(repeating: content.text, count: sels.count)
        }
        replaceSelections(with: pieces, kind: .paste)
    }
}
