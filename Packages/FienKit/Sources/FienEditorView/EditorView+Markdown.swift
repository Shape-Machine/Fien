import AppKit
import FienBuffer
import FienEditor
import FienTheme

// Markdown live preview (Obsidian-style): Markdown files render in place. Markers are hidden
// except on lines with a caret or selection ("raw" lines, extended to the whole code block or
// table around the caret). Headings, images and compact fence lines make rows of different
// heights, so this file also owns the per-line height table used for y <-> row mapping.

/// Rendering constants and theme colors for the live preview.
enum MDRender {
    static func headingScale(_ level: Int) -> CGFloat {
        switch level {
        case 1: 1.6
        case 2: 1.4
        case 3: 1.22
        case 4: 1.1
        default: 1.0
        }
    }
    /// Row height of hidden fence lines, setext underlines and table delimiter rows (x lineHeight).
    static let compactFactor: CGFloat = 0.5
    static let imageMaxHeight: CGFloat = 480
    static let imageSpacing: CGFloat = 6

    struct Colors {
        let link: ThemeColor
        let code: ThemeColor?
        let marker: ThemeColor
        let dim: ThemeColor
        let accent: ThemeColor
        let codeBackground: ThemeColor
        let border: ThemeColor

        init(theme: Theme) {
            func fg(_ names: [String]) -> ThemeColor? {
                for n in names { if let c = theme.style(forCapture: n, languageID: "markdown")?.foreground { return c } }
                return nil
            }
            link = fg(["markup.link", "text.uri", "text.reference"]) ?? theme.accent
            code = fg(["markup.raw", "text.literal"])
            marker = theme.foreground.withAlpha(0.42)
            dim = theme.foreground.withAlpha(0.62)
            accent = theme.accent
            codeBackground = theme.foreground.withAlpha(theme.isDark ? 0.08 : 0.06)
            border = theme.foreground.withAlpha(0.25)
        }
    }
}

/// Per-line row heights for a Markdown document, with prefix sums of the extra height each line
/// adds over `rows * lineHeight` (Fenwick tree, so y <-> row lookups are logarithmic).
struct MDHeights {
    let lineHeight: CGFloat
    /// Height of each visual row of the line (its text rows).
    var rowH: [CGFloat]
    /// Extra height after the line's last row (images).
    var tail: [CGFloat]
    private var tree: [CGFloat]
    private(set) var totalExtra: CGFloat = 0

    init(lineHeight: CGFloat, rowH: [CGFloat], tail: [CGFloat], extras: [CGFloat]) {
        self.lineHeight = lineHeight
        self.rowH = rowH
        self.tail = tail
        let n = extras.count
        var t = [CGFloat](repeating: 0, count: n + 1)
        for i in 0..<n {
            t[i + 1] += extras[i]
            let j = (i + 1) + ((i + 1) & -(i + 1))
            if j <= n { t[j] += t[i + 1] }
        }
        tree = t
        totalExtra = extras.reduce(0, +)
    }

    /// Sum of the extra heights of lines `0..<line`.
    func prefix(_ line: Int) -> CGFloat {
        var i = min(max(0, line), tree.count - 1)
        var s: CGFloat = 0
        while i > 0 { s += tree[i]; i -= i & -i }
        return s
    }
}

/// Live preview state of one editor view.
@MainActor
final class MarkdownLiveState {
    let blocks = MarkdownBlockMap()
    let images = MarkdownImageStore()
    /// Editor version after the last change this view observed.
    var lastObservedVersion = -1
    /// Raw (unrendered) line ranges, sorted and disjoint.
    var raw: [ClosedRange<Int>] = []
    var rawVersion = -1
    var rawSelections: SelectionSet?
    var rawGeneration = 0
    var heights: MDHeights?
    var heightsKey: HeightsKey?
    var decoCache: [DecoKey: MDLineDeco] = [:]
    var tableCache: [Int: MDTable.Layout] = [:]
    var tableCacheVersion = -1

    struct HeightsKey: Equatable {
        let version: Int
        let layoutGeneration: Int
        let rawGeneration: Int
        let lineHeight: CGFloat
        let width: Int
        let imageGeneration: Int
        let rowCount: Int
        let wrapWidth: Int?
    }

    struct DecoKey: Hashable {
        let bytesHash: Int
        let length: Int
        let cls: MDLineClass
        let raw: Bool
        let table: MDTable.Layout?
        /// Width headings are fitted to (wrapped views only, else 0).
        let fit: Int
    }
}

extension EditorView {
    /// True when this view renders Markdown inline.
    var isMarkdownLive: Bool {
        style.markdownLivePreview && editor.language.id == "markdown" && !editor.isLargeFile
            && editor.buffer.lineCount <= MarkdownBlockMap.maxLines
    }

    /// The live preview state with up-to-date block classes, or nil when not live.
    func markdownState() -> MarkdownLiveState? {
        guard isMarkdownLive else { return nil }
        let st: MarkdownLiveState
        if let s = markdownStorage { st = s } else {
            st = MarkdownLiveState()
            st.images.onChange = { [weak self] in self?.markdownImagesChanged() }
            markdownStorage = st
        }
        if st.blocks.version != editor.version || st.blocks.classes.count != editor.buffer.lineCount {
            st.blocks.rebuild(editor.buffer, version: editor.version)
            st.lastObservedVersion = editor.version
        }
        return st
    }

    /// Keeps block classes in step with an edit (incrementally when they were current).
    func markdownEditorDidChange(_ change: EditorChange) {
        guard let st = markdownStorage else { return }
        defer { st.lastObservedVersion = change.version }
        guard isMarkdownLive, st.blocks.version != change.version else { return }
        if st.blocks.version == st.lastObservedVersion && st.blocks.classes.count == change.oldBuffer.lineCount {
            st.blocks.apply(change)
        }
    }

    func markdownImagesChanged() {
        let anchor = scrollAnchor()
        markdownStorage?.heights = nil
        markdownStorage?.heightsKey = nil
        visibleRowsCacheKey = nil
        restoreScrollAnchor(anchor)
        updateScrollers()
        needsDisplay = true
    }

    // MARK: Raw lines

    /// Recomputes which lines show raw Markdown (lines with a caret or selection, widened to the
    /// code block or table around them). Returns true when that changed.
    @discardableResult
    func markdownRefreshRaw(force: Bool = false) -> Bool {
        guard let st = markdownState() else { return false }
        let sel = editor.selections
        if !force && st.rawVersion == editor.version && st.rawSelections == sel { return false }
        let ranges = Self.rawLineRanges(selections: sel.all, buffer: editor.buffer, blocks: st.blocks)
        st.rawVersion = editor.version
        st.rawSelections = sel
        guard ranges != st.raw else { return false }
        st.raw = ranges
        st.rawGeneration += 1
        return true
    }

    nonisolated static func rawLineRanges(selections: [Selection], buffer: TextBuffer, blocks: MarkdownBlockMap) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        for s in selections {
            let a = buffer.line(at: s.lower)
            var b = buffer.line(at: s.upper)
            if !s.isEmpty && b > a && s.upper == buffer.lineStart(b) { b -= 1 }
            var lo = a, hi = b
            // A setext heading's underline shows with its text.
            if hi + 1 < blocks.classes.count && blocks.classes[hi + 1].kind == .setextUnderline { hi += 1 }
            for l in Set([a, b]) {
                if let r = blocks.codeBlock(containing: l) ?? blocks.table(containing: l) {
                    lo = min(lo, r.lowerBound); hi = max(hi, r.upperBound)
                }
            }
            out.append(lo...hi)
        }
        out.sort { $0.lowerBound < $1.lowerBound }
        var merged: [ClosedRange<Int>] = []
        for r in out {
            if let last = merged.last, r.lowerBound <= last.upperBound + 1 {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, r.upperBound)
            } else { merged.append(r) }
        }
        return merged
    }

    func markdownIsRaw(_ line: Int, _ st: MarkdownLiveState) -> Bool {
        if st.rawVersion != editor.version { markdownRefreshRaw() }
        var a = 0, b = st.raw.count
        while a < b {
            let m = (a + b) / 2
            if st.raw[m].upperBound < line { a = m + 1 } else { b = m }
        }
        return a < st.raw.count && st.raw[a].contains(line)
    }

    // MARK: Decorations

    /// Render instructions for `line` (nil when not live).
    func markdownDeco(line: Int, bytes: [UInt8], bytesHash: Int? = nil) -> MDLineDeco? {
        guard let st = markdownState(), line < st.blocks.classes.count else { return nil }
        let cls = st.blocks.classes[line]
        let raw = markdownIsRaw(line, st)
        let table = cls.isTable && !raw ? markdownTableLayout(line, st) : nil
        let wrapping = display.wrapWidth != nil
        let fit = cls.kind == .heading && wrapping ? Int(textAreaWidth) : 0
        let key = MarkdownLiveState.DecoKey(bytesHash: bytesHash ?? EditorView.hashBytes(bytes), length: bytes.count, cls: cls, raw: raw,
                                            table: table, fit: fit)
        if let d = st.decoCache[key] { return d }
        if st.decoCache.count > 4000 { st.decoCache.removeAll(keepingCapacity: true) }
        var d = MDInline.decorate(bytes, cls: cls, raw: raw, table: table)
        if fit > 0 && d.scale > 1, let wrapCols = display.wrapWidth {
            // Wrap breaks are computed for the base font: shrink a long heading so its rows fit.
            // Measured on the raw text so the size doesn't change when the caret enters the line.
            let cols = min(wrapCols, MDTable.renderedWidth(bytes, 0..<bytes.count, hidden: [], replacements: []))
            if cols > 0 { d.scale = max(1, min(d.scale, CGFloat(fit) / (CGFloat(cols) * metrics.charWidth))) }
        }
        d.id = d.contentHash | 1
        st.decoCache[key] = d
        return d
    }

    /// Column layout of the table around `line`.
    func markdownTableLayout(_ line: Int, _ st: MarkdownLiveState) -> MDTable.Layout? {
        guard let t = st.blocks.table(containing: line) else { return nil }
        if st.tableCacheVersion != editor.version { st.tableCache.removeAll(); st.tableCacheVersion = editor.version }
        if let l = st.tableCache[t.lowerBound] { return l }
        let layout = Self.tableLayout(lines: t, buffer: editor.buffer, classes: st.blocks.classes)
        st.tableCache[t.lowerBound] = layout
        return layout
    }

    nonisolated static func tableLayout(lines t: ClosedRange<Int>, buffer: TextBuffer, classes: [MDLineClass]) -> MDTable.Layout {
        var rows: [[Int]] = []
        var aligns: [MDTable.Alignment] = []
        let hi = min(t.upperBound, t.lowerBound + 2000)
        buffer.forEachLine(t.lowerBound..<(hi + 1)) { l, _, b in
            let cls = classes[l]
            if cls.kind == .tableDelimiter {
                aligns = MDTable.alignments(b)
            } else {
                let d = MDInline.decorate(b, cls: cls, raw: false, table: nil)
                rows.append(MDTable.split(b).cells.map { MDTable.renderedWidth(b, $0, hidden: d.hidden, replacements: []) })
            }
            return true
        }
        return MDTable.layout(rows: rows, alignments: aligns, lines: t)
    }

    // MARK: Row heights

    /// Current height table (nil when not live: every row is `lineHeight` tall).
    func markdownHeights() -> MDHeights? {
        guard let st = markdownState() else { return nil }
        if st.rawVersion != editor.version { markdownRefreshRaw() }
        let d = display
        let key = MarkdownLiveState.HeightsKey(version: editor.version, layoutGeneration: layoutCache.generation, rawGeneration: st.rawGeneration,
                                               lineHeight: lineHeight, width: Int(textAreaWidth), imageGeneration: st.images.generation,
                                               rowCount: d.rowCount, wrapWidth: d.wrapWidth)
        if let h = st.heights, st.heightsKey == key { return h }
        let h = computeMarkdownHeights(st, display: d)
        st.heights = h
        st.heightsKey = key
        return h
    }

    private func computeMarkdownHeights(_ st: MarkdownLiveState, display d: DisplayMap) -> MDHeights {
        let lh = lineHeight
        let classes = st.blocks.classes
        let n = classes.count
        var rowH = [CGFloat](repeating: lh, count: n)
        var tail = [CGFloat](repeating: 0, count: n)
        var extras = [CGFloat](repeating: 0, count: n)
        let compact = ceil(lh * MDRender.compactFactor)
        for line in 0..<n {
            let c = classes[line]
            var h = lh
            switch c.kind {
            case .heading:
                var scale = MDRender.headingScale(Int(c.level))
                if d.wrapWidth != nil { scale = markdownDeco(line: line, bytes: editor.buffer.lineBytes(line))?.scale ?? scale }
                h = ceil(lh * scale)
            case .fenceOpen, .fenceClose, .setextUnderline, .tableDelimiter:
                if !markdownIsRaw(line, st) { h = compact }
            default: break
            }
            var t: CGFloat = 0
            if c.hasImage && !c.isCodeBlock {
                let bytes = editor.buffer.lineBytes(line)
                if let deco = markdownDeco(line: line, bytes: bytes), !deco.images.isEmpty {
                    t = markdownImagesHeight(deco.images)
                    if deco.isVisuallyEmpty(lineLength: bytes.count) { h = 0 }
                }
            }
            guard h != lh || t != 0 else { continue }
            rowH[line] = h
            tail[line] = t
            if d.isHidden(line) { continue }
            extras[line] = CGFloat(d.rows(inLine: line)) * (h - lh) + t
        }
        return MDHeights(lineHeight: lh, rowH: rowH, tail: tail, extras: extras)
    }

    /// Largest size an image may be drawn at.
    var markdownImageMaxSize: CGSize {
        CGSize(width: max(40, textAreaWidth - 24), height: MDRender.imageMaxHeight)
    }

    func markdownImageSource(_ ref: MDImageRef) -> MDImageSource {
        MDImageSource.resolve(ref.src, documentDirectory: style.documentDirectory)
    }

    /// Drawn size of an image (or its placeholder).
    func markdownImageSize(_ ref: MDImageRef) -> (size: CGSize, placeholder: Bool) {
        let maxSize = markdownImageMaxSize
        if case .file(let url) = markdownImageSource(ref), let s = markdownStorage?.images.size(of: url) {
            return (mdFitImageSize(s, maxWidth: maxSize.width, maxHeight: maxSize.height), false)
        }
        return (CGSize(width: min(maxSize.width, 360), height: ceil(lineHeight * 1.6)), true)
    }

    func markdownImagesHeight(_ refs: [MDImageRef]) -> CGFloat {
        var h: CGFloat = 0
        for r in refs { h += markdownImageSize(r).size.height + MDRender.imageSpacing }
        return h + MDRender.imageSpacing
    }

    // MARK: Interaction

    /// The task checkbox drawn at `p` (view coordinates): the `[ ]` / `[x]` bytes in the buffer.
    func markdownCheckbox(at p: NSPoint) -> Range<Int>? {
        guard isMarkdownLive, p.x >= gutterWidth else { return nil }
        let textX = textOriginX - scrollX
        for r in cachedVisibleRows() where p.y >= r.top && p.y < r.top + r.textHeight {
            guard let deco = r.deco, !deco.raw, let box = deco.checkbox else { continue }
            for m in r.layout.marks {
                guard case .checkbox = m.kind else { continue }
                if p.x >= textX + m.x0 - 2 && p.x <= textX + m.x1 + 2 { return (r.lineStart + box.lowerBound)..<(r.lineStart + box.upperBound) }
            }
        }
        return nil
    }

    /// Toggles a task checkbox (`[ ]` <-> `[x]`) as one undoable edit, keeping the selections.
    public func toggleMarkdownTask(_ box: Range<Int>) {
        guard box.count == 3, let mid = editor.buffer.byte(at: box.lowerBound + 1) else { return }
        let checked = mid != UInt8(ascii: " ")
        editor.closeUndoGroup()
        editor.transact([TextEdit(range: (box.lowerBound + 1)..<(box.lowerBound + 2), string: checked ? " " : "x")],
                        selections: editor.selections, kind: .other)
        editor.closeUndoGroup()
    }

    /// The link under `p`: the destination as written and the link text's buffer range.
    func markdownLink(at p: NSPoint) -> (url: String, range: Range<Int>)? {
        guard isMarkdownLive, p.x >= gutterWidth else { return nil }
        let off = offset(at: p)
        let line = editor.buffer.line(at: off)
        let start = editor.buffer.lineStart(line)
        let bytes = editor.buffer.lineBytes(line)
        // Only over the text itself, not the empty space after the line.
        if off >= start + bytes.count && caretRect(for: off).maxX < p.x - metrics.charWidth { return nil }
        guard let deco = markdownDeco(line: line, bytes: bytes) else { return nil }
        let col = off - start
        for l in deco.links where l.textRange.contains(col) || (l.textRange.upperBound == col && col > l.textRange.lowerBound && off < start + bytes.count) {
            return (l.url, (start + l.textRange.lowerBound)..<(start + l.textRange.upperBound))
        }
        return nil
    }

    /// How a link destination opens: web/mail links in the default app, local files revealed.
    enum MarkdownLinkTarget: Equatable {
        case open(URL)
        case reveal(URL)
        case none
    }

    nonisolated static func markdownLinkTarget(_ raw: String, documentDirectory: URL?) -> MarkdownLinkTarget {
        let s = raw.trimmingCharacters(in: .whitespaces)
        let lower = s.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            guard let u = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "") else { return .none }
            return .open(u)
        }
        if s.hasPrefix("#") || s.isEmpty { return .none }
        if case .file(let url) = MDImageSource.resolve(String(s.split(separator: "#", maxSplits: 1).first ?? ""), documentDirectory: documentDirectory) {
            return .reveal(url)
        }
        return .none
    }

    func openMarkdownLink(_ raw: String) {
        switch Self.markdownLinkTarget(raw, documentDirectory: style.documentDirectory) {
        case .open(let u): NSWorkspace.shared.open(u)
        case .reveal(let u):
            if FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.activateFileViewerSelecting([u]) } else { NSSound.beep() }
        case .none: NSSound.beep()
        }
    }

    // MARK: Drawing

    /// Backgrounds drawn under the text: code blocks, inline code, table headers.
    func drawMarkdownBackgrounds(_ ctx: CGContext, rows: [VisibleRow], textX: CGFloat) {
        let colors = MDRender.Colors(theme: theme)
        let right = bounds.width - scrollerThickness - 8
        for r in rows {
            guard let deco = r.deco else { continue }
            switch deco.block {
            case .code:
                ctx.setFillColor(colors.codeBackground.cgColor)
                ctx.fill(NSRect(x: textX - 6 + scrollX, y: r.top, width: max(0, right - (textX - 6 + scrollX)), height: r.height))
            case .tableRow(header: true) where !deco.raw:
                let borders = markdownTableBorders(r, textX: textX)
                if let x0 = borders.min(), let x1 = borders.max() {
                    ctx.setFillColor(colors.codeBackground.cgColor)
                    ctx.fill(NSRect(x: x0, y: r.top, width: x1 - x0, height: r.height))
                }
            default: break
            }
            if !r.layout.codeSpans.isEmpty {
                ctx.setFillColor(colors.codeBackground.cgColor)
                let h = min(r.textHeight, (r.layout.ascent + r.layout.descent) + 4)
                let y = r.top + (r.textHeight - h) / 2
                for s in r.layout.codeSpans {
                    let rect = NSRect(x: textX + s.lowerBound - 2, y: y, width: s.upperBound - s.lowerBound + 4, height: h)
                    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
                    ctx.fillPath()
                }
            }
        }
    }

    /// Overlays drawn over the text: quote bars, rules, checkboxes, table grids and images.
    func drawMarkdownOverlays(_ ctx: CGContext, rows: [VisibleRow], textX: CGFloat) {
        let colors = MDRender.Colors(theme: theme)
        let right = bounds.width - scrollerThickness - 12
        let classes = markdownStorage?.blocks.classes ?? []
        for r in rows {
            guard let deco = r.deco else { continue }
            // Quote bars (one per nesting level), full row height so consecutive lines join.
            for m in r.layout.marks {
                guard case .quoteBar = m.kind else { continue }
                ctx.setFillColor(colors.accent.withAlpha(0.55).cgColor)
                ctx.fill(NSRect(x: floor(textX + m.x0 + 1), y: r.top, width: 3, height: r.height))
            }
            if deco.raw { drawMarkdownImages(ctx, row: r, deco: deco, textX: textX); continue }
            switch deco.block {
            case .hr:
                ctx.setFillColor(colors.border.cgColor)
                ctx.fill(NSRect(x: textX + r.layout.xOffset, y: floor(r.top + r.height / 2), width: max(0, right - textX), height: 1))
            case .tableDelimiter, .setextUnderline:
                break
            case .tableRow(let header):
                let borders = markdownTableBorders(r, textX: textX)
                guard let x0 = borders.min(), let x1 = borders.max() else { break }
                ctx.setFillColor(colors.border.cgColor)
                for x in borders { ctx.fill(NSRect(x: x, y: r.top, width: 1, height: r.height)) }
                if header { ctx.fill(NSRect(x: x0, y: r.top, width: x1 - x0 + 1, height: 1)) }
                let next = r.line + 1 < classes.count ? classes[r.line + 1] : nil
                let isLast = !(next.map { $0.kind == .tableRow || $0.kind == .tableDelimiter } ?? false)
                ctx.setFillColor((isLast ? colors.border : colors.border.withAlpha(0.12)).cgColor)
                ctx.fill(NSRect(x: x0, y: r.top + r.height - 1, width: x1 - x0 + 1, height: 1))
                if header, next?.kind == .tableDelimiter {
                    // The (hidden, compact) delimiter row below draws nothing: thicken this edge.
                    ctx.setFillColor(colors.border.cgColor)
                    ctx.fill(NSRect(x: x0, y: r.top + r.height - 1, width: x1 - x0 + 1, height: 1))
                }
            default: break
            }
            // Table delimiter row (compact): continue the column borders through it.
            if deco.block == .tableDelimiter, r.line > 0, let above = rows.first(where: { $0.line == r.line - 1 && $0.isLastRowOfLine }) {
                ctx.setFillColor(colors.border.cgColor)
                for m in above.layout.marks {
                    guard case .tableGap(let bs) = m.kind else { continue }
                    for b in bs { ctx.fill(NSRect(x: floor(textX + m.x0 + (CGFloat(b) + 0.5) * m.spaceWidth), y: r.top, width: 1, height: r.height)) }
                }
            }
            for m in r.layout.marks {
                guard case .checkbox(let checked) = m.kind else { continue }
                let size = min(14, max(9, r.textHeight * 0.55))
                let rect = NSRect(x: floor(textX + (m.x0 + m.x1) / 2 - size / 2), y: floor(r.top + (r.textHeight - size) / 2), width: size, height: size)
                let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                if checked {
                    ctx.setFillColor(colors.accent.cgColor)
                    ctx.addPath(path); ctx.fillPath()
                    let check = CGMutablePath()
                    check.move(to: CGPoint(x: rect.minX + size * 0.24, y: rect.midY))
                    check.addLine(to: CGPoint(x: rect.minX + size * 0.43, y: rect.maxY - size * 0.26))
                    check.addLine(to: CGPoint(x: rect.maxX - size * 0.22, y: rect.minY + size * 0.27))
                    ctx.setStrokeColor(theme.background.cgColor)
                    ctx.setLineWidth(1.8)
                    ctx.setLineCap(.round); ctx.setLineJoin(.round)
                    ctx.addPath(check); ctx.strokePath()
                } else {
                    ctx.setStrokeColor(theme.foreground.withAlpha(0.55).cgColor)
                    ctx.setLineWidth(1.2)
                    ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 3, cornerHeight: 3, transform: nil))
                    ctx.strokePath()
                }
            }
            drawMarkdownImages(ctx, row: r, deco: deco, textX: textX)
        }
    }

    /// x positions of a rendered table row's column borders (none for wrapped rows).
    func markdownTableBorders(_ r: VisibleRow, textX: CGFloat) -> [CGFloat] {
        guard r.isLastRowOfLine && r.subrow == 0 else { return [] }
        return r.layout.marks.flatMap { m -> [CGFloat] in
            guard case .tableGap(let bs) = m.kind else { return [] }
            return bs.map { floor(textX + m.x0 + (CGFloat($0) + 0.5) * m.spaceWidth) }
        }
    }

    func drawMarkdownImages(_ ctx: CGContext, row r: VisibleRow, deco: MDLineDeco, textX: CGFloat) {
        guard !deco.images.isEmpty, r.isLastRowOfLine, let st = markdownStorage else { return }
        var y = r.top + r.textHeight + MDRender.imageSpacing
        for ref in deco.images {
            let (size, placeholder) = markdownImageSize(ref)
            let x = textX + max(0, min(r.layout.x(forByte: ref.range.lowerBound), markdownImageMaxSize.width - size.width))
            let rect = NSRect(x: floor(x), y: floor(y), width: size.width, height: size.height)
            if !placeholder, case .file(let url) = markdownImageSource(ref), let img = st.images.image(at: url) {
                ctx.saveGState()
                // Flipped view: draw the CGImage upright.
                ctx.translateBy(x: rect.minX, y: rect.maxY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.interpolationQuality = .high
                ctx.draw(img, in: CGRect(origin: .zero, size: rect.size))
                ctx.restoreGState()
            } else {
                ctx.setFillColor(theme.foreground.withAlpha(0.05).cgColor)
                ctx.setStrokeColor(theme.foreground.withAlpha(0.25).cgColor)
                ctx.setLineWidth(1)
                let path = CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil)
                ctx.addPath(path); ctx.fillPath()
                ctx.addPath(path); ctx.strokePath()
                let label: String
                switch markdownImageSource(ref) {
                case .remote: label = "Remote image (not loaded): " + (ref.alt.isEmpty ? ref.src : ref.alt)
                case .file where !placeholder: label = ref.alt.isEmpty ? "Loading…" : ref.alt
                case .file, .unresolved: label = "Image not found: " + ref.src
                }
                let attr = NSAttributedString(string: label, attributes: [
                    .font: NSFont.systemFont(ofSize: max(10, metrics.font.pointSize - 1)),
                    .foregroundColor: theme.foreground.withAlpha(0.6).nsColor,
                ])
                let line = CTLineCreateWithAttributedString(attr)
                ctx.saveGState()
                ctx.clip(to: rect.insetBy(dx: 8, dy: 2))
                ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
                ctx.textPosition = CGPoint(x: rect.minX + 10, y: rect.midY + 4)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }
            y += size.height + MDRender.imageSpacing
        }
    }
}
