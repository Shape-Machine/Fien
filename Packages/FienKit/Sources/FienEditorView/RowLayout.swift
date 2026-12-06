import AppKit
import CoreText
import FienEditor
import FienSyntax
import FienTheme

/// Layout of one visual row (a whole line, or one wrapped segment of it).
final class RowLayout {
    let byteStart: Int        // byte column within the line
    let byteEnd: Int          // exclusive
    let xOffset: CGFloat      // continuation indent
    let ctLine: CTLine
    let width: CGFloat
    /// byteToU16[i] = UTF-16 offset in the display string for byte column (byteStart + i).
    let byteToU16: [Int32]
    /// u16ToByte[j] = byte column for UTF-16 offset j.
    let u16ToByte: [Int32]
    let truncated: Bool
    let displayColumns: [Int32]   // display column at each byte (for whitespace/indent guides)
    /// Typographic ascent/descent of the built line (taller than the base font on headings).
    let ascent: CGFloat
    let descent: CGFloat
    /// Markdown live preview: drawn replacements (bullets, checkboxes, quote bars, table gaps)
    /// and inline code spans, as x ranges relative to the text origin.
    var marks: [RowMark] = []
    var codeSpans: [ClosedRange<CGFloat>] = []

    struct RowMark {
        let kind: MDReplacement.Kind
        let x0: CGFloat
        let x1: CGFloat
        /// Width of one space in the row's font (table borders are positioned in spaces).
        let spaceWidth: CGFloat
    }

    init(byteStart: Int, byteEnd: Int, xOffset: CGFloat, ctLine: CTLine, byteToU16: [Int32], u16ToByte: [Int32], truncated: Bool, displayColumns: [Int32]) {
        self.byteStart = byteStart
        self.byteEnd = byteEnd
        self.xOffset = xOffset
        self.ctLine = ctLine
        self.byteToU16 = byteToU16
        self.u16ToByte = u16ToByte
        self.truncated = truncated
        self.displayColumns = displayColumns
        var a: CGFloat = 0, d: CGFloat = 0
        self.width = CGFloat(CTLineGetTypographicBounds(ctLine, &a, &d, nil))
        self.ascent = a
        self.descent = d
    }

    /// X position (relative to the text origin) of a byte column in this row.
    func x(forByte column: Int) -> CGFloat {
        let rel = max(0, min(column - byteStart, byteToU16.count - 1))
        let u16 = CFIndex(byteToU16[rel])
        return xOffset + CTLineGetOffsetForStringIndex(ctLine, u16, nil)
    }

    /// Byte column nearest to x (relative to the text origin).
    func byte(forX x: CGFloat) -> Int {
        let local = x - xOffset
        if local <= 0 { return byteStart }
        if local >= width { return byteEnd }
        var idx = CTLineGetStringIndexForPosition(ctLine, CGPoint(x: local, y: 0))
        if idx == kCFNotFound { idx = 0 }
        idx = max(0, min(idx, u16ToByte.count - 1))
        return byteStart + Int(u16ToByte[idx])
    }
}

/// Content address of a row layout. Everything that affects the built CTLine is in here
/// (font/theme changes go through `invalidateAll`), and nothing that merely positions the row
/// (line index, absolute buffer offsets), so rows survive edits elsewhere and line-number shifts.
struct RowContentKey: Hashable {
    let bytesHash: Int
    var languageID: String? = nil
    let lineLength: Int
    let start: Int
    let end: Int
    let xOffset: CGFloat
    let tabSize: Int
    /// Hash of the spans clipped to the row, relative to the row start.
    let spansHash: Int
    /// Markdown live preview decoration of the line (0 = none).
    var decoHash: Int = 0
}

/// Geometry address: same as `RowContentKey` without spans. Glyph advances can depend on spans
/// (bold/italic fonts), so geometry lookups prefer the layout last drawn for these bytes.
struct RowGeometryKey: Hashable {
    let bytesHash: Int
    let lineLength: Int
    let start: Int
    let end: Int
    let xOffset: CGFloat
    let tabSize: Int
    var decoHash: Int = 0
}

/// Builds and caches row layouts.
@MainActor
final class RowLayoutCache {
    // Two-generation cache: lookups hit `current` then `previous` (promoting); when `current`
    // fills up it becomes `previous`. Approximates LRU with bounded memory (<= 2 * half).
    private var current: [RowContentKey: RowLayout] = [:]
    private var previous: [RowContentKey: RowLayout] = [:]
    private var geometry: [RowGeometryKey: RowLayout] = [:]
    private var previousGeometry: [RowGeometryKey: RowLayout] = [:]
    var generation = 0
    static let maxRowBytes = 24 * 1024
    static let generationCapacity = 3000
    /// Number of CTLine builds performed (test hook).
    private(set) var buildCount = 0

    var count: Int { current.count + previous.count }

    func invalidateAll() {
        current.removeAll(keepingCapacity: true)
        previous.removeAll()
        geometry.removeAll(keepingCapacity: true)
        previousGeometry.removeAll()
        generation += 1
    }

    static func spansHash(_ spans: [HighlightSpan], rowStart: Int, rowEnd: Int) -> Int {
        var hasher = Hasher()
        for s in spans {
            let lo = max(s.range.lowerBound, rowStart), hi = min(s.range.upperBound, rowEnd)
            guard lo < hi else { continue }
            hasher.combine(lo - rowStart)
            hasher.combine(hi - rowStart)
            hasher.combine(s.capture)
        }
        return hasher.finalize()
    }

    private func lookup(_ key: RowContentKey) -> RowLayout? {
        if let l = current[key] { return l }
        if let l = previous.removeValue(forKey: key) { insert(key, l); return l }
        return nil
    }

    private func insert(_ key: RowContentKey, _ layout: RowLayout) {
        if current.count >= RowLayoutCache.generationCapacity {
            previous = current
            current = [:]
            current.reserveCapacity(RowLayoutCache.generationCapacity)
        }
        current[key] = layout
    }

    private func setGeometry(_ key: RowGeometryKey, _ layout: RowLayout) {
        if geometry[key] === layout { return }
        if geometry.count >= RowLayoutCache.generationCapacity {
            previousGeometry = geometry
            geometry = [:]
        }
        geometry[key] = layout
    }

    /// Layout for drawing (with syntax colors).
    func layout(bytes: [UInt8], bytesHash: Int, start: Int, end: Int, xOffset: CGFloat,
                spans: [HighlightSpan], lineStartOffset: Int, metrics: FontMetrics, theme: Theme, tabSize: Int,
                languageID: String? = nil, deco: MDLineDeco? = nil, decoHash: Int = 0) -> RowLayout {
        let sh = RowLayoutCache.spansHash(spans, rowStart: lineStartOffset + start, rowEnd: lineStartOffset + end)
        var key = RowContentKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize, spansHash: sh)
        key.languageID = languageID
        key.decoHash = decoHash
        var gkey = RowGeometryKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize)
        gkey.decoHash = decoHash
        if let l = lookup(key) { setGeometry(gkey, l); return l }
        buildCount += 1
        let layout = RowLayoutCache.build(bytes: bytes, start: start, end: end, xOffset: xOffset,
                                          spans: spans, lineStartOffset: lineStartOffset, metrics: metrics, theme: theme, tabSize: tabSize,
                                          languageID: languageID, deco: deco)
        insert(key, layout)
        setGeometry(gkey, layout)
        return layout
    }

    /// Layout for geometry queries (caret, hit testing): reuses whatever layout was last
    /// used for these bytes (normally the drawn, highlighted one). On a miss it builds with
    /// `spans()` (the line's highlights, so the next draw is a hit and bold/italic advances match).
    func geometryLayout(bytes: [UInt8], bytesHash: Int, start: Int, end: Int, xOffset: CGFloat, lineStartOffset: Int,
                        spans: () -> [HighlightSpan], metrics: FontMetrics, theme: Theme, tabSize: Int,
                        languageID: String? = nil, deco: MDLineDeco? = nil, decoHash: Int = 0) -> RowLayout {
        var gkey = RowGeometryKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize)
        gkey.decoHash = decoHash
        if let l = geometry[gkey] { return l }
        if let l = previousGeometry.removeValue(forKey: gkey) { setGeometry(gkey, l); return l }
        return layout(bytes: bytes, bytesHash: bytesHash, start: start, end: end, xOffset: xOffset, spans: spans(),
                      lineStartOffset: lineStartOffset, metrics: metrics, theme: theme, tabSize: tabSize, languageID: languageID,
                      deco: deco, decoHash: decoHash)
    }

    static func build(bytes: [UInt8], start: Int, end rawEnd: Int, xOffset: CGFloat,
                      spans: [HighlightSpan], lineStartOffset: Int, metrics: FontMetrics, theme: Theme, tabSize: Int,
                      languageID: String? = nil, deco: MDLineDeco? = nil) -> RowLayout {
        let truncated = rawEnd - start > maxRowBytes
        var end = truncated ? start + maxRowBytes : rawEnd
        if truncated { while end > start && end < bytes.count && bytes[end] & 0xC0 == 0x80 { end -= 1 } }
        var u16: [UInt16] = []
        u16.reserveCapacity(end - start + 8)
        var byteToU16 = [Int32](repeating: 0, count: end - start + 1)
        var u16ToByte: [Int32] = []
        u16ToByte.reserveCapacity(end - start + 8)
        var displayCols = [Int32](repeating: 0, count: end - start + 1)

        // Display column at row start (tabs are relative to the line start).
        var col = TextUnicode.displayColumn(ofByte: start, in: bytes, tabSize: tabSize)
        var i = start
        // Markdown live preview: hidden bytes take no space, replacements draw other text.
        let hidden = deco.map { $0.raw ? [] : $0.hidden } ?? []
        let repls = deco.map { $0.raw ? [] : $0.replacements } ?? []
        var hIdx = 0, rIdx = 0
        var replU16: [(MDReplacement.Kind, Int, Int)] = []
        func appendReplacement(_ r: MDReplacement, rel: Int) {
            let u0 = u16.count
            for unit in r.text.utf16 { u16ToByte.append(Int32(rel)); u16.append(unit) }
            for sc in r.text.unicodeScalars { col += TextUnicode.width(of: sc) }
            replU16.append((r.kind, u0, u16.count))
        }
        while i < end {
            if !repls.isEmpty || !hidden.isEmpty {
                let rel = i - start
                while rIdx < repls.count && repls[rIdx].range.upperBound <= i && !(repls[rIdx].range.isEmpty && repls[rIdx].range.lowerBound == i) { rIdx += 1 }
                if rIdx < repls.count, repls[rIdx].range.lowerBound <= i {
                    let r = repls[rIdx]
                    byteToU16[rel] = Int32(u16.count)
                    displayCols[rel] = Int32(col)
                    if r.range.lowerBound == i { appendReplacement(r, rel: rel) }
                    rIdx += 1
                    if !r.range.isEmpty {
                        let stop = min(r.range.upperBound, end)
                        for k in (i + 1)..<max(i + 1, stop) { byteToU16[k - start] = Int32(u16.count - (r.range.lowerBound == i ? r.text.utf16.count : 0)); displayCols[k - start] = Int32(col) }
                        i = stop
                        continue
                    }
                }
                while hIdx < hidden.count && hidden[hIdx].upperBound <= i { hIdx += 1 }
                if hIdx < hidden.count, hidden[hIdx].lowerBound <= i {
                    let stop = min(hidden[hIdx].upperBound, end)
                    for k in i..<stop { byteToU16[k - start] = Int32(u16.count); displayCols[k - start] = Int32(col) }
                    i = stop
                    continue
                }
            }
            let b = bytes[i]
            let rel = i - start
            byteToU16[rel] = Int32(u16.count)
            displayCols[rel] = Int32(col)
            if b == 9 {
                let n = tabSize - col % tabSize
                for _ in 0..<n { u16ToByte.append(Int32(rel)); u16.append(32) }
                col += n
                i += 1
            } else if b < 0x20 || b == 0x7F {
                u16ToByte.append(Int32(rel))
                u16.append(b == 0x7F ? 0x2421 : 0x2400 + UInt16(b))
                col += 1
                i += 1
            } else if b < 0x80 {
                u16ToByte.append(Int32(rel))
                u16.append(UInt16(b))
                col += 1
                i += 1
            } else {
                // Decode one scalar.
                var len = 1
                if b & 0xE0 == 0xC0 { len = 2 } else if b & 0xF0 == 0xE0 { len = 3 } else if b & 0xF8 == 0xF0 { len = 4 }
                len = min(len, end - i)
                let scalarBytes = Array(bytes[i..<(i + len)])
                let s = String(decoding: scalarBytes, as: UTF8.self)
                let units = Array(s.utf16)
                for k in 1..<len { byteToU16[rel + k] = Int32(u16.count); displayCols[rel + k] = Int32(col) }
                for _ in units { u16ToByte.append(Int32(rel)) }
                u16.append(contentsOf: units)
                if let sc = s.unicodeScalars.first { col += TextUnicode.width(of: sc) }
                i += len
            }
        }
        // An insertion at the end of the row (e.g. table cells missing from a short row).
        while rIdx < repls.count {
            let r = repls[rIdx]
            rIdx += 1
            if r.range.isEmpty && r.range.lowerBound == end && end == bytes.count { appendReplacement(r, rel: end - start) }
        }
        byteToU16[end - start] = Int32(u16.count)
        displayCols[end - start] = Int32(col)
        u16ToByte.append(Int32(end - start))
        var str = String(utf16CodeUnits: u16, count: u16.count)
        if truncated { str += " …" }

        let attr = NSMutableAttributedString(string: str, attributes: [
            .font: metrics.font,
            .foregroundColor: theme.foreground.nsColor,
            .ligature: 1,
        ])
        let rowStart = lineStartOffset + start
        let rowEnd = lineStartOffset + end
        for span in spans {
            let lo = max(span.range.lowerBound, rowStart), hi = min(span.range.upperBound, rowEnd)
            guard lo < hi else { continue }
            let u0 = Int(byteToU16[lo - rowStart]), u1 = Int(byteToU16[hi - rowStart])
            guard u1 > u0 else { continue }
            let r = NSRange(location: u0, length: u1 - u0)
            if span.capture == "none" {
                attr.addAttribute(.foregroundColor, value: theme.foreground.nsColor, range: r)
                continue
            }
            guard let style = theme.style(forCapture: span.capture, languageID: languageID) else { continue }
            if let fg = style.foreground { attr.addAttribute(.foregroundColor, value: fg.nsColor, range: r) }
            if style.bold || style.italic { attr.addAttribute(.font, value: metrics.font(bold: style.bold, italic: style.italic), range: r) }
            if style.underline { attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            if style.strikethrough { attr.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
        }
        if truncated {
            attr.addAttribute(.foregroundColor, value: theme.gutterForeground.nsColor, range: NSRange(location: u16.count, length: 2))
        }
        var codeU16: [NSRange] = []
        if let deco {
            codeU16 = applyMarkdown(deco, to: attr, rowStart: start, rowEnd: end, byteToU16: byteToU16, metrics: metrics, theme: theme, replacements: replU16)
        }
        let ct = CTLineCreateWithAttributedString(attr)
        let layout = RowLayout(byteStart: start, byteEnd: end, xOffset: xOffset, ctLine: ct,
                               byteToU16: byteToU16, u16ToByte: u16ToByte, truncated: truncated, displayColumns: displayCols)
        if deco != nil {
            func x(_ u: Int) -> CGFloat { xOffset + CTLineGetOffsetForStringIndex(ct, CFIndex(u), nil) }
            let space = metrics.charWidth * (deco?.scale ?? 1)
            layout.marks = replU16.map { RowLayout.RowMark(kind: $0.0, x0: x($0.1), x1: x($0.2), spaceWidth: space) }
            layout.codeSpans = codeU16.map { x($0.location)...x($0.location + $0.length) }
        }
        return layout
    }

    /// Markdown character styles over the syntax colors. Returns the UTF-16 ranges of inline code.
    static func applyMarkdown(_ deco: MDLineDeco, to attr: NSMutableAttributedString, rowStart: Int, rowEnd: Int, byteToU16: [Int32],
                              metrics: FontMetrics, theme: Theme, replacements: [(MDReplacement.Kind, Int, Int)]) -> [NSRange] {
        let full = NSRange(location: 0, length: attr.length)
        let scale = deco.scale
        let heading = deco.headingLevel > 0
        func font(bold: Bool, italic: Bool) -> NSFont {
            let f = metrics.font(bold: bold || heading, italic: italic)
            return scale == 1 ? f : (NSFont(descriptor: f.fontDescriptor, size: f.pointSize * scale) ?? f)
        }
        if heading { attr.addAttribute(.font, value: font(bold: true, italic: false), range: full) }
        let colors = MDRender.Colors(theme: theme)
        var code: [NSRange] = []
        // Bold and italic can nest: resolve the font per run after collecting both.
        var boldMask = [Bool](repeating: false, count: attr.length + 1)
        var italicMask = [Bool](repeating: false, count: attr.length + 1)
        func u16Range(_ r: Range<Int>) -> NSRange? {
            let lo = max(r.lowerBound, rowStart), hi = min(r.upperBound, rowEnd)
            guard lo < hi else { return nil }
            let u0 = Int(byteToU16[lo - rowStart]), u1 = Int(byteToU16[hi - rowStart])
            guard u1 > u0 else { return nil }
            return NSRange(location: u0, length: u1 - u0)
        }
        for run in deco.runs {
            guard let r = u16Range(run.range) else { continue }
            let s = run.style
            if s.contains(.bold) { for k in r.location..<(r.location + r.length) { boldMask[k] = true } }
            if s.contains(.italic) { for k in r.location..<(r.location + r.length) { italicMask[k] = true } }
            if s.contains(.strike) { attr.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            if s.contains(.code) { code.append(r); if let c = colors.code { attr.addAttribute(.foregroundColor, value: c.nsColor, range: r) } }
            if s.contains(.link) { attr.addAttribute(.foregroundColor, value: colors.link.nsColor, range: r) }
            if s.contains(.dim) { attr.addAttribute(.foregroundColor, value: colors.dim.nsColor, range: r) }
            if s.contains(.listMarker) { attr.addAttribute(.foregroundColor, value: colors.accent.nsColor, range: r) }
            if s.contains(.marker) { attr.addAttribute(.foregroundColor, value: colors.marker.nsColor, range: r) }
        }
        var k = 0
        while k < attr.length {
            let b = boldMask[k], it = italicMask[k]
            var e = k + 1
            while e < attr.length && boldMask[e] == b && italicMask[e] == it { e += 1 }
            if b || it { attr.addAttribute(.font, value: font(bold: b, italic: it), range: NSRange(location: k, length: e - k)) }
            k = e
        }
        for (kind, u0, u1) in replacements where u1 > u0 {
            if case .bullet = kind { attr.addAttribute(.foregroundColor, value: colors.accent.nsColor, range: NSRange(location: u0, length: u1 - u0)) }
        }
        return code
    }
}
