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
        let sorted = edits.filter { !($0.range.isEmpty && $0.text.isEmpty) }.sorted { $0.range.lowerBound > $1.range.lowerBound }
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
        var batch = AppliedBatch(edits: [])
        var minLine = Int.max, maxOldLine = 0
        for e in sortedDescending {
            let lo = max(0, min(e.range.lowerBound, buffer.length))
            let hi = max(lo, min(e.range.upperBound, buffer.length))
            let oldText = buffer.bytes(in: lo..<hi)
            let start = buffer.position(of: lo)
            let oldEnd = buffer.position(of: hi)
            buffer.replace(lo..<hi, with: e.text)
            let newEnd = buffer.position(of: lo + e.text.count)
            changes.append(BufferChange(range: lo..<hi, newLength: e.text.count, start: start, oldEnd: oldEnd, newEnd: newEnd,
                                        oldText: oldText, newText: e.text))
            batch.edits.append((lo..<hi, oldText, e.text))
            minLine = min(minLine, start.line)
            if changes.count == 1 { maxOldLine = oldEnd.line }  // highest edit: old coordinates
        }
        version += 1
        // Lines: edits are applied from the bottom up so the overall edited span is
        // [minLine, maxOldLine] in old coordinates and [minLine, maxOldLine + totalDelta] in new.
        let totalDelta = buffer.lineCount - old.lineCount
        display.applyEdit(buffer: buffer, oldStartLine: minLine, oldEndLine: maxOldLine, newEndLine: maxOldLine + totalDelta)
        let change = EditorChange(oldBuffer: old, newBuffer: buffer, changes: changes, version: version, isUndoRedo: isUndoRedo)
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
        for batch in group.batches.reversed() {
            // Inverse of a descending batch, applied in reverse (ascending) order.
            let inverse = batch.edits.reversed().map { TextEdit(range: $0.range.lowerBound..<($0.range.lowerBound + $0.newText.count), text: $0.oldText) }
            for e in inverse { _ = apply([e], isUndoRedo: true) }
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
        s.map { sel in
            if sel.isEmpty {
                let o = map(sel.head, through: edits)
                return Selection(caret: o)
            }
            return Selection(anchor: map(sel.anchor, through: edits, stickToEnd: sel.anchor > sel.head),
                             head: map(sel.head, through: edits, stickToEnd: sel.head > sel.anchor))
        }
    }

    // MARK: Convenience accessors

    public func lineBytes(_ line: Int) -> [UInt8] { buffer.lineBytes(line) }
    public func text(in range: Range<Int>) -> String { buffer.string(in: range) }
    public var selectedTexts: [String] { selections.all.map { buffer.string(in: $0.range) } }
}

extension NSSound {
    @MainActor static func beepIfAvailable() { NSSound.beep() }
}
