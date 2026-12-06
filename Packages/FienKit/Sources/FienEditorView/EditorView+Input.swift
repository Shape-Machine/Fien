import AppKit
import FienBuffer
import FienEditor

extension EditorView: @preconcurrency NSTextInputClient {
    public override func keyDown(with event: NSEvent) {
        NSCursor.setHiddenUntilMouseMoves(true)
        if !hasMarkedText(), let handler = keyHandler, handler(event) { return }
        interpretKeyEvents([event])
    }

    public override func flagsChanged(with event: NSEvent) {
        isCommandHeld = event.modifierFlags.contains(.command)
        super.flagsChanged(with: event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        // Let our keymap see Cmd-combos first so they can override menu items when bound.
        if !hasMarkedText(), event.type == .keyDown, let handler = keyHandler, handler(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Coordinate space for IME
    //
    // NSTextInputClient offsets are UTF-16 offsets relative to the start of a text window around
    // the primary selection / marked range: from the start of its line, but at most
    // `inputWindowRadius` bytes before it, through the end of its last line, at most
    // `inputWindowRadius` bytes after it. Anchoring on the caret (not the line start) keeps
    // press-and-hold accents and IME replacement ranges exact on very long lines. Every method
    // uses the same window; ranges outside it are ignored rather than clamped.

    static let inputWindowRadius = 128 * 1024

    struct InputWindow {
        /// Buffer byte offset of `bytes[0]`.
        let start: Int
        let bytes: [UInt8]
        let utf16Count: Int
        var end: Int { start + bytes.count }

        /// UTF-16 offset of buffer byte `offset`, or nil outside the window.
        func u16(fromByte offset: Int) -> Int? {
            guard offset >= start, offset <= end else { return nil }
            return TextUnicode.utf16Offset(ofByte: offset - start, in: bytes)
        }

        /// UTF-16 offset of `offset`, clamped into the window (for ranges that must be answered).
        func clampedU16(fromByte offset: Int) -> Int {
            TextUnicode.utf16Offset(ofByte: min(max(offset, start), end) - start, in: bytes)
        }

        /// Buffer byte offset of window UTF-16 offset `u`, or nil outside the window.
        func byteOffset(fromU16 u: Int) -> Int? {
            guard u >= 0, u <= utf16Count else { return nil }
            return start + TextUnicode.byteOffset(ofUTF16: u, in: bytes)
        }

        /// Buffer byte range of a window UTF-16 range, or nil if it isn't entirely inside.
        func byteRange(_ r: NSRange) -> Range<Int>? {
            guard r.location != NSNotFound, r.length >= 0,
                  let lo = byteOffset(fromU16: r.location),
                  let hi = byteOffset(fromU16: r.location + r.length), lo <= hi else { return nil }
            return lo..<hi
        }
    }

    func inputWindow() -> InputWindow {
        let buf = editor.buffer
        let sel = editor.selections.primary
        let anchorLo = min(markedBytes?.lowerBound ?? sel.lower, buf.length)
        let anchorHi = min(max(sel.upper, markedBytes?.upperBound ?? 0, anchorLo), buf.length)
        let radius = Self.inputWindowRadius
        var start = max(buf.lineStart(buf.line(at: anchorLo)), anchorLo - radius)
        // Never start inside a UTF-8 sequence.
        while start < anchorLo, let b = buf.byte(at: start), b & 0xC0 == 0x80 { start += 1 }
        let lineEnd = buf.lineRange(buf.line(at: anchorHi)).upperBound
        var end = max(anchorHi, min(lineEnd, anchorHi + radius))
        while end > anchorHi, end < buf.length, let b = buf.byte(at: end), b & 0xC0 == 0x80 { end -= 1 }
        let bytes = buf.bytes(in: start..<max(start, end))
        return InputWindow(start: start, bytes: bytes,
                           utf16Count: TextUnicode.utf16Offset(ofByte: bytes.count, in: bytes))
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if let mr = markedBytes {
            applyingMarked = true
            editor.transact([TextEdit(range: mr, string: text)], selections: SelectionSet(caret: mr.lowerBound + text.utf8.count), kind: .typing)
            applyingMarked = false
            markedBytes = nil
            onTextTyped?(text)
            return
        }
        if replacementRange.location != NSNotFound, let r = inputWindow().byteRange(replacementRange) {
            let lo = r.lowerBound, hi = r.upperBound
            editor.transact([TextEdit(range: lo..<hi, string: text)], selections: SelectionSet(caret: lo + text.utf8.count), kind: .typing)
            onTextTyped?(text)
            return
        }
        guard !text.isEmpty else { return }
        // Control characters arriving here are handled through doCommand.
        if text.unicodeScalars.count == 1, let s = text.unicodeScalars.first, s.value < 0x20 { return }
        editor.wholeWordOccurrenceMode = false
        editor.insertText(text)
        onTextTyped?(text)
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        let range: Range<Int>
        if let mr = markedBytes {
            range = mr
        } else if replacementRange.location != NSNotFound, let r = inputWindow().byteRange(replacementRange) {
            range = r
        } else {
            // IME composes at the primary selection only.
            if editor.selections.count > 1 { editor.setSelections(editor.selections.single) }
            range = editor.selections.primary.range
        }
        let bytes = Array(text.utf8)
        let selByte = TextUnicode.byteOffset(ofUTF16: selectedRange.location, in: bytes)
        applyingMarked = true
        editor.transact([TextEdit(range: range, text: bytes)], selections: SelectionSet(caret: range.lowerBound + selByte), kind: .typing)
        applyingMarked = false
        markedBytes = text.isEmpty ? nil : range.lowerBound..<(range.lowerBound + bytes.count)
        needsDisplay = true
    }

    public func unmarkText() {
        markedBytes = nil
        needsDisplay = true
    }

    public func selectedRange() -> NSRange {
        let w = inputWindow()
        let s = editor.selections.primary
        let lo = w.clampedU16(fromByte: s.lower), hi = w.clampedU16(fromByte: s.upper)
        return NSRange(location: lo, length: max(0, hi - lo))
    }

    public func markedRange() -> NSRange {
        guard let mr = markedBytes else { return NSRange(location: NSNotFound, length: 0) }
        let w = inputWindow()
        let lo = w.clampedU16(fromByte: mr.lowerBound), hi = w.clampedU16(fromByte: mr.upperBound)
        return NSRange(location: lo, length: max(0, hi - lo))
    }

    public func hasMarkedText() -> Bool { markedBytes != nil }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let w = inputWindow()
        let s = String(decoding: w.bytes, as: UTF8.self) as NSString
        let loc = max(0, min(range.location, s.length))
        let len = max(0, min(range.length, s.length - loc))
        actualRange?.pointee = NSRange(location: loc, length: len)
        return NSAttributedString(string: s.substring(with: NSRange(location: loc, length: len)), attributes: [.font: metrics.font])
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [.underlineStyle, .underlineColor] }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let offset = range.location == NSNotFound
            ? editor.selections.primary.head
            : (inputWindow().byteOffset(fromU16: range.location) ?? editor.selections.primary.head)
        actualRange?.pointee = range
        var r = caretRect(for: offset)
        r.size.width = max(1, r.width)
        let inWindow = convert(r, to: nil)
        return window?.convertToScreen(inWindow) ?? inWindow
    }

    public func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return NSNotFound }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        let off = offset(at: local)
        return inputWindow().u16(fromByte: off) ?? NSNotFound
    }

    public override func doCommand(by selector: Selector) {
        let e = editor
        let page = pageRows
        e.wholeWordOccurrenceMode = false
        switch selector {
        case #selector(moveLeft(_:)), #selector(moveBackward(_:)): e.move(.left, extend: false)
        case #selector(moveRight(_:)), #selector(moveForward(_:)): e.move(.right, extend: false)
        case #selector(moveUp(_:)): e.move(.up, extend: false)
        case #selector(moveDown(_:)): e.move(.down, extend: false)
        case #selector(moveLeftAndModifySelection(_:)), #selector(moveBackwardAndModifySelection(_:)): e.move(.left, extend: true)
        case #selector(moveRightAndModifySelection(_:)), #selector(moveForwardAndModifySelection(_:)): e.move(.right, extend: true)
        case #selector(moveUpAndModifySelection(_:)): e.move(.up, extend: true)
        case #selector(moveDownAndModifySelection(_:)): e.move(.down, extend: true)
        case #selector(moveWordLeft(_:)), #selector(moveWordBackward(_:)): e.move(.wordLeft, extend: false)
        case #selector(moveWordRight(_:)), #selector(moveWordForward(_:)): e.move(.wordRight, extend: false)
        case #selector(moveWordLeftAndModifySelection(_:)), #selector(moveWordBackwardAndModifySelection(_:)): e.move(.wordLeft, extend: true)
        case #selector(moveWordRightAndModifySelection(_:)), #selector(moveWordForwardAndModifySelection(_:)): e.move(.wordRight, extend: true)
        case #selector(moveToBeginningOfLine(_:)), #selector(moveToLeftEndOfLine(_:)): e.move(.lineStart, extend: false)
        case #selector(moveToEndOfLine(_:)), #selector(moveToRightEndOfLine(_:)): e.move(.lineEnd, extend: false)
        case #selector(moveToBeginningOfLineAndModifySelection(_:)), #selector(moveToLeftEndOfLineAndModifySelection(_:)): e.move(.lineStart, extend: true)
        case #selector(moveToEndOfLineAndModifySelection(_:)), #selector(moveToRightEndOfLineAndModifySelection(_:)): e.move(.lineEnd, extend: true)
        case #selector(moveToBeginningOfParagraph(_:)): e.move(.lineStart, extend: false)
        case #selector(moveToEndOfParagraph(_:)): e.move(.lineEnd, extend: false)
        case #selector(moveToBeginningOfParagraphAndModifySelection(_:)): e.move(.lineStart, extend: true)
        case #selector(moveToEndOfParagraphAndModifySelection(_:)): e.move(.lineEnd, extend: true)
        case #selector(moveParagraphBackwardAndModifySelection(_:)): e.move(.paragraphUp, extend: true)
        case #selector(moveParagraphForwardAndModifySelection(_:)): e.move(.paragraphDown, extend: true)
        case #selector(moveToBeginningOfDocument(_:)): e.move(.documentStart, extend: false)
        case #selector(moveToEndOfDocument(_:)): e.move(.documentEnd, extend: false)
        case #selector(moveToBeginningOfDocumentAndModifySelection(_:)): e.move(.documentStart, extend: true)
        case #selector(moveToEndOfDocumentAndModifySelection(_:)): e.move(.documentEnd, extend: true)
        case #selector(pageUp(_:)): e.move(.pageUp(rows: page), extend: false)
        case #selector(pageDown(_:)): e.move(.pageDown(rows: page), extend: false)
        case #selector(pageUpAndModifySelection(_:)): e.move(.pageUp(rows: page), extend: true)
        case #selector(pageDownAndModifySelection(_:)): e.move(.pageDown(rows: page), extend: true)
        case #selector(scrollPageUp(_:)): scrollBy(rows: -page)
        case #selector(scrollPageDown(_:)): scrollBy(rows: page)
        case #selector(scrollToBeginningOfDocument(_:)): scrollY = 0; clampScroll(); updateScrollers(); needsDisplay = true
        case #selector(scrollToEndOfDocument(_:)): scrollY = maxScrollY; updateScrollers(); needsDisplay = true
        case #selector(scrollLineUp(_:)): scrollBy(rows: -1)
        case #selector(scrollLineDown(_:)): scrollBy(rows: 1)
        case #selector(centerSelectionInVisibleArea(_:)): scrollToCaret(center: true)
        case #selector(deleteBackward(_:)), #selector(deleteBackwardByDecomposingPreviousCharacter(_:)): e.deleteBackward()
        case #selector(deleteForward(_:)): e.deleteForward()
        case #selector(deleteWordBackward(_:)): e.delete(by: .wordLeft)
        case #selector(deleteWordForward(_:)): e.delete(by: .wordRight)
        case #selector(deleteToBeginningOfLine(_:)), #selector(deleteToBeginningOfParagraph(_:)): e.deleteToLineStart()
        case #selector(deleteToEndOfLine(_:)), #selector(deleteToEndOfParagraph(_:)): e.deleteToLineEnd()
        case #selector(insertNewline(_:)), #selector(insertLineBreak(_:)), #selector(insertNewlineIgnoringFieldEditor(_:)):
            e.insertNewline()
            onTextTyped?("\n")
        case #selector(insertTab(_:)), #selector(insertTabIgnoringFieldEditor(_:)): e.insertTab()
        case #selector(insertBacktab(_:)): e.outdentLines()
        case #selector(cancelOperation(_:)):
            if onEscape?() == true { return }
            e.singleSelection()
        case #selector(transpose(_:)): e.transpose()
        case #selector(selectAll(_:)): e.selectAll()
        case #selector(uppercaseWord(_:)): e.transformCase(.upper)
        case #selector(lowercaseWord(_:)): e.transformCase(.lower)
        case #selector(capitalizeWord(_:)): e.transformCase(.title)
        default:
            if responds(to: selector) { perform(selector, with: nil) } else { NSSound.beep() }
        }
    }

    func scrollBy(rows: Int) {
        scrollY += CGFloat(rows) * lineHeight
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onViewportChange?()
    }

    // MARK: Standard edit actions (menus)

    @objc public func copy(_ sender: Any?) {
        let c = editor.copyContent()
        writeClipboard(c)
    }

    @objc public func cut(_ sender: Any?) {
        writeClipboard(editor.cut())
    }

    @objc public func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        guard let text = pb.string(forType: .string) else { return }
        var content = Editor.ClipboardContent(text: text, pieces: [text], isLineMode: false)
        if let meta = pb.data(forType: EditorView.clipboardMetaType),
           let obj = try? JSONSerialization.jsonObject(with: meta) as? [String: Any],
           let pieces = obj["pieces"] as? [String], pieces.joined(separator: (obj["lineMode"] as? Bool ?? false) ? "" : "\n") == text {
            content = Editor.ClipboardContent(text: text, pieces: pieces, isLineMode: obj["lineMode"] as? Bool ?? false)
        }
        editor.paste(content)
    }

    @objc public func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    static let clipboardMetaType = NSPasteboard.PasteboardType("dev.fien.clipboard-meta")

    func writeClipboard(_ c: Editor.ClipboardContent) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(c.text, forType: .string)
        if let data = try? JSONSerialization.data(withJSONObject: ["pieces": c.pieces, "lineMode": c.isLineMode]) {
            pb.setData(data, forType: EditorView.clipboardMetaType)
        }
    }

    @objc public func undo(_ sender: Any?) { editor.undo() }
    @objc public func redo(_ sender: Any?) { editor.redo() }
    @objc public override func selectAll(_ sender: Any?) { editor.selectAll() }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): return editor.canUndo
        case #selector(redo(_:)): return editor.canRedo
        case #selector(cut(_:)), #selector(paste(_:)): return !editor.isReadOnly
        default: return true
        }
    }
}
