import Foundation
import FienBuffer
import FienEditor
import FienLSP

/// The outcome of applying a completion: where the snippet tab stops ended up (for snippet navigation).
public struct AppliedCompletion: Sendable, Equatable {
    /// Tab stops of the primary insertion in post-edit buffer byte offsets, ordered for navigation
    /// (`$1`, `$2`, ..., `$0` last). Empty for non-snippet completions.
    public var tabStops: [[Range<Int>]]
    /// The primary inserted text's range in the post-edit buffer.
    public var insertedRange: Range<Int>
}

public enum CompletionApplier {
    /// Applies an item to the editor as one undoable transaction: textEdit (insert vs replace range, converting LSP
    /// positions with `encoding`) or insertText/label replacing buffer[anchor..<caret]; snippets expanded via
    /// SnippetParser to plain text with the caret placed at the first tabstop ($1 or $0), selecting the first
    /// placeholder's text if it has one; additionalTextEdits applied in the same transaction; plain completions are
    /// mirrored to secondary carets that have the same prefix text.
    @MainActor public static func apply(_ item: CompletionItem, to editor: Editor, anchor: Int, encoding: PositionEncoding) {
        apply(item, to: editor, anchor: anchor, encoding: encoding, preferReplace: false)
    }

    /// Variant that reports the resulting tab stops. `preferReplace` picks the `replace` range of an
    /// InsertReplaceEdit (overwriting the rest of the word after the caret) instead of `insert`.
    @MainActor @discardableResult
    public static func apply(_ item: CompletionItem, to editor: Editor, anchor: Int, encoding: PositionEncoding,
                             preferReplace: Bool) -> AppliedCompletion? {
        let buffer = editor.buffer
        let primarySel = editor.selections.primary
        let caret = primarySel.upper

        // 1. Primary range + raw text.
        var range: Range<Int>
        var mirrorable: (before: Int, after: Int)?   // relative to caret, for secondary carets
        if let te = item.textEdit {
            let r = byteRange(te.range(preferReplace: preferReplace), in: buffer, encoding: encoding)
            var lo = r.lowerBound, hi = r.upperBound
            // The server computed the range when the request was sent; the user may have typed since.
            if lo <= caret, hi < caret, buffer.line(at: lo) == buffer.line(at: caret) { hi = caret }
            if primarySel.lower < primarySel.upper, lo <= primarySel.lower, hi < primarySel.upper { hi = primarySel.upper }
            lo = min(lo, hi)
            range = lo..<hi
            if lo <= caret, hi >= caret, buffer.line(at: lo) == buffer.line(at: hi) {
                mirrorable = (caret - lo, hi - caret)
            }
        } else {
            let lo = max(0, min(anchor, caret))
            range = lo..<caret
            if primarySel.lower < lo { range = primarySel.lower..<caret }
            mirrorable = (caret - range.lowerBound, 0)
        }
        let rawText = item.textEdit?.newText ?? item.insertText ?? item.label

        // 2. Expand snippet / adjust indentation.
        var text: [UInt8]
        var stops: [[Range<Int>]] = []
        if item.isSnippet {
            let parsed = SnippetParser.parse(rawText, variables: [:])
            text = Array(parsed.text.utf8)
            stops = parsed.tabStops.map(\.ranges)
            // A snippet whose only stop is the implicit/explicit empty `$0` at the end is effectively plain.
            if stops.count == 1, stops[0] == [text.count..<text.count] { stops = [] }
        } else {
            text = Array(rawText.utf8)
        }
        let adjustIndent = item.insertTextMode != 1
        if adjustIndent, text.contains(10) {
            let indent = leadingWhitespace(ofLineAt: range.lowerBound, in: buffer)
            if !indent.isEmpty { (text, stops) = reindent(text, stops: stops, indent: indent) }
        }

        // 3. Collect edits.
        struct Pending { var range: Range<Int>; var text: [UInt8]; var isInsertion: Bool }
        var pending: [Pending] = [Pending(range: range, text: text, isInsertion: true)]

        // Mirror to secondary carets.
        if let m = mirrorable, editor.selections.count > 1 {
            let prefix = buffer.bytes(in: (caret - m.before)..<caret)
            let suffix = buffer.bytes(in: caret..<(caret + m.after))
            for (i, sel) in editor.selections.all.enumerated() where i != editor.selections.primaryIndex {
                guard sel.isEmpty else { continue }
                let c = sel.head
                let lo = c - m.before, hi = c + m.after
                guard lo >= 0, hi <= buffer.length else { continue }
                guard buffer.bytes(in: lo..<c) == prefix, buffer.bytes(in: c..<hi) == suffix else { continue }
                guard buffer.line(at: lo) == buffer.line(at: hi) else { continue }
                let r = lo..<hi
                if pending.contains(where: { overlaps($0.range, r) }) { continue }
                pending.append(Pending(range: r, text: text, isInsertion: true))
            }
        }

        // Additional edits (e.g. auto-imports). Skip any that collide with an insertion.
        for e in item.additionalTextEdits ?? [] {
            let r = byteRange(e.range, in: buffer, encoding: encoding)
            if pending.contains(where: { overlaps($0.range, r) }) { continue }
            pending.append(Pending(range: r, text: Array(e.newText.utf8), isInsertion: false))
        }

        // 4. Compute post-edit selections.
        func finalStart(of p: Pending) -> Int {
            var d = 0
            // Pending edits never overlap (two empty ranges at one point count as overlapping), so q precedes p
            // exactly when it ends at or before p's start.
            for q in pending where q.range != p.range && q.range.upperBound <= p.range.lowerBound {
                d += q.text.count - q.range.count
            }
            return p.range.lowerBound + d
        }

        var selections: [Selection] = []
        var primaryIndex = 0
        var result: AppliedCompletion?
        for (i, p) in pending.enumerated() where p.isInsertion {
            let start = finalStart(of: p)
            let sel: Selection
            if let first = stops.first?.first {
                sel = Selection(anchor: start + first.lowerBound, head: start + first.upperBound)
            } else {
                sel = Selection(caret: start + p.text.count)
            }
            if i == 0 {
                primaryIndex = selections.count
                result = AppliedCompletion(tabStops: stops.map { $0.map { (start + $0.lowerBound)..<(start + $0.upperBound) } },
                                           insertedRange: start..<(start + p.text.count))
            }
            selections.append(sel)
        }

        // Selections not touched by the completion are mapped through the edits.
        let editorEdits = pending.map { FienEditor.TextEdit(range: $0.range, text: $0.text) }
        let insertionRanges = Set(pending.filter(\.isInsertion).map(\.range))
        for (i, sel) in editor.selections.all.enumerated() where i != editor.selections.primaryIndex {
            let touched = insertionRanges.contains { $0.lowerBound <= sel.lower && sel.upper <= $0.upperBound }
            if touched { continue }
            let mapped = Editor.mapSelections(SelectionSet([sel]), through: editorEdits).primary
            selections.append(mapped)
        }

        let primarySelection = selections[primaryIndex]
        var set = SelectionSet(selections)
        if let idx = set.all.firstIndex(of: primarySelection) { set = SelectionSet(set.all, primary: idx) }
        editor.transact(editorEdits, selections: set, kind: .other)
        return result
    }

    // MARK: Helpers

    /// Converts an LSP range to buffer byte offsets using the negotiated encoding.
    public static func byteRange(_ r: LSPRange, in buffer: TextBuffer, encoding: PositionEncoding) -> Range<Int> {
        let a = byteOffset(r.start, in: buffer, encoding: encoding)
        let b = byteOffset(r.end, in: buffer, encoding: encoding)
        return min(a, b)..<max(a, b)
    }

    public static func byteOffset(_ p: Position, in buffer: TextBuffer, encoding: PositionEncoding) -> Int {
        if p.line < 0 { return 0 }
        if p.line >= buffer.lineCount { return buffer.length }
        let lineBytes = buffer.lineBytes(p.line)
        let col = PositionConverter.utf8Column(of: p, lineText: lineBytes, encoding: encoding)
        return buffer.lineStart(p.line) + col
    }

    static func overlaps(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        if a.isEmpty && b.isEmpty { return a.lowerBound == b.lowerBound }
        if a.isEmpty { return b.lowerBound < a.lowerBound && a.lowerBound < b.upperBound }
        if b.isEmpty { return a.lowerBound < b.lowerBound && b.lowerBound < a.upperBound }
        return a.overlaps(b)
    }

    static func leadingWhitespace(ofLineAt offset: Int, in buffer: TextBuffer) -> [UInt8] {
        let line = buffer.lineBytes(buffer.line(at: offset))
        return Array(line.prefix { $0 == 32 || $0 == 9 })
    }

    /// Inserts `indent` after every newline in `text`, shifting tab stop ranges accordingly.
    static func reindent(_ text: [UInt8], stops: [[Range<Int>]], indent: [UInt8]) -> ([UInt8], [[Range<Int>]]) {
        var out: [UInt8] = []
        out.reserveCapacity(text.count + indent.count * 4)
        var newlinePositions: [Int] = []   // original offsets of newlines
        for (i, b) in text.enumerated() {
            out.append(b)
            if b == 10 {
                newlinePositions.append(i)
                out.append(contentsOf: indent)
            }
        }
        func map(_ o: Int) -> Int {
            // Number of newlines strictly before offset o (a newline at o-1 shifts o).
            var n = 0
            for p in newlinePositions where p < o { n += 1 }
            return o + n * indent.count
        }
        let mapped = stops.map { $0.map { map($0.lowerBound)..<map($0.upperBound) } }
        return (out, mapped)
    }
}
