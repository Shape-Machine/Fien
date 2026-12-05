import AppKit
import CoreText
import FienEditor
import FienSyntax
import FienTheme

/// Layout of one visual row (a whole line, or one wrapped segment of it).
final class RowLayout {
    let line: Int
    let subrow: Int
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

    init(line: Int, subrow: Int, byteStart: Int, byteEnd: Int, xOffset: CGFloat, ctLine: CTLine, byteToU16: [Int32], u16ToByte: [Int32], truncated: Bool, displayColumns: [Int32]) {
        self.line = line
        self.subrow = subrow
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

struct RowKey: Hashable {
    let line: Int
    let subrow: Int
}

struct RowValidation: Equatable {
    let bytesHash: Int
    let spansHash: Int
    let start: Int
    let end: Int
    let generation: Int
}

/// Builds and caches row layouts.
@MainActor
final class RowLayoutCache {
    private var entries: [RowKey: (RowValidation, RowLayout)] = [:]
    var generation = 0
    static let maxRowBytes = 24 * 1024

    func invalidateAll() {
        entries.removeAll(keepingCapacity: true)
        generation += 1
    }

    func layout(line: Int, subrow: Int, bytes: [UInt8], bytesHash: Int, start: Int, end: Int, xOffset: CGFloat,
                spans: [HighlightSpan], lineStartOffset: Int, metrics: FontMetrics, theme: Theme, tabSize: Int) -> RowLayout {
        var hasher = Hasher()
        for s in spans { hasher.combine(s) }
        let v = RowValidation(bytesHash: bytesHash, spansHash: hasher.finalize(), start: start, end: end, generation: generation)
        let key = RowKey(line: line, subrow: subrow)
        if let (val, layout) = entries[key], val == v { return layout }
        let layout = RowLayoutCache.build(line: line, subrow: subrow, bytes: bytes, start: start, end: end, xOffset: xOffset,
                                          spans: spans, lineStartOffset: lineStartOffset, metrics: metrics, theme: theme, tabSize: tabSize)
        if entries.count > 6000 { entries.removeAll(keepingCapacity: true) }
        entries[key] = (v, layout)
        return layout
    }

    static func build(line: Int, subrow: Int, bytes: [UInt8], start: Int, end rawEnd: Int, xOffset: CGFloat,
                      spans: [HighlightSpan], lineStartOffset: Int, metrics: FontMetrics, theme: Theme, tabSize: Int) -> RowLayout {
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
            guard let style = theme.style(forCapture: span.capture) else { continue }
            if let fg = style.foreground { attr.addAttribute(.foregroundColor, value: fg.nsColor, range: r) }
            if style.bold || style.italic { attr.addAttribute(.font, value: metrics.font(bold: style.bold, italic: style.italic), range: r) }
            if style.underline { attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
            if style.strikethrough { attr.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: r) }
        }
        if truncated {
            attr.addAttribute(.foregroundColor, value: theme.gutterForeground.nsColor, range: NSRange(location: u16.count, length: 2))
        }
        let ct = CTLineCreateWithAttributedString(attr)
        return RowLayout(line: line, subrow: subrow, byteStart: start, byteEnd: end, xOffset: xOffset, ctLine: ct,
                         byteToU16: byteToU16, u16ToByte: u16ToByte, truncated: truncated, displayColumns: displayCols)
    }
}
