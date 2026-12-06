import AppKit
import Foundation
import FienBuffer

/// A single replacement in pre-edit byte offsets.
public struct TextEdit: Hashable, Sendable {
    public var range: Range<Int>
    public var text: [UInt8]
    public init(range: Range<Int>, text: [UInt8]) {
        self.range = range
        self.text = text
    }
    public init(range: Range<Int>, string: String) {
        self.init(range: range, text: Array(string.utf8))
    }
}

/// One applied edit, described for incremental consumers (Tree-sitter, LSP, git).
public struct BufferChange: Sendable {
    public let range: Range<Int>        // replaced range in the buffer just before this edit
    public let newLength: Int
    public let start: TextPosition
    public let oldEnd: TextPosition
    public let newEnd: TextPosition
    public let oldText: [UInt8]
    public let newText: [UInt8]
}

/// A batch of edits applied together. `changes` are in application order (descending offsets),
/// each relative to the buffer state produced by the previous change.
public struct EditorChange: Sendable {
    public let oldBuffer: TextBuffer
    public let newBuffer: TextBuffer
    public let changes: [BufferChange]
    public let version: Int
    public let isUndoRedo: Bool
}

public enum EditKind: Equatable, Sendable {
    case typing, deleteBackward, deleteForward, paste, other, indent, external
}

public struct EditorConfig: Sendable, Equatable {
    public var tabSize: Int = 4
    public var insertSpaces: Bool = true
    public var autoCloseBrackets: Bool = true
    public var autoIndent: Bool = true
    public var trimTrailingWhitespaceOnSave: Bool = false
    public var ensureNewlineAtEOF: Bool = true
    public init() {}

    public var indentUnit: String { insertSpaces ? String(repeating: " ", count: tabSize) : "\t" }
}

@MainActor
public final class Editor {
    public private(set) var buffer: TextBuffer
    public private(set) var selections: SelectionSet
    public var language: Language
    public var config: EditorConfig {
        didSet { if config.tabSize != oldValue.tabSize { display.configure(buffer: buffer, wrapWidth: display.wrapWidth, tabSize: config.tabSize) } }
    }
    public let display: DisplayMap
    public private(set) var version: Int = 0
    /// Huge-file mode: no syntax, no LSP, no wrap.
    public var isLargeFile: Bool = false
    public var isReadOnly: Bool = false
    /// Cmd+D started from an empty selection matches whole words only.
    public var wholeWordOccurrenceMode: Bool = false

    // Observers
    private var changeObservers: [UUID: (EditorChange) -> Void] = [:]
    private var selectionObservers: [UUID: () -> Void] = [:]
    var displayObservers: [UUID: () -> Void] = [:]

    // Undo
    struct AppliedBatch {
        var edits: [(range: Range<Int>, oldText: [UInt8], newText: [UInt8])]
    }
    struct UndoGroup {
        var id: Int
        var batches: [AppliedBatch]
        var selectionsBefore: SelectionSet
        var selectionsAfter: SelectionSet
        var kind: EditKind
        var time: Date
        var closed: Bool
    }
    private var undoStack: [UndoGroup] = []
    private var redoStack: [UndoGroup] = []
    private var nextGroupID = 1
    private var savedGroupID: Int = 0
    public var undoLimit = 10_000

    public init(buffer: TextBuffer = TextBuffer(), language: Language = .plainText, config: EditorConfig = EditorConfig()) {
        self.buffer = buffer
        self.selections = SelectionSet(caret: 0)
        self.language = language
        self.config = config
        self.display = DisplayMap(tabSize: config.tabSize)
        display.configure(buffer: buffer, wrapWidth: nil, tabSize: config.tabSize)
    }

    // MARK: Observation

    @discardableResult
    public func observeChanges(_ f: @escaping (EditorChange) -> Void) -> UUID {
        let id = UUID()
        changeObservers[id] = f
        return id
    }

    @discardableResult
    public func observeSelection(_ f: @escaping () -> Void) -> UUID {
        let id = UUID()
        selectionObservers[id] = f
        return id
    }

    /// Folds or wrap layout changed without a text edit.
    @discardableResult
    public func observeDisplay(_ f: @escaping () -> Void) -> UUID {
        let id = UUID()
        displayObservers[id] = f
        return id
    }

    public func removeObserver(_ id: UUID) {
        changeObservers[id] = nil
        selectionObservers[id] = nil
        displayObservers[id] = nil
    }

    // MARK: Dirty tracking

    public var currentGroupID: Int { undoStack.last?.id ?? 0 }
    public var isDirty: Bool { currentGroupID != savedGroupID }
    public func markSaved() { savedGroupID = currentGroupID; closeUndoGroup() }
    /// Marks the document dirty regardless of history (e.g. restored from hot exit).
    public func markDirtyUnknown() { savedGroupID = -1 }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    // MARK: Selection

    public func setSelections(_ s: SelectionSet, closeGroup: Bool = true) {
        let clamped = s.clamped(to: buffer.length)
        guard clamped != selections else { return }
        selections = clamped
        if closeGroup { closeUndoGroup() }
        for o in selectionObservers.values { o() }
    }

    public func setSelection(_ s: Selection) { setSelections(SelectionSet([s])) }

    public func closeUndoGroup() {
        if !undoStack.isEmpty { undoStack[undoStack.count - 1].closed = true }
    }

    // MARK: Replacing content

    /// Replaces the whole buffer (e.g. reload from disk) as an undoable edit.
    public func replaceAll(with newText: String, kind: EditKind = .external) {
        let sel = selections
        transact([TextEdit(range: 0..<buffer.length, string: newText)], selections: sel.clamped(to: newText.utf8.count), kind: kind)
    }

    /// Replaces the buffer without undo history (initial load / hot-exit restore).
    public func resetBuffer(_ b: TextBuffer) {
        let old = buffer
        buffer = b
        undoStack.removeAll()
        redoStack.removeAll()
        savedGroupID = 0
        selections = SelectionSet(caret: 0)
        version += 1
        display.rebuild(b)
        let change = EditorChange(oldBuffer: old, newBuffer: b,
                                  changes: [BufferChange(range: 0..<old.length, newLength: b.length, start: TextPosition(line: 0, column: 0),
                                                         oldEnd: old.position(of: old.length), newEnd: b.position(of: b.length),
                                                         oldText: [], newText: [])],
                                  version: version, isUndoRedo: false)
        for o in changeObservers.values { o(change) }
        for o in selectionObservers.values { o() }
    }

    // MARK: Transactions

    /// Applies non-overlapping edits (pre-edit offsets) atomically.
    /// If `selections` is nil, existing selections are mapped through the edits.
    public func transact(_ edits: [TextEdit], selections newSelections: SelectionSet? = nil, kind: EditKind = .other) {
        guard !isReadOnly else { NSSound.beepIfAvailable(); return }
        // Application order: descending offsets. Ties are broken deterministically so that edits
        // sharing an offset land in the order given: a replacement starting at `p` is applied before
        // insertions at `p` (they end up in front of it), and several insertions at one offset are
        // applied last-first so the first one given ends up first in the text.
        let sorted = edits.enumerated()
            .filter { !($0.element.range.isEmpty && $0.element.text.isEmpty) }
            .sorted { a, b in
                let ra = a.element.range, rb = b.element.range
                if ra.lowerBound != rb.lowerBound { return ra.lowerBound > rb.lowerBound }
                if ra.upperBound != rb.upperBound { return ra.upperBound > rb.upperBound }
                return a.offset > b.offset
            }
            .map(\.element)
        guard !sorted.isEmpty else {
            if let newSelections { setSelections(newSelections) }
            return
        }
        let before = selections
        let mapped = newSelections ?? Editor.mapSelections(selections, through: sorted)
        let applied = apply(sorted, isUndoRedo: false)
        let after = mapped.clamped(to: buffer.length)
        selections = after
        recordUndo(batch: applied, before: before, after: after, kind: kind)
        for o in selectionObservers.values { o() }
    }

    private func apply(_ sortedDescending: [TextEdit], isUndoRedo: Bool) -> AppliedBatch {
        let old = buffer
        var changes: [BufferChange] = []
        changes.reserveCapacity(sortedDescending.count)
        var batch = AppliedBatch(edits: [])
        batch.edits.reserveCapacity(sortedDescending.count)
        for e in sortedDescending {
            let lo = max(0, min(e.range.lowerBound, buffer.length))
            let hi = max(lo, min(e.range.upperBound, buffer.length))
            let oldText = buffer.bytes(in: lo..<hi)
            // One position lookup per edit: the end points follow from the texts themselves.
            let start = buffer.position(of: lo)
            let oldEnd = Editor.position(after: oldText, from: start)
            buffer.replace(lo..<hi, with: e.text)
            let newEnd = Editor.position(after: e.text, from: start)
            changes.append(BufferChange(range: lo..<hi, newLength: e.text.count, start: start, oldEnd: oldEnd, newEnd: newEnd,
                                        oldText: oldText, newText: e.text))
            batch.edits.append((lo..<hi, oldText, e.text))
        }
        version += 1
        let change = EditorChange(oldBuffer: old, newBuffer: buffer, changes: changes, version: version, isUndoRedo: isUndoRedo)
        // Folds and wrap rows are updated per edit (not over the hull of all edits), so carets far
        // apart don't drop every fold between them or re-wrap every line in between.
        display.apply(change)
        for o in changeObservers.values { o(change) }
        return batch
    }

    private func recordUndo(batch: AppliedBatch, before: SelectionSet, after: SelectionSet, kind: EditKind) {
        redoStack.removeAll()
        let now = Date()
        if var last = undoStack.last, !last.closed, last.kind == kind,
           kind == .typing || kind == .deleteBackward || kind == .deleteForward,
           now.timeIntervalSince(last.time) < 2.0,
           last.selectionsAfter.count == before.count,
           zip(last.selectionsAfter.all, before.all).allSatisfy({ $0.head == $1.head }) {
            // Break groups at word boundaries for typing (after a space).
            let typedSpace = kind == .typing && batch.edits.allSatisfy { $0.newText == [32] || $0.newText == [10] }
            last.batches.append(batch)
            last.selectionsAfter = after
            last.time = now
            last.closed = typedSpace
            undoStack[undoStack.count - 1] = last
            return
        }
        closeUndoGroup()
        undoStack.append(UndoGroup(id: nextGroupID, batches: [batch], selectionsBefore: before, selectionsAfter: after,
                                   kind: kind, time: now, closed: !(kind == .typing || kind == .deleteBackward || kind == .deleteForward)))
        nextGroupID += 1
        if undoStack.count > undoLimit { undoStack.removeFirst(undoStack.count - undoLimit) }
    }

    public func undo() {
        guard let group = undoStack.popLast() else { return }
        // Each batch is reverted as one batch (one change notification, like redo).
        for batch in group.batches.reversed() {
            _ = apply(Editor.inverse(of: batch), isUndoRedo: true)
        }
        redoStack.append(group)
        selections = group.selectionsBefore.clamped(to: buffer.length)
        for o in selectionObservers.values { o() }
    }

    public func redo() {
        guard var group = redoStack.popLast() else { return }
        for batch in group.batches {
            _ = apply(batch.edits.map { TextEdit(range: $0.range, text: $0.newText) }, isUndoRedo: true)
        }
        group.closed = true
        undoStack.append(group)
        selections = group.selectionsAfter.clamped(to: buffer.length)
        for o in selectionObservers.values { o() }
    }

    /// Position reached by appending `text` at `start`.
    static func position(after text: [UInt8], from start: TextPosition) -> TextPosition {
        guard let lastNL = text.lastIndex(of: 10) else {
            return TextPosition(line: start.line, column: start.column + text.count)
        }
        var lines = 0
        for b in text where b == 10 { lines += 1 }
        return TextPosition(line: start.line + lines, column: text.count - lastNL - 1)
    }

    /// The edits that revert `batch`, in application order (descending), in post-batch offsets.
    /// `batch.edits` are in application order with pre-batch ranges; an edit's text is shifted in
    /// the result by every edit applied after it (those all lie at or before it).
    static func inverse(of batch: AppliedBatch) -> [TextEdit] {
        let n = batch.edits.count
        var out = [TextEdit](repeating: TextEdit(range: 0..<0, text: []), count: n)
        var shift = 0
        for i in stride(from: n - 1, through: 0, by: -1) {
            let e = batch.edits[i]
            let start = e.range.lowerBound + shift
            out[i] = TextEdit(range: start..<(start + e.newText.count), text: e.oldText)
            shift += e.newText.count - e.range.count
        }
        return out
    }

    // MARK: Offset mapping

    /// Maps an offset through edits given in pre-edit coordinates (any order, non-overlapping).
    public static func map(_ offset: Int, through edits: [TextEdit], stickToEnd: Bool = true) -> Int {
        var delta = 0
        for e in edits {
            let lo = e.range.lowerBound, hi = e.range.upperBound
            let d = e.text.count - (hi - lo)
            if hi < offset || (hi == offset && lo < hi) {
                delta += d
            } else if lo == offset && lo == hi {
                if stickToEnd { delta += d }
            } else if lo < offset && offset < hi {
                return lo + e.text.count + deltaBefore(lo, edits)
            }
        }
        return offset + delta
    }

    private static func deltaBefore(_ pos: Int, _ edits: [TextEdit]) -> Int {
        var d = 0
        for e in edits where e.range.upperBound <= pos && !(e.range.isEmpty && e.range.lowerBound == pos) {
            d += e.text.count - e.range.count
        }
        return d
    }

    public static func mapSelections(_ s: SelectionSet, through edits: [TextEdit]) -> SelectionSet {
        let m = OffsetMapper(edits)
        return s.map { sel in
            if sel.isEmpty {
                return Selection(caret: m.map(sel.head, stickToEnd: true))
            }
            return Selection(anchor: m.map(sel.anchor, stickToEnd: sel.anchor > sel.head),
                             head: m.map(sel.head, stickToEnd: sel.head > sel.anchor))
        }
    }

    // MARK: Convenience accessors

    public func lineBytes(_ line: Int) -> [UInt8] { buffer.lineBytes(line) }
    public func text(in range: Range<Int>) -> String { buffer.string(in: range) }
    public var selectedTexts: [String] { selections.all.map { buffer.string(in: $0.range) } }
}

/// `Editor.map` for many offsets: sorts the edits once and binary-searches each offset
/// (O((e + s) log e) instead of O(e * s)). Same results as `Editor.map`.
struct OffsetMapper {
    private let los: [Int], his: [Int], lens: [Int]
    /// prefix[k] = total length change of the first k edits (ascending order).
    private let prefix: [Int]

    init(_ edits: [TextEdit]) {
        let sorted = edits.sorted {
            $0.range.lowerBound != $1.range.lowerBound ? $0.range.lowerBound < $1.range.lowerBound : $0.range.upperBound < $1.range.upperBound
        }
        los = sorted.map(\.range.lowerBound)
        his = sorted.map(\.range.upperBound)
        lens = sorted.map(\.text.count)
        var p = [0]
        p.reserveCapacity(sorted.count + 1)
        for e in sorted { p.append(p[p.count - 1] + e.text.count - e.range.count) }
        prefix = p
    }

    func map(_ offset: Int, stickToEnd: Bool) -> Int {
        let n = los.count
        // Edits wholly before `offset` form a prefix of the ascending order.
        var a = 0, b = n
        while a < b {
            let m = (a + b) / 2
            if his[m] < offset || (his[m] == offset && los[m] < his[m]) { a = m + 1 } else { b = m }
        }
        var d = prefix[a]
        var i = a
        while i < n && los[i] == offset && his[i] == offset {
            if stickToEnd { d += lens[i] }
            i += 1
        }
        if i < n && los[i] < offset && offset < his[i] {
            // Inside a replaced range: the end of the replacement. Like `Editor.map`, insertions at
            // the range's start aren't counted.
            var j = i
            var before = prefix[i]
            while j > 0 && los[j - 1] == los[i] && his[j - 1] == los[i] { before -= lens[j - 1]; j -= 1 }
            return los[i] + lens[i] + before
        }
        return offset + d
    }
}

extension NSSound {
    @MainActor static func beepIfAvailable() { NSSound.beep() }
}
