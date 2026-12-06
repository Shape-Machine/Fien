import AppKit
import FienBuffer
import FienEditor
import FienSyntax
import FienTheme

/// The custom-rendered code editor view. Owns its own scrolling (works for multi-GB files)
/// and implements NSTextInputClient for IME.
@MainActor
public final class EditorView: NSView {
    public let editor: Editor
    public var theme: Theme { didSet { layoutCache.invalidateAll(); updateBackground(); needsDisplay = true } }
    public var style: EditorStyle { didSet { styleChanged(old: oldValue) } }
    public var highlighter: SyntaxHighlighter? {
        didSet {
            highlighter?.onReparse = { [weak self] in self?.highlightCacheKey = nil; self?.needsDisplay = true }
            highlightCacheKey = nil
            needsDisplay = true
        }
    }
    public var decorations = EditorDecorations() { didSet { needsDisplay = true } }

    // Callbacks to the workspace.
    /// Return true if the key event was handled (keymap). Called before text input handling.
    public var keyHandler: ((NSEvent) -> Bool)?
    public var onGotoDefinition: ((Int) -> Void)?
    public var onHover: ((Int, NSRect) -> Void)?
    public var onHoverEnd: (() -> Void)?
    public var contextMenuProvider: ((Int) -> NSMenu?)?
    public var onFocusChange: ((Bool) -> Void)?
    public var onDropFiles: (([URL]) -> Void)?
    public var onViewportChange: (() -> Void)?
    /// Called after text is typed (for completion/signature-help triggers).
    public var onTextTyped: ((String) -> Void)?
    /// Called when Escape is pressed with nothing to cancel in the editor (e.g. close popups).
    public var onEscape: (() -> Bool)?

    // State
    var metrics: FontMetrics
    let layoutCache = RowLayoutCache()
    var scrollY: CGFloat = 0
    var scrollX: CGFloat = 0
    let verticalScroller = NSScroller(frame: .zero)
    let horizontalScroller = NSScroller(frame: .zero)
    var caretVisible = true
    var blinkTimer: Timer?
    var markedBytes: Range<Int>?
    var markedSelectedOffset: Int = 0
    var observerIDs: [UUID] = []
    var highlightCacheKey: (version: Int, range: Range<Int>)? {
        didSet { if highlightCacheKey == nil { highlightRevision &+= 1 } }
    }
    /// Bumped whenever cached highlights are discarded (reparse, new highlighter).
    var highlightRevision = 0
    // Draw caches (see EditorView+Draw.swift).
    var visibleRowsCacheKey: VisibleRowsKey?
    var visibleRowsCache: [VisibleRow] = []
    var bracketCacheKey: (version: Int, head: Int)?
    var bracketCache: (bracket: Int, target: Int)?
    var gutterNumberCache: [GutterNumberKey: (line: CTLine, width: CGFloat)] = [:]
    var gutterNumberGeneration = -1
    var foldableCache: [Int: Bool] = [:]
    var foldableCacheVersion = -1
    var highlightCache: [HighlightSpan] = []
    var hoverTimer: Timer?
    var lastHoverOffset: Int?
    var trackingArea: NSTrackingArea?
    var autoscrollTimer: Timer?
    var dragState: DragState?
    var maxLineWidthSeen: CGFloat = 0
    var gutterHover = false
    var isFirstResponderCached = false
    public internal(set) var isCommandHeld = false

    struct DragState {
        enum Mode { case caret, word, line, column }
        var mode: Mode
        var anchorRange: Range<Int>
        var columnAnchor: (line: Int, column: Int)
        var baseSelections: SelectionSet?
        var lastPoint: NSPoint
    }

    public static let textInsetTop: CGFloat = 6
    let textPaddingLeft: CGFloat = 10

    public init(editor: Editor, theme: Theme, style: EditorStyle) {
        self.editor = editor
        self.theme = theme
        self.style = style
        self.metrics = FontMetrics(style: style)
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setupScrollers()
        updateBackground()
        registerForDraggedTypes([.fileURL, .string])
        observerIDs.append(editor.observeChanges { [weak self] change in self?.editorDidChange(change) })
        observerIDs.append(editor.observeSelection { [weak self] in self?.selectionDidChange() })
        observerIDs.append(editor.observeDisplay { [weak self] in self?.displayDidChange() })
        restartBlink()
    }

    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        for id in observerIDs { editor.removeObserver(id) }
        blinkTimer?.invalidate()
        hoverTimer?.invalidate()
        autoscrollTimer?.invalidate()
    }

    public override var isFlipped: Bool { true }
    public override var isOpaque: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }

    public override func becomeFirstResponder() -> Bool {
        isFirstResponderCached = true
        restartBlink()
        onFocusChange?(true)
        needsDisplay = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        isFirstResponderCached = false
        onFocusChange?(false)
        needsDisplay = true
        return true
    }

    func updateBackground() {
        layer?.backgroundColor = theme.background.cgColor
    }

    func styleChanged(old: EditorStyle) {
        if old.fontFamily != style.fontFamily || old.fontSize != style.fontSize || old.lineHeightMultiple != style.lineHeightMultiple || old.ligatures != style.ligatures {
            metrics = FontMetrics(style: style)
            layoutCache.invalidateAll()
            maxLineWidthSeen = 0
        }
        if old.wordWrap != style.wordWrap || old.fontSize != style.fontSize || old.fontFamily != style.fontFamily {
            updateWrapWidth(force: true)
        }
        if style.cursorBlink != old.cursorBlink { restartBlink() }
        updateScrollers()
        needsDisplay = true
    }

    // MARK: Geometry

    var lineHeight: CGFloat { metrics.lineHeight }

    var gutterWidth: CGFloat {
        guard style.showLineNumbers else { return 18 }
        let digits = max(3, String(editor.buffer.lineCount).count)
        return ceil(CGFloat(digits) * metrics.charWidth + 34)
    }

    var textOriginX: CGFloat { gutterWidth + textPaddingLeft }

    var textAreaWidth: CGFloat { max(10, bounds.width - textOriginX - scrollerThickness) }

    var scrollerThickness: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle) * (NSScroller.preferredScrollerStyle == .overlay ? 0 : 1) }

    var contentHeight: CGFloat {
        let rows = CGFloat(editor.display.rowCount)
        let extra = style.scrollPastEnd ? max(0, bounds.height - lineHeight * 3) : EditorView.textInsetTop
        return rows * lineHeight + EditorView.textInsetTop + extra
    }

    var maxScrollY: CGFloat { max(0, contentHeight - bounds.height) }
    var maxScrollX: CGFloat { style.wordWrap ? 0 : max(0, maxLineWidthSeen + 80 - textAreaWidth) }

    func rowTop(_ row: Int) -> CGFloat { CGFloat(row) * lineHeight + EditorView.textInsetTop - scrollY }

    public var visibleRowRange: Range<Int> {
        let first = max(0, Int(floor((scrollY - EditorView.textInsetTop) / lineHeight)))
        let count = Int(ceil(bounds.height / lineHeight)) + 2
        return first..<min(editor.display.rowCount, first + count)
    }

    public var visibleLineRange: Range<Int> {
        let rows = visibleRowRange
        guard !rows.isEmpty else { return 0..<1 }
        let a = editor.display.location(ofRow: rows.lowerBound).line
        let b = editor.display.location(ofRow: rows.upperBound - 1).line
        return a..<(b + 1)
    }

    public var pageRows: Int { max(1, Int(bounds.height / lineHeight) - 2) }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutScrollers()
        updateWrapWidth(force: false)
        clampScroll()
        updateScrollers()
    }

    func updateWrapWidth(force: Bool) {
        let cols: Int? = style.wordWrap && !editor.isLargeFile ? max(20, Int((textAreaWidth - 16) / metrics.charWidth)) : nil
        if force || cols != editor.display.wrapWidth {
            let primaryLine = editor.buffer.line(at: editor.selections.primary.head)
            let topLine = visibleLineRange.lowerBound
            editor.display.configure(buffer: editor.buffer, wrapWidth: cols, tabSize: editor.config.tabSize)
            layoutCache.invalidateAll()
            if cols != nil { scrollX = 0 }
            _ = primaryLine
            scrollY = max(0, CGFloat(editor.display.row(forLine: topLine)) * lineHeight)
            clampScroll()
            updateScrollers()
            needsDisplay = true
        }
    }

    // MARK: Scrolling

    func setupScrollers() {
        for s in [verticalScroller, horizontalScroller] {
            s.scrollerStyle = NSScroller.preferredScrollerStyle
            s.knobStyle = .default
            s.controlSize = .regular
            s.target = self
            s.action = #selector(scrollerAction(_:))
            s.isEnabled = true
            addSubview(s)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(scrollerStyleChanged), name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    @objc func scrollerStyleChanged() {
        for s in [verticalScroller, horizontalScroller] { s.scrollerStyle = NSScroller.preferredScrollerStyle }
        layoutScrollers()
    }

    func layoutScrollers() {
        let w = NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
        verticalScroller.frame = NSRect(x: bounds.width - w, y: 0, width: w, height: bounds.height - (horizontalScroller.isHidden ? 0 : w))
        horizontalScroller.frame = NSRect(x: gutterWidth, y: bounds.height - w, width: max(0, bounds.width - gutterWidth - w), height: w)
    }

    func updateScrollers() {
        let total = contentHeight
        verticalScroller.isHidden = total <= bounds.height + 1
        verticalScroller.knobProportion = total > 0 ? min(1, bounds.height / total) : 1
        verticalScroller.doubleValue = maxScrollY > 0 ? Double(scrollY / maxScrollY) : 0
        let mx = maxScrollX
        let wasHidden = horizontalScroller.isHidden
        horizontalScroller.isHidden = mx <= 0
        if !horizontalScroller.isHidden {
            horizontalScroller.knobProportion = textAreaWidth / (textAreaWidth + mx)
            horizontalScroller.doubleValue = Double(scrollX / mx)
        }
        if wasHidden != horizontalScroller.isHidden { layoutScrollers() }
    }

    @objc func scrollerAction(_ sender: NSScroller) {
        let isV = sender === verticalScroller
        let page = isV ? bounds.height - lineHeight * 2 : textAreaWidth * 0.8
        let maxV = isV ? maxScrollY : maxScrollX
        var value = isV ? scrollY : scrollX
        switch sender.hitPart {
        case .knob, .knobSlot: value = CGFloat(sender.doubleValue) * maxV
        case .decrementPage: value -= page
        case .incrementPage: value += page
        default: break
        }
        if isV { scrollY = value } else { scrollX = value }
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onViewportChange?()
    }

    func clampScroll() {
        scrollY = min(max(0, scrollY), maxScrollY)
        scrollX = min(max(0, scrollX), maxScrollX)
    }

    public override func scrollWheel(with event: NSEvent) {
        var dx = event.scrollingDeltaX
        var dy = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas {
            dx *= lineHeight
            dy *= lineHeight
        }
        // Lock to the dominant axis for trackpads.
        if abs(dx) > abs(dy) * 1.5 { dy = 0 } else if abs(dy) > abs(dx) * 1.5 { dx = 0 }
        scrollY -= dy
        scrollX -= dx
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onHoverEnd?()
        onViewportChange?()
    }

    public func scroll(toLine line: Int, center: Bool = true) {
        let row = editor.display.row(forLine: line)
        let y = CGFloat(row) * lineHeight
        scrollY = center ? y - bounds.height / 3 : y
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onViewportChange?()
    }

    public var firstVisibleLine: Int { visibleLineRange.lowerBound }

    public func setScrollPosition(topLine: Int) {
        scrollY = CGFloat(editor.display.row(forLine: topLine)) * lineHeight
        clampScroll()
        updateScrollers()
        needsDisplay = true
    }

    /// Ensures the primary caret is visible.
    public func scrollToCaret(center: Bool = false) {
        let head = editor.selections.primary.head
        let (row, x) = rowAndX(forOffset: head)
        let top = CGFloat(row) * lineHeight + EditorView.textInsetTop
        let margin = lineHeight * 2
        if center {
            scrollY = top - bounds.height / 2
        } else if top - margin < scrollY {
            scrollY = (scrollY - top > bounds.height) ? top - bounds.height / 2 : top - margin
        } else if top + lineHeight + margin > scrollY + bounds.height {
            scrollY = (top - (scrollY + bounds.height) > bounds.height) ? top - bounds.height / 2 : top + lineHeight + margin - bounds.height
        }
        if !style.wordWrap {
            let hm = metrics.charWidth * 4
            maxLineWidthSeen = max(maxLineWidthSeen, x)
            if x - hm < scrollX { scrollX = max(0, x - hm) } else if x + hm > scrollX + textAreaWidth { scrollX = x + hm - textAreaWidth }
        }
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onViewportChange?()
    }

    // MARK: Change handling

    func editorDidChange(_ change: EditorChange) {
        highlightCacheKey = nil
        if markedBytes != nil && !change.isUndoRedo && !applyingMarked { markedBytes = nil }
        if !style.wordWrap == false || editor.display.wrapWidth != nil {
            // DisplayMap already updated by the editor.
        }
        let oldGutter = String(change.oldBuffer.lineCount).count, newGutter = String(change.newBuffer.lineCount).count
        if oldGutter != newGutter { layoutScrollers() }
        updateScrollers()
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
    }

    var applyingMarked = false

    func selectionDidChange() {
        restartBlink()
        if !suppressAutoScroll { scrollToCaret() }
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    var suppressAutoScroll = false

    func displayDidChange() {
        layoutCache.invalidateAll()
        clampScroll()
        updateScrollers()
        needsDisplay = true
    }

    // MARK: Caret blink

    func restartBlink() {
        blinkTimer?.invalidate()
        caretVisible = true
        guard style.cursorBlink else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.53, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.caretVisible.toggle()
                self.setNeedsDisplayForCarets()
            }
        }
    }

    func setNeedsDisplayForCarets() {
        let lines = visibleLineRange
        for s in editor.selections.all where lines.contains(editor.buffer.line(at: s.head)) {
            let (row, x) = rowAndX(forOffset: s.head)
            let r = NSRect(x: textOriginX + x - scrollX - 2, y: rowTop(row) - 1, width: 6, height: lineHeight + 2)
            setNeedsDisplay(r)
        }
    }

    // MARK: Offsets ↔ positions

    /// Visual row and x (relative to text origin, unscrolled) for an offset.
    func rowAndX(forOffset offset: Int) -> (Int, CGFloat) {
        let buf = editor.buffer
        let line = buf.line(at: offset)
        let start = buf.lineStart(line)
        let bytes = buf.lineBytes(line)
        let col = min(offset - start, bytes.count)
        let br = editor.display.breaks(forLine: line, bytes: bytes)
        let sub = (br.starts.lastIndex { $0 <= col }) ?? 0
        let row = editor.display.row(forLine: line) + (editor.display.isHidden(line) ? 0 : sub)
        let layout = geometryLayout(subrow: sub, bytes: bytes, breaks: br, lineStart: start)
        return (row, layout.x(forByte: col))
    }

    private func rowBounds(subrow: Int, bytes: [UInt8], breaks: DisplayMap.WrapBreaks) -> (start: Int, end: Int, xOffset: CGFloat) {
        let s = min(subrow, breaks.starts.count - 1)
        let start = breaks.starts[s]
        let end = s + 1 < breaks.starts.count ? breaks.starts[s + 1] : bytes.count
        let xOff = s > 0 ? CGFloat(breaks.indent) * metrics.charWidth : 0
        return (start, end, xOff)
    }

    static func hashBytes(_ bytes: [UInt8]) -> Int {
        var h = Hasher()
        h.combine(bytes)
        return h.finalize()
    }

    /// Layout for drawing a row with syntax highlighting.
    func rowLayout(subrow: Int, bytes: [UInt8], breaks: DisplayMap.WrapBreaks, lineStart: Int, spans: [HighlightSpan], bytesHash: Int? = nil) -> RowLayout {
        let b = rowBounds(subrow: subrow, bytes: bytes, breaks: breaks)
        return layoutCache.layout(bytes: bytes, bytesHash: bytesHash ?? EditorView.hashBytes(bytes), start: b.start, end: b.end, xOffset: b.xOffset,
                                  spans: spans, lineStartOffset: lineStart, metrics: metrics, theme: theme, tabSize: editor.config.tabSize)
    }

    /// Layout for geometry (caret placement, hit testing): reuses the drawn layout when cached.
    func geometryLayout(subrow: Int, bytes: [UInt8], breaks: DisplayMap.WrapBreaks, lineStart: Int, bytesHash: Int? = nil) -> RowLayout {
        let b = rowBounds(subrow: subrow, bytes: bytes, breaks: breaks)
        return layoutCache.geometryLayout(bytes: bytes, bytesHash: bytesHash ?? EditorView.hashBytes(bytes), start: b.start, end: b.end, xOffset: b.xOffset,
                                          lineStartOffset: lineStart, spans: { [self] in lineSpansForGeometry(lineStart: lineStart, length: bytes.count) },
                                          metrics: metrics, theme: theme, tabSize: editor.config.tabSize)
    }

    /// Highlights for one line, filtered the same way `collectVisibleRows` does (used on geometry misses).
    private func lineSpansForGeometry(lineStart: Int, length: Int) -> [HighlightSpan] {
        guard let h = highlighter, length < 1 << 20 else { return [] }
        let lineEnd = lineStart + length
        let lineRange = lineStart..<min(editor.buffer.length, lineEnd + 1)
        let source: [HighlightSpan]
        if let key = highlightCacheKey, key.version == editor.version, key.range.lowerBound <= lineStart, key.range.upperBound >= lineEnd {
            source = highlightCache
        } else {
            source = h.highlights(in: lineRange)
        }
        return source.filter { $0.range.lowerBound <= lineEnd && $0.range.upperBound > lineStart }
    }

    /// Caret rectangle for an offset in view coordinates.
    public func caretRect(for offset: Int) -> NSRect {
        let (row, x) = rowAndX(forOffset: offset)
        return NSRect(x: textOriginX + x - scrollX, y: rowTop(row), width: 2, height: lineHeight)
    }

    /// Buffer offset for a point in view coordinates.
    public func offset(at point: NSPoint) -> Int {
        let rowF = (point.y + scrollY - EditorView.textInsetTop) / lineHeight
        if rowF < 0 { return 0 }
        let row = Int(rowF)
        if row >= editor.display.rowCount { return editor.buffer.length }
        let (line, sub) = editor.display.location(ofRow: row)
        let buf = editor.buffer
        let start = buf.lineStart(line)
        let bytes = buf.lineBytes(line)
        let br = editor.display.breaks(forLine: line, bytes: bytes)
        let layout = geometryLayout(subrow: sub, bytes: bytes, breaks: br, lineStart: start)
        let x = point.x - textOriginX + scrollX
        var col = layout.byte(forX: x)
        // Clicking past the end of a wrapped (non-last) row places the caret before the break.
        if sub + 1 < br.starts.count && col >= br.starts[sub + 1] {
            col = TextUnicode.previousGraphemeBoundary(in: bytes, before: br.starts[sub + 1])
        }
        return start + min(col, bytes.count)
    }

    /// (line, display column) for a point (for column selection).
    func lineAndColumn(at point: NSPoint) -> (line: Int, column: Int) {
        let rowF = (point.y + scrollY - EditorView.textInsetTop) / lineHeight
        let row = max(0, min(editor.display.rowCount - 1, Int(rowF)))
        let (line, _) = editor.display.location(ofRow: row)
        let x = point.x - textOriginX + scrollX
        let column = max(0, Int((x / metrics.charWidth).rounded()))
        return (line, column)
    }
}
