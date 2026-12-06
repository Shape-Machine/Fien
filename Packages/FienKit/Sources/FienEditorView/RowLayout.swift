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

    init(byteStart: Int, byteEnd: Int, xOffset: CGFloat, ctLine: CTLine, byteToU16: [Int32], u16ToByte: [Int32], truncated: Bool, displayColumns: [Int32]) {
        self.byteStart = byteStart
        self.byteEnd = byteEnd
        self.xOffset = xOffset
        self.ctLine = ctLine
        self.byteToU16 = byteToU16
        self.u16ToByte = u16ToByte
        self.truncated = truncated
        self.displayColumns = displayColumns
        self.width = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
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
                languageID: String? = nil) -> RowLayout {
        let sh = RowLayoutCache.spansHash(spans, rowStart: lineStartOffset + start, rowEnd: lineStartOffset + end)
        var key = RowContentKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize, spansHash: sh)
        key.languageID = languageID
        let gkey = RowGeometryKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize)
        if let l = lookup(key) { setGeometry(gkey, l); return l }
        buildCount += 1
        let layout = RowLayoutCache.build(bytes: bytes, start: start, end: end, xOffset: xOffset,
                                          spans: spans, lineStartOffset: lineStartOffset, metrics: metrics, theme: theme, tabSize: tabSize,
                                          languageID: languageID)
        insert(key, layout)
        setGeometry(gkey, layout)
        return layout
    }

    /// Layout for geometry queries (caret, hit testing): reuses whatever layout was last
    /// used for these bytes (normally the drawn, highlighted one). On a miss it builds with
    /// `spans()` (the line's highlights, so the next draw is a hit and bold/italic advances match).
    func geometryLayout(bytes: [UInt8], bytesHash: Int, start: Int, end: Int, xOffset: CGFloat, lineStartOffset: Int,
                        spans: () -> [HighlightSpan], metrics: FontMetrics, theme: Theme, tabSize: Int,
                        languageID: String? = nil) -> RowLayout {
        let gkey = RowGeometryKey(bytesHash: bytesHash, lineLength: bytes.count, start: start, end: end, xOffset: xOffset, tabSize: tabSize)
        if let l = geometry[gkey] { return l }
        if let l = previousGeometry.removeValue(forKey: gkey) { setGeometry(gkey, l); return l }
        return layout(bytes: bytes, bytesHash: bytesHash, start: start, end: end, xOffset: xOffset, spans: spans(),
                      lineStartOffset: lineStartOffset, metrics: metrics, theme: theme, tabSize: tabSize, languageID: languageID)
    }

    static func build(bytes: [UInt8], start: Int, end rawEnd: Int, xOffset: CGFloat,
                      spans: [HighlightSpan], lineStartOffset: Int, metrics: FontMetrics, theme: Theme, tabSize: Int,
                      languageID: String? = nil) -> RowLayout {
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
        while i < end {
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
        let ct = CTLineCreateWithAttributedString(attr)
        return RowLayout(byteStart: start, byteEnd: end, xOffset: xOffset, ctLine: ct,
                         byteToU16: byteToU16, u16ToByte: u16ToByte, truncated: truncated, displayColumns: displayCols)
    }
}
