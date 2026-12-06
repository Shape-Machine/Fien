import AppKit
import FienBuffer
import FienEditor
import FienSyntax
import FienTheme

extension EditorView {
    struct VisibleRow {
        let row: Int
        let line: Int
        let subrow: Int
        let lineStart: Int
        let bytes: [UInt8]
        let breaks: DisplayMap.WrapBreaks
        let layout: RowLayout
        let top: CGFloat
        let isLastRowOfLine: Bool
        /// Full row height (text plus images below it in the live preview).
        var height: CGFloat
        /// Height of the text part (caret, selection, current line).
        var textHeight: CGFloat
        /// Text baseline offset from `top`.
        var baseline: CGFloat
        /// Markdown live preview instructions for the row's line.
        var deco: MDLineDeco? = nil
    }

    /// Everything `collectVisibleRows` depends on. Layout-affecting changes (theme, font, folds,
    /// wrap) go through `layoutCache.invalidateAll()`, which bumps its generation.
    struct VisibleRowsKey: Equatable {
        let version: Int
        let layoutGeneration: Int
        let highlightRevision: Int
        let hasHighlighter: Bool
        let scrollY: CGFloat
        let size: NSSize
        let rowCount: Int
        let wrapWidth: Int?
        let tabSize: Int
        let lineHeight: CGFloat
        /// Live preview state that changes row layout (-1 when off).
        var markdown: Int = -1
    }

    struct GutterNumberKey: Hashable {
        let number: Int
        let active: Bool
    }

    /// Index range of rows (laid out contiguously from `firstTop`, each `lineHeight` tall)
    /// that intersect the vertical span `minY..<maxY`.
    nonisolated static func rowIndices(intersecting minY: CGFloat, _ maxY: CGFloat, count: Int, firstTop: CGFloat, lineHeight: CGFloat) -> Range<Int> {
        guard count > 0, lineHeight > 0, maxY > minY, !minY.isNaN, !maxY.isNaN else { return 0..<0 }
        // Clamp in floating point first: dirty rects can be huge/infinite (e.g. layer rendering).
        let n = CGFloat(count)
        let loF = min(max(floor((minY - firstTop) / lineHeight), 0), n)
        let hiF = min(max(ceil((maxY - firstTop) / lineHeight), 0), n)
        let lo = Int(loF), hi = Int(hiF)
        return lo < hi ? lo..<hi : 0..<0
    }

    var visibleRowsKey: VisibleRowsKey {
        var k = VisibleRowsKey(version: editor.version, layoutGeneration: layoutCache.generation, highlightRevision: highlightRevision,
                               hasHighlighter: highlighter != nil, scrollY: scrollY, size: bounds.size, rowCount: display.rowCount,
                               wrapWidth: display.wrapWidth, tabSize: editor.config.tabSize, lineHeight: lineHeight)
        if let st = markdownState() {
            if st.rawVersion != editor.version { markdownRefreshRaw() }
            k.markdown = st.rawGeneration &* 1_000_003 &+ st.images.generation
        }
        return k
    }

    /// Visible rows, reused across redraws that don't change the text, layout or viewport
    /// (caret blink, hover, selection changes).
    func cachedVisibleRows() -> [VisibleRow] {
        let key = visibleRowsKey
        if key == visibleRowsCacheKey { return visibleRowsCache }
        visibleRowsCache = collectVisibleRows()
        visibleRowsCacheKey = key
        return visibleRowsCache
    }

    func cachedMatchingBracket() -> (bracket: Int, target: Int)? {
        let head = editor.selections.primary.head
        if let k = bracketCacheKey, k.version == editor.version, k.head == head { return bracketCache }
        bracketCache = editor.matchingBracket(near: head)
        bracketCacheKey = (editor.version, head)
        return bracketCache
    }

    func cachedIsFoldable(_ line: Int) -> Bool {
        if foldableCacheVersion != editor.version || foldableCache.count > 4096 {
            foldableCache.removeAll(keepingCapacity: true)
            foldableCacheVersion = editor.version
        }
        if let v = foldableCache[line] { return v }
        let v = editor.isFoldable(line: line)
        foldableCache[line] = v
        return v
    }

    func gutterNumberLine(_ number: Int, active: Bool, font: NSFont) -> (line: CTLine, width: CGFloat) {
        // Theme and font changes bump the layout generation.
        if gutterNumberGeneration != layoutCache.generation || gutterNumberCache.count > 4096 {
            gutterNumberCache.removeAll(keepingCapacity: true)
            gutterNumberGeneration = layoutCache.generation
        }
        let key = GutterNumberKey(number: number, active: active)
        if let c = gutterNumberCache[key] { return c }
        let attr = NSAttributedString(string: String(number), attributes: [
            .font: font,
            .foregroundColor: (active ? theme.gutterActiveForeground : theme.gutterForeground).nsColor,
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let entry = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        gutterNumberCache[key] = entry
        return entry
    }

    func spansForVisible(_ range: Range<Int>) -> [HighlightSpan] {
        guard let h = highlighter else { return [] }
        if let key = highlightCacheKey, key.version == editor.version, key.range == range { return highlightCache }
        highlightCache = h.highlights(in: range)
        highlightCacheKey = (editor.version, range)
        return highlightCache
    }

    func collectVisibleRows() -> [VisibleRow] {
        let rows = visibleRowRange
        guard !rows.isEmpty else { return [] }
        let buf = editor.buffer
        let display = self.display
        var result: [VisibleRow] = []
        let firstLine = display.location(ofRow: rows.lowerBound).line
        let lastLine = display.location(ofRow: rows.upperBound - 1).line
        let visibleBytes = buf.lineStart(firstLine)..<buf.lineRange(lastLine).upperBound
        let allSpans = visibleBytes.count < 4 << 20 ? spansForVisible(visibleBytes) : []
        var cachedLine = -1
        var cachedBytes: [UInt8] = []
        var cachedHash = 0
        var cachedStart = 0
        var cachedBreaks = DisplayMap.WrapBreaks(starts: [0], indent: 0)
        var lineSpans: [HighlightSpan] = []
        let heights = markdownHeights()
        var deco: MDLineDeco?
        for row in rows {
            let (line, sub) = display.location(ofRow: row)
            if line != cachedLine {
                cachedLine = line
                cachedStart = buf.lineStart(line)
                cachedBytes = buf.lineBytes(line)
                cachedHash = EditorView.hashBytes(cachedBytes)
                cachedBreaks = display.breaks(forLine: line, bytes: cachedBytes)
                let lineEnd = cachedStart + cachedBytes.count
                lineSpans = allSpans.filter { $0.range.lowerBound <= lineEnd && $0.range.upperBound > cachedStart }
                deco = heights != nil ? markdownDeco(line: line, bytes: cachedBytes, bytesHash: cachedHash) : nil
            }
            let layout = rowLayout(subrow: sub, bytes: cachedBytes, breaks: cachedBreaks, lineStart: cachedStart, spans: lineSpans, bytesHash: cachedHash,
                                   deco: deco)
            if !style.wordWrap { maxLineWidthSeen = max(maxLineWidthSeen, layout.width + layout.xOffset) }
            var vr = VisibleRow(row: row, line: line, subrow: sub, lineStart: cachedStart, bytes: cachedBytes, breaks: cachedBreaks,
                                layout: layout, top: rowTop(row), isLastRowOfLine: sub >= cachedBreaks.starts.count - 1,
                                height: lineHeight, textHeight: lineHeight, baseline: metrics.baseline, deco: deco)
            if let heights {
                let g = rowGeometry(row, heights)
                vr.height = g.height
                vr.textHeight = g.textHeight
                if g.textHeight != lineHeight && g.textHeight > 0 {
                    vr.baseline = floor((g.textHeight - (layout.ascent + layout.descent)) / 2 + layout.ascent)
                }
            }
            result.append(vr)
        }
        return result
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Everything below only draws rows near dirtyRect; never paint outside it.
        ctx.clip(to: dirtyRect)
        ctx.setFillColor(theme.background.cgColor)
        ctx.fill(dirtyRect)

        let allRows = cachedVisibleRows()
        // Only rows touching the dirty rect (padded by a row for strokes/markers that overhang).
        let pad = lineHeight
        let idx: Range<Int>
        if markdownStorage != nil && isMarkdownLive {
            // Rows of different heights: scan (only the visible rows).
            let lo = allRows.firstIndex { $0.top + $0.height >= dirtyRect.minY - pad } ?? allRows.count
            let hi = allRows.lastIndex { $0.top <= dirtyRect.maxY + pad }.map { $0 + 1 } ?? lo
            idx = lo < hi ? lo..<hi : lo..<lo
        } else {
            idx = EditorView.rowIndices(intersecting: dirtyRect.minY - pad, dirtyRect.maxY + pad, count: allRows.count,
                                        firstTop: allRows.first?.top ?? 0, lineHeight: lineHeight)
        }
        let rows = Array(allRows[idx])
        let selections = editor.selections.all
        let focused = isFirstResponderCached && window?.isKeyWindow == true
        let textX = textOriginX - scrollX
        let gw = gutterWidth

        // Text area clip.
        ctx.saveGState()
        ctx.clip(to: NSRect(x: gw, y: 0, width: bounds.width - gw, height: bounds.height))

        // Current line highlight.
        if style.highlightCurrentLine {
            var lines = Set<Int>()
            for s in selections where s.isEmpty { lines.insert(editor.buffer.line(at: s.head)) }
            ctx.setFillColor(theme.lineHighlight.cgColor)
            for r in rows where lines.contains(r.line) {
                ctx.fill(NSRect(x: gw, y: r.top, width: bounds.width - gw, height: r.textHeight))
            }
        }

        // Live preview backgrounds (code blocks, inline code).
        if markdownStorage != nil && isMarkdownLive { drawMarkdownBackgrounds(ctx, rows: rows, textX: textX) }

        // Rulers.
        if !style.rulers.isEmpty {
            ctx.setFillColor(theme.ruler.cgColor)
            for col in style.rulers {
                let x = floor(textX + CGFloat(col) * metrics.charWidth)
                ctx.fill(NSRect(x: x, y: 0, width: 1, height: bounds.height))
            }
        }

        // Find matches and word highlights.
        drawRanges(ctx, rows: rows, ranges: decorations.wordHighlights, fill: theme.wordHighlight, stroke: nil, textX: textX)
        drawRanges(ctx, rows: rows, ranges: decorations.findMatches, fill: theme.findMatch, stroke: theme.findMatchBorder, textX: textX)
        if let cur = decorations.currentFindMatch {
            drawRanges(ctx, rows: rows, ranges: [cur], fill: theme.findMatchActive, stroke: theme.findMatchBorder, textX: textX)
        }

        // Selections.
        let selColor = focused ? theme.selection : theme.inactiveSelection
        ctx.setFillColor(selColor.cgColor)
        for r in rows {
            let rowLo = r.lineStart + r.layout.byteStart
            let rowHi = r.lineStart + r.layout.byteEnd
            for s in selections where !s.isEmpty {
                let lo = max(s.lower, rowLo), hi = min(s.upper, rowHi)
                let continuesPastLine = s.upper > r.lineStart + r.bytes.count && r.isLastRowOfLine
                let continuesPastRow = s.upper > rowHi && !r.isLastRowOfLine
                guard lo < hi || (continuesPastLine && s.lower <= rowHi) || (continuesPastRow && s.lower <= rowHi) else { continue }
                let x0 = textX + r.layout.x(forByte: lo - r.lineStart)
                var x1 = textX + r.layout.x(forByte: max(lo, hi) - r.lineStart)
                if continuesPastLine { x1 += metrics.charWidth * 0.6 }
                if continuesPastRow { x1 = max(x1, textX + r.layout.xOffset + r.layout.width) }
                ctx.fill(NSRect(x: x0, y: r.top, width: max(1, x1 - x0), height: r.textHeight))
            }
        }

        // Snippet placeholders.
        if !decorations.snippetPlaceholders.isEmpty {
            drawRanges(ctx, rows: rows, ranges: decorations.snippetPlaceholders, fill: nil, stroke: theme.accent.withAlpha(0.7), textX: textX)
        }

        // Indent guides.
        // (needs preceding rows: blank lines inherit the previous indent)
        if style.indentGuides { drawIndentGuides(ctx, rows: Array(allRows[..<idx.upperBound]), from: idx.lowerBound, textX: textX) }

        // Bracket match.
        if !rows.isEmpty, let m = cachedMatchingBracket() {
            drawRanges(ctx, rows: rows, ranges: [m.bracket..<(m.bracket + 1), m.target..<(m.target + 1)], fill: theme.bracketMatch, stroke: nil, textX: textX)
        }

        // Text.
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for r in rows {
            ctx.textPosition = CGPoint(x: textX + r.layout.xOffset, y: r.top + r.baseline)
            CTLineDraw(r.layout.ctLine, ctx)
        }

        // Live preview overlays (quote bars, rules, checkboxes, tables, images).
        if markdownStorage != nil && isMarkdownLive { drawMarkdownOverlays(ctx, rows: rows, textX: textX) }

        // Whitespace markers.
        if style.whitespace != .none { drawWhitespace(ctx, rows: rows, selections: selections, textX: textX) }

        // Fold placeholders.
        drawFoldPlaceholders(ctx, rows: rows, textX: textX)

        // Diagnostics and spelling.
        drawSquiggles(ctx, rows: rows, textX: textX)

        // Marked text underline (IME).
        if let mr = markedBytes {
            drawUnderline(ctx, rows: rows, range: mr, color: theme.foreground, thick: true, textX: textX)
        }

        // Carets.
        if caretVisible || !style.cursorBlink, focused {
            ctx.setFillColor(theme.caret.cgColor)
            if let firstRow = rows.first, let lastRow = rows.last {
                let lineLo = firstRow.line, lineHi = lastRow.line
                for s in selections {
                    // Cull before the (layout-touching) geometry lookup.
                    let l = editor.buffer.line(at: s.head)
                    guard l >= lineLo && l <= lineHi else { continue }
                    let (row, x) = rowAndX(forOffset: s.head)
                    guard row >= firstRow.row && row <= lastRow.row else { continue }
                    let g = rows.first { $0.row == row }
                    ctx.fill(NSRect(x: floor(textX + x) - 1, y: g?.top ?? rowTop(row), width: 2, height: g?.textHeight ?? rowTextHeight(row)))
                }
            }
        } else if !focused && window?.isKeyWindow == true {
            // Hollow caret when the view isn't focused but the window is.
        }
        ctx.restoreGState()

        drawGutter(ctx, rows: rows)
    }

    func xRange(_ r: VisibleRow, _ range: Range<Int>, textX: CGFloat) -> (CGFloat, CGFloat)? {
        let rowLo = r.lineStart + r.layout.byteStart
        let rowHi = r.lineStart + r.layout.byteEnd
        let lo = max(range.lowerBound, rowLo), hi = min(range.upperBound, rowHi)
        guard lo < hi || (range.isEmpty && lo == hi && range.lowerBound >= rowLo && range.lowerBound <= rowHi) else { return nil }
        let x0 = textX + r.layout.x(forByte: lo - r.lineStart)
        let x1 = textX + r.layout.x(forByte: hi - r.lineStart)
        return (x0, max(x1, x0 + 2))
    }

    func drawRanges(_ ctx: CGContext, rows: [VisibleRow], ranges: [Range<Int>], fill: ThemeColor?, stroke: ThemeColor?, textX: CGFloat) {
        guard !ranges.isEmpty, let first = rows.first, let last = rows.last else { return }
        let lo = first.lineStart, hi = last.lineStart + last.bytes.count
        // Ranges are generally sorted; binary search to the first relevant one.
        var idx = 0
        var a = 0, b = ranges.count
        while a < b { let m = (a + b) / 2; if ranges[m].upperBound < lo { a = m + 1 } else { b = m } }
        idx = a
        while idx < ranges.count && ranges[idx].lowerBound <= hi {
            let range = ranges[idx]
            idx += 1
            for r in rows where r.textHeight > 1 {
                guard let (x0, x1) = xRange(r, range, textX: textX) else { continue }
                let rect = NSRect(x: x0, y: r.top + 1, width: x1 - x0, height: r.textHeight - 2)
                let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                if let fill {
                    ctx.setFillColor(fill.cgColor)
                    ctx.addPath(path)
                    ctx.fillPath()
                }
                if let stroke {
                    ctx.setStrokeColor(stroke.cgColor)
                    ctx.setLineWidth(1)
                    ctx.addPath(path)
                    ctx.strokePath()
                }
            }
        }
    }

    func drawIndentGuides(_ ctx: CGContext, rows: [VisibleRow], from firstDrawn: Int = 0, textX: CGFloat) {
        let tab = editor.config.tabSize
        let step = CGFloat(tab) * metrics.charWidth
        ctx.setFillColor(theme.indentGuide.cgColor)
        var lastIndent = 0
        for (i, r) in rows.enumerated() where r.subrow == 0 {
            var indent = 0
            var blank = true
            for b in r.bytes {
                if b == 32 { indent += 1 } else if b == 9 { indent += tab - indent % tab } else { blank = false; break }
            }
            if blank { indent = lastIndent } else { lastIndent = indent }
            guard i >= firstDrawn else { continue }
            var level = 1
            while CGFloat(level * tab) < CGFloat(indent) + 0.5 && level < 40 {
                let x = floor(textX + CGFloat(level) * step - step + 0.5)
                if level > 0 && level * tab <= indent - (blank ? 0 : 1) + 1 {
                    ctx.fill(NSRect(x: x, y: r.top, width: 1, height: r.height))
                }
                level += 1
            }
        }
    }

    func drawWhitespace(_ ctx: CGContext, rows: [VisibleRow], selections: [Selection], textX: CGFloat) {
        ctx.setFillColor(theme.whitespace.cgColor)
        let all = style.whitespace == .all
        for r in rows {
            let rowLo = r.lineStart + r.layout.byteStart
            for i in r.layout.byteStart..<r.layout.byteEnd {
                let b = r.bytes[i]
                guard b == 32 || b == 9 else { continue }
                let off = r.lineStart + i
                if !all && !selections.contains(where: { !$0.isEmpty && $0.range.contains(off) }) { continue }
                let x0 = textX + r.layout.x(forByte: i)
                let x1 = textX + r.layout.x(forByte: i + 1)
                let cy = r.top + r.textHeight / 2
                if b == 32 {
                    ctx.fillEllipse(in: NSRect(x: (x0 + x1) / 2 - 1, y: cy - 1, width: 2, height: 2))
                } else {
                    ctx.fill(NSRect(x: x0 + 2, y: cy, width: max(2, x1 - x0 - 4), height: 1))
                }
                _ = rowLo
            }
        }
    }

    /// The `⋯` placeholder drawn after a folded line: its label and rectangle (view coordinates).
    func foldPlaceholder(for r: VisibleRow, textX: CGFloat) -> (fold: Fold, line: CTLine, rect: NSRect)? {
        guard r.isLastRowOfLine, let f = display.fold(atHeader: r.line) else { return nil }
        let x = textX + r.layout.xOffset + r.layout.width + metrics.charWidth
        var label = " ⋯ "
        let endBytes = editor.buffer.lineBytes(f.end)
        let trimmed = String(decoding: endBytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if let c = trimmed.first, "})]".contains(c) || trimmed.hasPrefix("end") || trimmed.hasPrefix("</") { label += trimmed.count > 20 ? String(trimmed.prefix(20)) : trimmed }
        let attr = NSAttributedString(string: label, attributes: [.font: metrics.font, .foregroundColor: theme.foldPlaceholder.nsColor])
        let line = CTLineCreateWithAttributedString(attr)
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        return (f, line, NSRect(x: x, y: r.top + 2, width: w + 6, height: r.textHeight - 4))
    }

    /// The fold whose placeholder is under `p` (view coordinates), if any.
    func foldPlaceholder(at p: NSPoint) -> Fold? {
        guard p.x >= gutterWidth else { return nil }
        let textX = textOriginX - scrollX
        for r in cachedVisibleRows() where p.y >= r.top && p.y < r.top + r.height {
            if let ph = foldPlaceholder(for: r, textX: textX), ph.rect.insetBy(dx: -2, dy: -2).contains(p) { return ph.fold }
        }
        return nil
    }

    func drawFoldPlaceholders(_ ctx: CGContext, rows: [VisibleRow], textX: CGFloat) {
        for r in rows {
            guard let ph = foldPlaceholder(for: r, textX: textX) else { continue }
            ctx.setFillColor(theme.foldPlaceholder.withAlpha(0.15).cgColor)
            ctx.addPath(CGPath(roundedRect: ph.rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            ctx.fillPath()
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: ph.rect.minX + 3, y: r.top + r.baseline)
            CTLineDraw(ph.line, ctx)
        }
    }

    func drawSquiggles(_ ctx: CGContext, rows: [VisibleRow], textX: CGFloat) {
        var visibleDiagnostics: [DiagnosticMark] = []
        if !decorations.diagnostics.isEmpty, let f = rows.first, let l = rows.last {
            // Empty ranges are drawn one byte wide, hence `lo - 1`.
            visibleDiagnostics = diagnosticIndex.visible(f.lineStart - 1, l.lineStart + l.bytes.count)
        }
        for d in visibleDiagnostics.sorted(by: { $0.severity > $1.severity }) {
            let color: ThemeColor
            switch d.severity {
            case .error: color = theme.diagnosticError
            case .warning: color = theme.diagnosticWarning
            case .info: color = theme.diagnosticInfo
            case .hint: color = theme.diagnosticHint
            }
            var range = d.range
            if range.isEmpty { range = range.lowerBound..<(range.lowerBound + 1) }
            for r in rows where r.textHeight > 1 {
                guard let (x0, x1) = xRange(r, range, textX: textX) else { continue }
                if d.severity == .hint {
                    ctx.setFillColor(color.withAlpha(0.6).cgColor)
                    var x = x0
                    while x < x1 { ctx.fill(NSRect(x: x, y: r.top + r.textHeight - 2, width: 1, height: 1)); x += 3 }
                } else {
                    drawWave(ctx, from: x0, to: max(x1, x0 + metrics.charWidth), y: r.top + r.textHeight - 2.5, color: color)
                }
            }
        }
        for range in decorations.spellErrors {
            for r in rows where r.textHeight > 1 {
                guard let (x0, x1) = xRange(r, range, textX: textX) else { continue }
                ctx.setFillColor(theme.diagnosticError.withAlpha(0.85).cgColor)
                var x = x0
                while x < x1 { ctx.fillEllipse(in: NSRect(x: x, y: r.top + r.textHeight - 3, width: 2, height: 2)); x += 3.5 }
            }
        }
    }

    func drawWave(_ ctx: CGContext, from x0: CGFloat, to x1: CGFloat, y: CGFloat, color: ThemeColor) {
        let path = CGMutablePath()
        let amp: CGFloat = 1.3, period: CGFloat = 4
        path.move(to: CGPoint(x: x0, y: y))
        var x = x0
        var up = true
        while x < x1 {
            let nx = min(x + period / 2, x1)
            path.addQuadCurve(to: CGPoint(x: nx, y: y), control: CGPoint(x: (x + nx) / 2, y: up ? y - amp * 2 : y + amp * 2))
            up.toggle()
            x = nx
        }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(path)
        ctx.strokePath()
    }

    func drawUnderline(_ ctx: CGContext, rows: [VisibleRow], range: Range<Int>, color: ThemeColor, thick: Bool, textX: CGFloat) {
        ctx.setFillColor(color.cgColor)
        for r in rows where r.textHeight > 1 {
            guard let (x0, x1) = xRange(r, range, textX: textX) else { continue }
            ctx.fill(NSRect(x: x0, y: r.top + r.textHeight - 3, width: x1 - x0, height: thick ? 2 : 1))
        }
    }

    func drawGutter(_ ctx: CGContext, rows: [VisibleRow]) {
        let gw = gutterWidth
        ctx.setFillColor(theme.gutterBackground.cgColor)
        ctx.fill(NSRect(x: 0, y: 0, width: gw, height: bounds.height))
        var caretLines = Set<Int>()
        for s in editor.selections.all { caretLines.insert(editor.buffer.line(at: s.head)) }

        // Diagnostics per line (most severe).
        var diagByLine: [Int: DiagnosticSeverity] = [:]
        if !decorations.diagnostics.isEmpty, let f = rows.first, let l = rows.last {
            let lo = f.lineStart, hi = l.lineStart + l.bytes.count
            for d in diagnosticIndex.visible(lo, hi) {
                let line = editor.buffer.line(at: d.range.lowerBound)
                if let cur = diagByLine[line], cur <= d.severity { continue }
                diagByLine[line] = d.severity
            }
        }

        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: max(9, metrics.font.pointSize - 1), weight: .regular)
        let foldX = gw - 16
        for r in rows where r.subrow == 0 {
            if style.showLineNumbers {
                let active = caretLines.contains(r.line)
                let (line, w) = gutterNumberLine(r.line + 1, active: active, font: numberFont)
                ctx.textPosition = CGPoint(x: foldX - 4 - w, y: r.top + r.baseline)
                CTLineDraw(line, ctx)
            }
            // Fold chevrons: always for folded lines, on hover for foldable ones.
            let folded = display.fold(atHeader: r.line) != nil
            if folded || (gutterHover && cachedIsFoldable(r.line)) {
                drawChevron(ctx, x: foldX + 3, y: r.top + r.textHeight / 2, expanded: !folded, color: folded ? theme.accent : theme.gutterForeground)
            }
            if let sev = diagByLine[r.line] {
                let c: ThemeColor = sev == .error ? theme.diagnosticError : sev == .warning ? theme.diagnosticWarning : theme.diagnosticInfo
                ctx.setFillColor(c.cgColor)
                ctx.fillEllipse(in: NSRect(x: 4, y: r.top + r.textHeight / 2 - 3, width: 6, height: 6))
            }
        }

        // Git marks.
        if style.showGitGutter && !decorations.gutterMarks.isEmpty, let first = rows.first, let last = rows.last {
            for m in decorations.gutterMarks {
                guard m.lines.upperBound >= first.line, m.lines.lowerBound <= last.line + 1 else { continue }
                let x = gw - 4
                switch m.kind {
                case .added, .modified:
                    let color = m.kind == .added ? theme.gitAdded : theme.gitModified
                    ctx.setFillColor(color.cgColor)
                    for r in rows where m.lines.contains(r.line) {
                        ctx.fill(NSRect(x: x, y: r.top, width: 3, height: r.height))
                    }
                case .deleted:
                    ctx.setFillColor(theme.gitDeleted.cgColor)
                    let line = m.lines.lowerBound
                    let y: CGFloat
                    if let r = rows.first(where: { $0.line == line && $0.subrow == 0 }) { y = r.top }
                    else if let r = rows.last(where: { $0.line == line - 1 }) { y = r.top + r.height }
                    else { continue }
                    let p = CGMutablePath()
                    p.move(to: CGPoint(x: x - 2, y: y - 4))
                    p.addLine(to: CGPoint(x: x + 4, y: y))
                    p.addLine(to: CGPoint(x: x - 2, y: y + 4))
                    p.closeSubpath()
                    ctx.addPath(p)
                    ctx.fillPath()
                }
            }
        }
    }

    func drawChevron(_ ctx: CGContext, x: CGFloat, y: CGFloat, expanded: Bool, color: ThemeColor) {
        let p = CGMutablePath()
        if expanded {
            p.move(to: CGPoint(x: x - 3.5, y: y - 1.5))
            p.addLine(to: CGPoint(x: x, y: y + 2))
            p.addLine(to: CGPoint(x: x + 3.5, y: y - 1.5))
        } else {
            p.move(to: CGPoint(x: x - 1.5, y: y - 3.5))
            p.addLine(to: CGPoint(x: x + 2, y: y))
            p.addLine(to: CGPoint(x: x - 1.5, y: y + 3.5))
        }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.4)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(p)
        ctx.strokePath()
    }
}
