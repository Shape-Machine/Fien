import AppKit
import FienBuffer
import FienEditor

extension EditorView {
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = trackingArea { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        trackingArea = t
    }

    public override func cursorUpdate(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if p.x < gutterWidth { NSCursor.arrow.set() } else { NSCursor.iBeam.set() }
    }

    public override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let inGutter = p.x < gutterWidth
        if inGutter != gutterHover {
            gutterHover = inGutter
            setNeedsDisplay(NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height))
        }
        let hand = !inGutter && (foldPlaceholder(at: p) != nil || markdownCheckbox(at: p) != nil
            || (event.modifierFlags.contains(.command) && markdownLink(at: p) != nil))
        (inGutter ? NSCursor.arrow : (hand ? NSCursor.pointingHand : NSCursor.iBeam)).set()
        scheduleHover(at: p)
    }

    public override func mouseExited(with event: NSEvent) {
        if gutterHover {
            gutterHover = false
            setNeedsDisplay(NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height))
        }
        hoverTimer?.invalidate()
        lastHoverOffset = nil
    }

    func scheduleHover(at p: NSPoint) {
        hoverTimer?.invalidate()
        guard p.x >= gutterWidth, onHover != nil else { return }
        let off = offset(at: p)
        // Only hover over actual text (not past the line end).
        let line = editor.buffer.line(at: off)
        let lineEnd = editor.buffer.lineRange(line).upperBound
        if off >= lineEnd && caretRect(for: lineEnd).maxX < p.x - metrics.charWidth { onHoverEnd?(); lastHoverOffset = nil; return }
        if let last = lastHoverOffset, editor.wordRange(at: last) == editor.wordRange(at: off) { return }
        onHoverEnd?()
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastHoverOffset = off
                let r = self.caretRect(for: off)
                self.onHover?(off, r)
            }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onHoverEnd?()
        hoverTimer?.invalidate()
        if hasMarkedText() { inputContext?.discardMarkedText(); unmarkText() }
        let p = convert(event.locationInWindow, from: nil)
        let flags = event.modifierFlags
        editor.wholeWordOccurrenceMode = false

        // Gutter: fold toggles and line selection.
        if p.x < gutterWidth {
            let off = offset(at: NSPoint(x: gutterWidth + 1, y: p.y))
            let line = editor.buffer.line(at: off)
            if p.x >= gutterWidth - 22, display.fold(atHeader: line) != nil || editor.isFoldable(line: line) {
                editor.toggleFold(line: line)
                return
            }
            let s = editor.buffer.lineStart(line)
            let e = line + 1 < editor.buffer.lineCount ? editor.buffer.lineStart(line + 1) : editor.buffer.length
            if flags.contains(.shift) {
                let a = editor.selections.primary.anchor
                editor.setSelections(SelectionSet([Selection(anchor: a, head: e > a ? e : s)]))
            } else {
                editor.setSelections(SelectionSet([Selection(anchor: s, head: e)]))
            }
            dragState = DragState(mode: .line, anchorRange: s..<e, columnAnchor: (line, 0), baseSelections: nil, lastPoint: p)
            return
        }

        // Clicking a fold's "⋯" placeholder unfolds it, with the caret at the end of the header line.
        if !flags.contains(.shift) && !flags.contains(.option), let f = foldPlaceholder(at: p) {
            editor.toggleFold(line: f.header)
            setSelection(Selection(caret: editor.buffer.lineRange(f.header).upperBound), adding: nil)
            return
        }

        // Live preview: clicking a task checkbox toggles it; Cmd-clicking a link opens it.
        if isMarkdownLive && event.clickCount == 1 && !flags.contains(.shift) && !flags.contains(.option) {
            if !flags.contains(.command), let box = markdownCheckbox(at: p) {
                toggleMarkdownTask(box)
                return
            }
            if flags.contains(.command), let link = markdownLink(at: p) {
                openMarkdownLink(link.url)
                return
            }
        }

        let off = offset(at: p)
        if flags.contains(.command) && flags.contains(.option) {
            onGotoDefinition?(off)
            return
        }
        if flags.contains(.option) {
            let lc = lineAndColumn(at: p)
            dragState = DragState(mode: .column, anchorRange: off..<off, columnAnchor: lc, baseSelections: flags.contains(.command) ? editor.selections : nil, lastPoint: p)
            editor.setColumnSelection(from: lc, to: lc)
            return
        }
        let base: SelectionSet? = flags.contains(.command) ? editor.selections : nil
        switch event.clickCount {
        case 2:
            let r = editor.wordRange(at: off)
            let range = r.isEmpty ? off..<min(editor.buffer.length, off + 1) : r
            setSelection(Selection(anchor: range.lowerBound, head: range.upperBound), adding: base)
            dragState = DragState(mode: .word, anchorRange: range, columnAnchor: (0, 0), baseSelections: base, lastPoint: p)
        case 3...:
            let line = editor.buffer.line(at: off)
            let s = editor.buffer.lineStart(line)
            let e = line + 1 < editor.buffer.lineCount ? editor.buffer.lineStart(line + 1) : editor.buffer.length
            setSelection(Selection(anchor: s, head: e), adding: base)
            dragState = DragState(mode: .line, anchorRange: s..<e, columnAnchor: (0, 0), baseSelections: base, lastPoint: p)
        default:
            if flags.contains(.shift) {
                var all = editor.selections.all
                let i = editor.selections.primaryIndex
                all[i] = Selection(anchor: all[i].anchor, head: off)
                editor.setSelections(SelectionSet(all, primary: i))
                dragState = DragState(mode: .caret, anchorRange: all[i].anchor..<all[i].anchor, columnAnchor: (0, 0), baseSelections: nil, lastPoint: p)
            } else {
                if let base, base.all.contains(where: { $0.isEmpty && $0.head == off }) && base.count > 1 {
                    // Cmd-click on an existing caret removes it.
                    editor.setSelections(SelectionSet(base.all.filter { !($0.isEmpty && $0.head == off) }))
                    return
                }
                setSelection(Selection(caret: off), adding: base)
                dragState = DragState(mode: .caret, anchorRange: off..<off, columnAnchor: (0, 0), baseSelections: base, lastPoint: p)
            }
        }
    }

    func setSelection(_ s: Selection, adding base: SelectionSet?) {
        if let base { editor.setSelections(base.adding(s)) } else { editor.setSelections(SelectionSet([s])) }
    }

    public override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        dragState?.lastPoint = p
        updateDrag(to: p)
        // Autoscroll when dragging outside the view.
        if p.y < 0 || p.y > bounds.height || p.x < gutterWidth || p.x > bounds.width {
            if autoscrollTimer == nil {
                autoscrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.autoscrollTick() }
                }
            }
        } else {
            autoscrollTimer?.invalidate()
            autoscrollTimer = nil
        }
    }

    func autoscrollTick() {
        guard let p = dragState?.lastPoint else { return }
        var dy: CGFloat = 0
        if p.y < 0 { dy = p.y } else if p.y > bounds.height { dy = p.y - bounds.height }
        var dx: CGFloat = 0
        if !style.wordWrap {
            if p.x < gutterWidth { dx = p.x - gutterWidth } else if p.x > bounds.width { dx = p.x - bounds.width }
        }
        scrollY += dy * 0.4
        scrollX += dx * 0.4
        clampScroll()
        updateScrollers()
        updateDrag(to: p)
        needsDisplay = true
    }

    func updateDrag(to p: NSPoint) {
        guard let d = dragState else { return }
        suppressAutoScroll = true
        defer { suppressAutoScroll = false }
        let clamped = NSPoint(x: max(gutterWidth, min(bounds.width, p.x)), y: max(0, min(bounds.height - 1, p.y)))
        let pt = NSPoint(x: clamped.x, y: p.y < 0 ? 0 : (p.y > bounds.height ? bounds.height - 1 : clamped.y))
        let off = offset(at: pt)
        let selection: Selection
        switch d.mode {
        case .caret:
            selection = Selection(anchor: d.anchorRange.lowerBound, head: off)
        case .word:
            let r = editor.wordRange(at: off)
            let wr = r.isEmpty ? off..<off : r
            if wr.lowerBound < d.anchorRange.lowerBound {
                selection = Selection(anchor: d.anchorRange.upperBound, head: wr.lowerBound)
            } else {
                selection = Selection(anchor: d.anchorRange.lowerBound, head: max(wr.upperBound, d.anchorRange.upperBound))
            }
        case .line:
            let line = editor.buffer.line(at: off)
            let s = editor.buffer.lineStart(line)
            let e = line + 1 < editor.buffer.lineCount ? editor.buffer.lineStart(line + 1) : editor.buffer.length
            selection = s < d.anchorRange.lowerBound ? Selection(anchor: d.anchorRange.upperBound, head: s) : Selection(anchor: d.anchorRange.lowerBound, head: e)
        case .column:
            let lc = lineAndColumn(at: pt)
            editor.setColumnSelection(from: d.columnAnchor, to: lc)
            if let base = d.baseSelections {
                editor.setSelections(SelectionSet(base.all + editor.selections.all))
            }
            ensureVisible(point: p)
            return
        }
        if let base = d.baseSelections { editor.setSelections(base.adding(selection)) } else { editor.setSelections(SelectionSet([selection])) }
        ensureVisible(point: p)
    }

    func ensureVisible(point p: NSPoint) {
        needsDisplay = true
    }

    public override func mouseUp(with event: NSEvent) {
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
        dragState = nil
        editor.closeUndoGroup()
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        let off = offset(at: p)
        // Move the caret to the click unless it's inside a selection.
        if !editor.selections.all.contains(where: { $0.range.contains(off) || $0.head == off }) {
            editor.setSelections(SelectionSet(caret: off))
        }
        if let menu = contextMenuProvider?(off) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? { nil }

    // MARK: Drag & drop

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : .copy
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            onDropFiles?(urls)
            return true
        }
        if let s = pb.string(forType: .string) {
            let p = convert(sender.draggingLocation, from: nil)
            let off = offset(at: p)
            editor.transact([TextEdit(range: off..<off, string: s)], selections: SelectionSet([Selection(anchor: off, head: off + s.utf8.count)]), kind: .paste)
            return true
        }
        return false
    }

    // MARK: Accessibility (basic VoiceOver support)

    public override func isAccessibilityElement() -> Bool { true }
    public override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    public override func accessibilityRoleDescription() -> String? { "editor" }

    var accessibleTextLimit: Int { 4 << 20 }

    public override func accessibilityValue() -> Any? {
        editor.buffer.length <= accessibleTextLimit ? editor.buffer.string : editor.buffer.lineString(editor.buffer.line(at: editor.selections.primary.head))
    }

    public override func accessibilityNumberOfCharacters() -> Int {
        editor.buffer.length <= accessibleTextLimit ? (editor.buffer.string as NSString).length : 0
    }

    func globalUTF16(_ offset: Int) -> Int {
        guard editor.buffer.length <= accessibleTextLimit else { return 0 }
        return editor.buffer.string(in: 0..<offset).utf16.count
    }

    public override func accessibilitySelectedTextRange() -> NSRange {
        let s = editor.selections.primary
        let lo = globalUTF16(s.lower)
        return NSRange(location: lo, length: globalUTF16(s.upper) - lo)
    }

    public override func accessibilitySelectedText() -> String? { editor.buffer.string(in: editor.selections.primary.range) }

    public override func accessibilityInsertionPointLineNumber() -> Int { editor.buffer.line(at: editor.selections.primary.head) }

    public override func accessibilityString(for range: NSRange) -> String? {
        guard editor.buffer.length <= accessibleTextLimit else { return nil }
        let s = editor.buffer.string as NSString
        guard range.location + range.length <= s.length else { return nil }
        return s.substring(with: range)
    }

    public override func accessibilityLine(for index: Int) -> Int {
        guard editor.buffer.length <= accessibleTextLimit else { return 0 }
        let prefix = (editor.buffer.string as NSString).substring(to: min(index, accessibilityNumberOfCharacters()))
        return prefix.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
    }

    public override func accessibilityRange(forLine line: Int) -> NSRange {
        let r = editor.buffer.lineRange(line)
        let lo = globalUTF16(r.lowerBound)
        return NSRange(location: lo, length: globalUTF16(r.upperBound) - lo)
    }

    public override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard editor.buffer.length <= accessibleTextLimit else { return }
        let bytes = editor.buffer.bytes(in: 0..<editor.buffer.length)
        let lo = TextUnicode.byteOffset(ofUTF16: range.location, in: bytes)
        let hi = TextUnicode.byteOffset(ofUTF16: range.location + range.length, in: bytes)
        editor.setSelections(SelectionSet([Selection(anchor: lo, head: hi)]))
    }
}
