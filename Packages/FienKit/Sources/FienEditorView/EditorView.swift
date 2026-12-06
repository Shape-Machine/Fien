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
            // Every pane showing this highlighter must hear about background parses, not only the
            // last one to set `onReparse` (split panes share one document and one highlighter).
            if let token = reparseToken { ReparseObservers.remove(token) }
            reparseToken = highlighter.map { h in
                ReparseObservers.add(h) { [weak self] in self?.highlightCacheKey = nil; self?.needsDisplay = true }
            }
            highlightCacheKey = nil
            needsDisplay = true
        }
    }
    public var decorations = EditorDecorations() { didSet { diagnosticIndexCache = nil; needsDisplay = true } }
    var diagnosticIndexCache: DiagnosticIndex?
    /// Diagnostics indexed by position (rebuilt once per decorations change, not per redraw).
    var diagnosticIndex: DiagnosticIndex {
        if let d = diagnosticIndexCache { return d }
        let d = DiagnosticIndex(decorations.diagnostics)
        diagnosticIndexCache = d
        return d
    }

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
    var reparseToken: ReparseObservers.Token?
    /// This view's own display map (soft-wrap rows + a mirror of the editor's folds). Split panes
    /// on one document share an `Editor` but each has its own width, so wrap layout is per view.
    /// The shared `editor.display` (used by editor commands like visual-row motion) follows the
    /// pane the user is working in.
    let viewDisplay: DisplayMap
    var viewDisplayVersion: Int
    /// Wrap columns last requested for this view (the map may clamp or disable wrapping).
    var requestedWrapColumns: Int?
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
    /// Markdown live preview state (created on first use; see EditorView+Markdown.swift).
    var markdownStorage: MarkdownLiveState?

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
        self.viewDisplay = DisplayMap(tabSize: editor.config.tabSize)
        self.viewDisplayVersion = editor.version
        viewDisplay.configure(buffer: editor.buffer, wrapWidth: nil, tabSize: editor.config.tabSize)
        for f in editor.display.folds { viewDisplay.fold(f) }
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
        if let reparseToken { ReparseObservers.remove(reparseToken) }
        ActivePane.forget(self, editor: editor)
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
        ActivePane.set(self, editor: editor)
        syncSharedDisplay()
        restartBlink()
        onFocusChange?(true)
        needsDisplay = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        isFirstResponderCached = false
        restartBlink()
        onFocusChange?(false)
        needsDisplay = true
        return true
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let old = window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: old)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: old)
        }
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didBecomeKeyNotification, object: newWindow)
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyChanged), name: NSWindow.didResignKeyNotification, object: newWindow)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { isFirstResponderCached = false }
        restartBlink()
    }

    @objc func windowKeyChanged() {
        restartBlink()
        needsDisplay = true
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
        if style.markdownLivePreview != old.markdownLivePreview || style.documentDirectory != old.documentDirectory {
            if style.documentDirectory != old.documentDirectory { markdownStorage?.images.invalidateAll() }
            layoutCache.invalidateAll()
            markdownStorage?.heights = nil
            clampScroll()
        }
        updateScrollers()
        needsDisplay = true
    }

    // MARK: Geometry

    var lineHeight: CGFloat { metrics.lineHeight }

    var gutterWidth: CGFloat {
        guard style.showLineNumbers else { return 18 }
        var digits = 1, n = editor.buffer.lineCount
        while n >= 10 { n /= 10; digits += 1 }
        digits = max(3, digits)
        return ceil(CGFloat(digits) * metrics.charWidth + 34)
    }

    var textOriginX: CGFloat { gutterWidth + textPaddingLeft }

    var textAreaWidth: CGFloat { max(10, bounds.width - textOriginX - scrollerThickness) }

    var scrollerThickness: CGFloat { NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle) * (NSScroller.preferredScrollerStyle == .overlay ? 0 : 1) }

    var contentHeight: CGFloat {
        let extra = style.scrollPastEnd ? max(0, bounds.height - lineHeight * 3) : EditorView.textInsetTop
        return rowsHeight + EditorView.textInsetTop + extra
    }

    // Row geometry. Every row is `lineHeight` tall, except in the Markdown live preview where
    // headings, images and compact fence lines vary (see `MDHeights`).

    /// Total height of all rows.
    var rowsHeight: CGFloat {
        let rows = CGFloat(display.rowCount)
        guard let h = markdownHeights() else { return rows * lineHeight }
        return rows * lineHeight + h.totalExtra
    }

    /// Geometry of a row in content coordinates (excluding the top inset): top, full height and
    /// the height of its text part (images below the text are not part of it).
    func rowGeometry(_ row: Int) -> (y: CGFloat, height: CGFloat, textHeight: CGFloat) {
        guard let h = markdownHeights() else { return (CGFloat(row) * lineHeight, lineHeight, lineHeight) }
        return rowGeometry(row, h)
    }

    func rowGeometry(_ row: Int, _ h: MDHeights) -> (y: CGFloat, height: CGFloat, textHeight: CGFloat) {
        let d = display
        let (line, sub) = d.location(ofRow: row)
        guard line < h.rowH.count else { return (CGFloat(row) * lineHeight, lineHeight, lineHeight) }
        let rh = h.rowH[line]
        let y = CGFloat(d.row(forLine: line)) * lineHeight + h.prefix(line) + CGFloat(sub) * rh
        let last = sub >= d.rows(inLine: line) - 1
        return (y, rh + (last ? h.tail[line] : 0), rh)
    }

    /// Content y of a row's top (excluding the top inset).
    func rowY(_ row: Int) -> CGFloat { rowGeometry(row).y }

    /// Height of the caret / text part of a row.
    func rowTextHeight(_ row: Int) -> CGFloat { rowGeometry(row).textHeight }

    /// The row at content y (excluding the top inset). Below 0 → negative, past the end →
    /// `rowCount` or more (callers clamp, as with plain `y / lineHeight`).
    func row(atContentY y: CGFloat) -> Int {
        guard let h = markdownHeights() else { return Int(floor(y / lineHeight)) }
        if y < 0 { return -1 }
        let count = display.rowCount
        guard count > 0 else { return 0 }
        if y >= CGFloat(count) * lineHeight + h.totalExtra { return count }
        // Last row whose top is <= y.
        var a = 0, b = count - 1
        while a < b {
            let m = (a + b + 1) / 2
            if rowGeometry(m, h).y <= y { a = m } else { b = m - 1 }
        }
        return a
    }

    var maxScrollY: CGFloat { max(0, contentHeight - bounds.height) }
    var maxScrollX: CGFloat { style.wordWrap ? 0 : max(0, maxLineWidthSeen + 80 - textAreaWidth) }

    func rowTop(_ row: Int) -> CGFloat { rowY(row) + EditorView.textInsetTop - scrollY }

    public var visibleRowRange: Range<Int> {
        let top = scrollY - EditorView.textInsetTop
        let first = max(0, row(atContentY: top))
        if markdownHeights() != nil {
            let last = row(atContentY: top + bounds.height) + 2
            return min(first, display.rowCount)..<min(display.rowCount, max(first, last))
        }
        let count = Int(ceil(bounds.height / lineHeight)) + 2
        return first..<min(display.rowCount, first + count)
    }

    public var visibleLineRange: Range<Int> {
        let rows = visibleRowRange
        guard !rows.isEmpty else { return 0..<1 }
        let a = display.location(ofRow: rows.lowerBound).line
        let b = display.location(ofRow: rows.upperBound - 1).line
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
        if force || cols != requestedWrapColumns {
            requestedWrapColumns = cols
            let anchor = scrollAnchor()
            viewDisplay.configure(buffer: editor.buffer, wrapWidth: cols, tabSize: editor.config.tabSize)
            syncSharedDisplay()
            layoutCache.invalidateAll()
            if cols != nil { scrollX = 0 }
            restoreScrollAnchor(anchor)
            updateScrollers()
            needsDisplay = true
        }
    }

    // MARK: Per-view display map

    /// The display map this view lays out and hit-tests with (see `viewDisplay`).
    var display: DisplayMap {
        if viewDisplayVersion != editor.version || viewDisplay.tabSize != editor.config.tabSize { resyncDisplay() }
        return viewDisplay
    }

    /// Full resync (safety net when an edit reached us before our change observer ran, or the tab
    /// size changed): rebuild rows for the current buffer and mirror the editor's folds.
    func resyncDisplay() {
        viewDisplayVersion = editor.version
        if viewDisplay.tabSize != editor.config.tabSize {
            viewDisplay.configure(buffer: editor.buffer, wrapWidth: requestedWrapColumns, tabSize: editor.config.tabSize)
        }
        viewDisplay.rebuild(editor.buffer)
        syncFolds()
        layoutCache.invalidateAll()
    }

    /// Mirrors the editor's folds (folding is per document; only wrap is per view).
    func syncFolds() {
        let target = editor.display.folds
        guard viewDisplay.folds != target else { return }
        viewDisplay.unfoldAll()
        for f in target { viewDisplay.fold(f) }
    }

    /// Applies an editor change to this view's display map (same line bookkeeping as `Editor`).
    func applyChangeToDisplay(_ change: EditorChange) {
        guard viewDisplayVersion != change.version else { return }  // already resynced lazily
        viewDisplayVersion = change.version
        // Per-edit invalidation: distant multi-caret edits don't re-wrap the lines between them.
        viewDisplay.apply(change)
        syncFolds()
    }

    /// When this is the pane the user is working in, the editor's shared display map (which
    /// drives visual-row motion commands) adopts this pane's wrap width.
    func syncSharedDisplay() {
        guard ActivePane.isActive(self, editor: editor) else { return }
        if editor.display.wrapWidth != viewDisplay.wrapWidth || editor.display.tabSize != editor.config.tabSize {
            editor.display.configure(buffer: editor.buffer, wrapWidth: viewDisplay.wrapWidth, tabSize: editor.config.tabSize)
        }
    }

    /// The topmost visible row as (line, subrow, pixel offset into that row): survives re-wrap.
    struct ScrollAnchor { var line: Int; var subrow: Int; var offset: CGFloat }

    func scrollAnchor() -> ScrollAnchor {
        let rows = display.rowCount
        guard rows > 0 else { return ScrollAnchor(line: 0, subrow: 0, offset: 0) }
        // Row tops sit at rowY(row) + textInsetTop in content coordinates.
        let row = max(0, min(rows - 1, self.row(atContentY: scrollY - EditorView.textInsetTop)))
        let (line, sub) = display.location(ofRow: row)
        let offset = scrollY - (rowY(row) + EditorView.textInsetTop)
        return ScrollAnchor(line: line, subrow: sub, offset: offset)
    }

    func restoreScrollAnchor(_ a: ScrollAnchor) {
        let line = min(a.line, max(0, editor.buffer.lineCount - 1))
        let sub = min(a.subrow, max(0, display.rows(inLine: line) - 1))
        let row = display.row(forLine: line) + (display.isHidden(line) ? 0 : sub)
        scrollY = rowY(row) + EditorView.textInsetTop + a.offset
        clampScroll()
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
        let row = display.row(forLine: line)
        let y = rowY(row) + EditorView.textInsetTop
        scrollY = center ? y - bounds.height / 3 : y
        clampScroll()
        updateScrollers()
        needsDisplay = true
        onViewportChange?()
    }

    public var firstVisibleLine: Int { visibleLineRange.lowerBound }

    public func setScrollPosition(topLine: Int) {
        // Include the top inset so `firstVisibleLine` reads back the same line (no creep).
        scrollY = rowY(display.row(forLine: topLine)) + EditorView.textInsetTop
        clampScroll()
        updateScrollers()
        needsDisplay = true
    }

    /// Ensures the primary caret is visible.
    public func scrollToCaret(center: Bool = false) {
        let oldScroll = (scrollY, scrollX)
        let head = editor.selections.primary.head
        let (row, x) = rowAndX(forOffset: head)
        let g = rowGeometry(row)
        let top = g.y + EditorView.textInsetTop
        let caretH = g.textHeight
        let margin = lineHeight * 2
        if center {
            scrollY = top - bounds.height / 2
        } else if top - margin < scrollY {
            scrollY = (scrollY - top > bounds.height) ? top - bounds.height / 2 : top - margin
        } else if top + caretH + margin > scrollY + bounds.height {
            scrollY = (top - (scrollY + bounds.height) > bounds.height) ? top - bounds.height / 2 : top + caretH + margin - bounds.height
        }
        if !style.wordWrap {
            let hm = metrics.charWidth * 4
            maxLineWidthSeen = max(maxLineWidthSeen, x)
            if x - hm < scrollX { scrollX = max(0, x - hm) } else if x + hm > scrollX + textAreaWidth { scrollX = x + hm - textAreaWidth }
        }
        clampScroll()
        updateScrollers()
        needsDisplay = true
        // Typing calls this on every keystroke: only report a viewport change when the view
        // actually moved (listeners dismiss popups on scroll), and flag it as caret-following.
        guard (scrollY, scrollX) != oldScroll else { return }
        isFollowingCaret = true
        defer { isFollowingCaret = false }
        onViewportChange?()
    }

    /// True while `onViewportChange` is reporting a scroll that only followed the caret (typing,
    /// cursor motion), as opposed to the user scrolling the view.
    public private(set) var isFollowingCaret = false

    // MARK: Change handling

    func editorDidChange(_ change: EditorChange) {
        applyChangeToDisplay(change)
        markdownEditorDidChange(change)
        highlightCacheKey = nil
        if markedBytes != nil && !applyingMarked {
            // Any other change (undo, an LSP edit, a reload, the other split pane) moves or removes
            // the composed text: end the composition so the next key doesn't overwrite real text.
            markedBytes = nil
            inputContext?.discardMarkedText()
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
        if isMarkdownLive {
            // Lines with a caret show raw Markdown (different heights): keep the top row still
            // when that changes above it.
            let anchor = scrollAnchor()
            if markdownRefreshRaw() {
                restoreScrollAnchor(anchor)
                updateScrollers()
            }
        }
        // Only the pane the user is working in follows the caret; another split pane on the
        // same document keeps its own scroll position.
        if !suppressAutoScroll && ActivePane.isActive(self, editor: editor) { scrollToCaret() }
        needsDisplay = true
        inputContext?.invalidateCharacterCoordinates()
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    var suppressAutoScroll = false

    func displayDidChange() {
        syncFolds()
        layoutCache.invalidateAll()
        clampScroll()
        updateScrollers()
        needsDisplay = true
    }

    // MARK: Caret blink

    func restartBlink() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        caretVisible = true
        // Only the focused pane in the key window blinks; others draw a steady (or no) caret.
        guard style.cursorBlink, isFirstResponderCached, window?.isKeyWindow == true else { return }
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
            let r = NSRect(x: textOriginX + x - scrollX - 2, y: rowTop(row) - 1, width: 6, height: rowTextHeight(row) + 2)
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
        let br = display.breaks(forLine: line, bytes: bytes)
        let sub = (br.starts.lastIndex { $0 <= col }) ?? 0
        let row = display.row(forLine: line) + (display.isHidden(line) ? 0 : sub)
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
    func rowLayout(subrow: Int, bytes: [UInt8], breaks: DisplayMap.WrapBreaks, lineStart: Int, spans: [HighlightSpan], bytesHash: Int? = nil,
                   deco: MDLineDeco? = nil) -> RowLayout {
        let b = rowBounds(subrow: subrow, bytes: bytes, breaks: breaks)
        return layoutCache.layout(bytes: bytes, bytesHash: bytesHash ?? EditorView.hashBytes(bytes), start: b.start, end: b.end, xOffset: b.xOffset,
                                  spans: spans, lineStartOffset: lineStart, metrics: metrics, theme: theme, tabSize: editor.config.tabSize,
                                  languageID: editor.language.id, deco: deco, decoHash: deco?.layoutKey ?? 0)
    }

    /// Layout for geometry (caret placement, hit testing): reuses the drawn layout when cached.
    func geometryLayout(subrow: Int, bytes: [UInt8], breaks: DisplayMap.WrapBreaks, lineStart: Int, bytesHash: Int? = nil) -> RowLayout {
        let b = rowBounds(subrow: subrow, bytes: bytes, breaks: breaks)
        let hash = bytesHash ?? EditorView.hashBytes(bytes)
        // Live preview: hidden markers change geometry, so use the same decoration as drawing.
        let deco = isMarkdownLive ? markdownDeco(line: editor.buffer.line(at: lineStart), bytes: bytes, bytesHash: hash) : nil
        return layoutCache.geometryLayout(bytes: bytes, bytesHash: hash, start: b.start, end: b.end, xOffset: b.xOffset,
                                          lineStartOffset: lineStart, spans: { [self] in lineSpansForGeometry(lineStart: lineStart, length: bytes.count) },
                                          metrics: metrics, theme: theme, tabSize: editor.config.tabSize, languageID: editor.language.id,
                                          deco: deco, decoHash: deco?.layoutKey ?? 0)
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
        return NSRect(x: textOriginX + x - scrollX, y: rowTop(row), width: 2, height: rowTextHeight(row))
    }

    /// Buffer offset for a point in view coordinates.
    public func offset(at point: NSPoint) -> Int {
        let y = point.y + scrollY - EditorView.textInsetTop
        if y < 0 { return 0 }
        let row = row(atContentY: y)
        if row >= display.rowCount { return editor.buffer.length }
        let (line, sub) = display.location(ofRow: row)
        let buf = editor.buffer
        let start = buf.lineStart(line)
        let bytes = buf.lineBytes(line)
        let br = display.breaks(forLine: line, bytes: bytes)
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
        let row = max(0, min(display.rowCount - 1, row(atContentY: point.y + scrollY - EditorView.textInsetTop)))
        let (line, _) = display.location(ofRow: row)
        let x = point.x - textOriginX + scrollX
        let column = max(0, Int((x / metrics.charWidth).rounded()))
        return (line, column)
    }
}
