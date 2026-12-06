import Foundation
import FienEditor

// Per-line render instructions for the Markdown live preview. Everything is in byte columns of
// the line. The buffer is never changed: hidden bytes lay out with zero width and replacements
// draw a different string for a byte range (bullets, checkboxes, table cell padding).

/// Character styles layered over syntax highlighting.
struct MDStyle: OptionSet, Hashable, Sendable {
    let rawValue: UInt16
    static let bold = MDStyle(rawValue: 1 << 0)
    static let italic = MDStyle(rawValue: 1 << 1)
    static let strike = MDStyle(rawValue: 1 << 2)
    static let code = MDStyle(rawValue: 1 << 3)
    static let link = MDStyle(rawValue: 1 << 4)
    /// Markdown syntax shown on raw lines (dimmed).
    static let marker = MDStyle(rawValue: 1 << 5)
    static let dim = MDStyle(rawValue: 1 << 6)
    /// Bullet / ordered list number.
    static let listMarker = MDStyle(rawValue: 1 << 7)
}

struct MDRun: Hashable, Sendable {
    var range: Range<Int>
    var style: MDStyle
}

struct MDReplacement: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case bullet
        case checkbox(checked: Bool)
        /// Quote marker: a bar is drawn at the start of the replacement.
        case quoteBar
        /// Table cell padding; borders are drawn at these character offsets into `text`.
        case tableGap(borders: [Int])
    }
    var range: Range<Int>
    var text: String
    var kind: Kind
}

struct MDLink: Hashable, Sendable {
    /// Bytes of the visible link text (what Cmd-click hits).
    var textRange: Range<Int>
    /// The whole construct, markers included.
    var range: Range<Int>
    var url: String
}

struct MDImageRef: Hashable, Sendable {
    var range: Range<Int>
    var alt: String
    var src: String
}

/// Render instructions for one line.
struct MDLineDeco: Hashable, Sendable {
    enum Block: Hashable, Sendable {
        case none
        /// Inside a fenced code block (or front matter); `fence` for the delimiter lines.
        case code(fence: Bool)
        case hr
        case tableRow(header: Bool)
        case tableDelimiter
        case setextUnderline
    }
    var raw = false
    var hidden: [Range<Int>] = []
    var runs: [MDRun] = []
    var replacements: [MDReplacement] = []
    var links: [MDLink] = []
    var images: [MDImageRef] = []
    /// `[ ]` / `[x]` bytes of a task item and whether it is checked.
    var checkbox: Range<Int>?
    var checked = false
    var headingLevel = 0
    /// Font scale of the line (headings; may be reduced to fit a wrapped row).
    var scale: CGFloat = 1
    var quoteDepth = 0
    var block: Block = .none
    /// Content hash, filled in when cached (0 = not computed); keys row layouts.
    var id = 0

    var layoutKey: Int { id != 0 ? id : contentHash }

    /// True when nothing visible remains of the line's text (e.g. an image-only line rendered).
    func isVisuallyEmpty(lineLength: Int) -> Bool {
        guard !raw, replacements.isEmpty else { return false }
        var covered = 0
        for h in hidden { covered += h.count }
        return covered >= lineLength
    }

    /// The display string for the line as laid out (for tests and accessibility of rendering).
    func displayString(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        var i = 0
        while i < bytes.count {
            if let r = replacements.first(where: { $0.range.lowerBound == i }) {
                out += Array(r.text.utf8)
                if r.range.isEmpty { /* insertion */ } else { i = r.range.upperBound; continue }
            }
            if let h = hidden.first(where: { $0.contains(i) }) { i = h.upperBound; continue }
            out.append(bytes[i])
            i += 1
        }
        if let r = replacements.first(where: { $0.range.lowerBound == bytes.count && $0.range.isEmpty }) { out += Array(r.text.utf8) }
        return String(decoding: out, as: UTF8.self)
    }

    var contentHash: Int {
        var h = Hasher()
        h.combine(self)
        return h.finalize()
    }
}

enum MDInline {
    static func isPunct(_ c: UInt8) -> Bool {
        (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126)
    }
    static func isBlank(_ c: UInt8?) -> Bool {
        guard let c else { return true }
        return c == 32 || c == 9 || c == 10 || c == 13
    }

    /// Render instructions for a line of class `cls`. `raw` lines keep every byte visible (their
    /// markers are dimmed instead). `table` gives column widths for table rows.
    static func decorate(_ b: [UInt8], cls: MDLineClass, raw: Bool, table: MDTable.Layout? = nil) -> MDLineDeco {
        var d = MDLineDeco()
        d.raw = raw
        var markers: [Range<Int>] = []
        var replacements: [MDReplacement] = []
        let all = 0..<b.count

        switch cls.kind {
        case .code:
            d.block = .code(fence: false)
            return d
        case .fenceOpen, .fenceClose:
            d.block = .code(fence: true)
            if !raw { d.hidden = b.isEmpty ? [] : [all] } else if !b.isEmpty { d.runs = [MDRun(range: all, style: .marker)] }
            return d
        case .hr:
            d.block = .hr
            if !raw { d.hidden = b.isEmpty ? [] : [all] } else { d.runs = [MDRun(range: all, style: .marker)] }
            return d
        case .setextUnderline:
            d.block = .setextUnderline
            if !raw { d.hidden = [all] } else { d.runs = [MDRun(range: all, style: .marker)] }
            return d
        case .tableDelimiter:
            d.block = .tableDelimiter
            if !raw { d.hidden = b.isEmpty ? [] : [all] } else { d.runs = [MDRun(range: all, style: .marker)] }
            return d
        case .tableHeader, .tableRow:
            d.block = .tableRow(header: cls.kind == .tableHeader)
            decorateTableRow(b, into: &d, markers: &markers, replacements: &replacements, raw: raw, layout: table)
            return finish(d, markers: markers, replacements: replacements, raw: raw)
        default:
            break
        }

        var i = 0
        // Block quote markers (`>`, possibly nested), each with one optional following blank.
        var (_, p) = MDScan.indentation(b)
        while p < b.count && b[p] == UInt8(ascii: ">") {
            var e = p + 1
            if e < b.count && (b[e] == MDScan.space || b[e] == MDScan.tab) { e += 1 }
            d.quoteDepth += 1
            replacements.append(MDReplacement(range: i..<e, text: "   ", kind: .quoteBar))
            markers.append(i..<e)
            i = e
            let (_, q) = MDScan.indentation(b[i...].map { $0 })
            p = i + q
        }
        if d.quoteDepth > 0 { d.runs.append(MDRun(range: i..<b.count, style: .dim)) }

        var contentStart = i
        if cls.kind == .heading && cls.level > 0, let lvl = MDScan.atxLevel(b, at: p) {
            d.headingLevel = lvl
            var e = p + lvl
            while e < b.count && (b[e] == MDScan.space || b[e] == MDScan.tab) { e += 1 }
            markers.append(i..<e)
            contentStart = e
            // Optional closing sequence: blanks + #'s at the end.
            var hi = b.count
            while hi > e && (b[hi - 1] == MDScan.space || b[hi - 1] == MDScan.tab) { hi -= 1 }
            var h = hi
            while h > e && b[h - 1] == UInt8(ascii: "#") { h -= 1 }
            if h < hi && (h == e || b[h - 1] == MDScan.space || b[h - 1] == MDScan.tab) {
                var s = h
                while s > e && (b[s - 1] == MDScan.space || b[s - 1] == MDScan.tab) { s -= 1 }
                markers.append(s..<b.count)
            }
        } else if cls.kind == .heading {
            d.headingLevel = Int(cls.level)   // setext heading text line
        } else if let m = MDScan.listMarker(b, at: p) {
            let isBullet = m.count == 1 && b[m.lowerBound] != UInt8(ascii: ".") && !(b[m.lowerBound] >= 48 && b[m.lowerBound] <= 57)
            var afterMarker = m.upperBound
            if afterMarker < b.count && (b[afterMarker] == MDScan.space || b[afterMarker] == MDScan.tab) { afterMarker += 1 }
            contentStart = afterMarker
            // Task item: `[ ]` / `[x]` followed by a blank or the end.
            if afterMarker + 2 < b.count, b[afterMarker] == UInt8(ascii: "["), b[afterMarker + 2] == UInt8(ascii: "]"),
               b[afterMarker + 1] == MDScan.space || b[afterMarker + 1] == UInt8(ascii: "x") || b[afterMarker + 1] == UInt8(ascii: "X"),
               afterMarker + 3 == b.count || b[afterMarker + 3] == MDScan.space || b[afterMarker + 3] == MDScan.tab {
                let box = afterMarker..<(afterMarker + 3)
                d.checkbox = box
                d.checked = b[afterMarker + 1] != MDScan.space
                if isBullet {
                    // The checkbox takes the bullet's place.
                    replacements.append(MDReplacement(range: m.lowerBound..<box.upperBound, text: "   ", kind: .checkbox(checked: d.checked)))
                    markers.append(m.lowerBound..<box.upperBound)
                } else {
                    d.runs.append(MDRun(range: m, style: .listMarker))
                    replacements.append(MDReplacement(range: box, text: "   ", kind: .checkbox(checked: d.checked)))
                    markers.append(box)
                }
                contentStart = box.upperBound
                if d.checked { d.runs.append(MDRun(range: contentStart..<b.count, style: [.strike, .dim])) }
            } else if isBullet {
                replacements.append(MDReplacement(range: m, text: "•", kind: .bullet))
                markers.append(m)
                d.runs.append(MDRun(range: m, style: .listMarker))
            } else {
                d.runs.append(MDRun(range: m, style: .listMarker))
            }
        }

        parseInline(b, contentStart..<b.count, into: &d, markers: &markers)
        if d.headingLevel > 0 { d.scale = MDRender.headingScale(d.headingLevel) }
        return finish(d, markers: markers, replacements: replacements, raw: raw)
    }

    /// Applies the raw / rendered split: rendered lines hide markers (or draw replacements);
    /// raw lines show them dimmed.
    private static func finish(_ d0: MDLineDeco, markers: [Range<Int>], replacements: [MDReplacement], raw: Bool) -> MDLineDeco {
        var d = d0
        if raw {
            for m in markers where !m.isEmpty { d.runs.append(MDRun(range: m, style: .marker)) }
            d.hidden = []
            d.replacements = []
        } else {
            let repl = replacements.sorted { $0.range.lowerBound < $1.range.lowerBound }
            // Replaced bytes are not also hidden (the replacement covers them).
            var hidden: [Range<Int>] = []
            for m in markers where !m.isEmpty && !repl.contains(where: { $0.range == m || ($0.range.lowerBound <= m.lowerBound && $0.range.upperBound >= m.upperBound && !$0.range.isEmpty) }) {
                hidden.append(m)
            }
            d.hidden = normalize(hidden)
            d.replacements = repl
        }
        return d
    }

    /// Sorted, merged ranges.
    static func normalize(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let s = ranges.filter { !$0.isEmpty }.sorted { $0.lowerBound < $1.lowerBound }
        var out: [Range<Int>] = []
        for r in s {
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else { out.append(r) }
        }
        return out
    }

    // MARK: Tables

    private static func decorateTableRow(_ b: [UInt8], into d: inout MDLineDeco, markers: inout [Range<Int>], replacements: inout [MDReplacement],
                                         raw: Bool, layout: MDTable.Layout?) {
        let row = MDTable.split(b)
        if d.block == .tableRow(header: true) { d.runs.append(MDRun(range: 0..<b.count, style: .bold)) }
        // Inline syntax inside cells.
        for c in row.cells where !c.isEmpty { parseInline(b, c, into: &d, markers: &markers) }
        for g in row.gaps {
            // Pipes are markers on raw lines.
            for p in g where b[p] == UInt8(ascii: "|") { markers.append(p..<(p + 1)) }
        }
        guard !raw, let layout else { return }
        let hidden = normalize(markers)
        let widths = row.cells.map { MDTable.renderedWidth(b, $0, hidden: hidden, replacements: []) }
        let n = layout.widths.count
        func pads(_ k: Int) -> (Int, Int) {
            guard k < n else { return (0, 0) }
            let extra = max(0, layout.widths[k] - (k < widths.count ? widths[k] : 0))
            switch k < layout.alignments.count ? layout.alignments[k] : .none {
            case .right: return (extra, 0)
            case .center: return (extra / 2, extra - extra / 2)
            default: return (0, extra)
            }
        }
        let spaces = { (k: Int) in String(repeating: " ", count: max(0, k)) }
        for (k, g) in row.gaps.enumerated() {
            var text = ""
            var borders: [Int] = []
            if k > 0 { text += spaces(pads(k - 1).1) + " " }
            borders.append(text.count)
            text += " "
            if k < row.cells.count {
                text += " " + spaces(pads(k).0)
            } else {
                // Missing cells at the end of a short row.
                var col = row.cells.count
                while col < n {
                    text += " " + spaces(layout.widths[col]) + " "
                    borders.append(text.count)
                    text += " "
                    col += 1
                }
            }
            replacements.append(MDReplacement(range: g, text: text, kind: .tableGap(borders: borders)))
        }
        // Bytes of the gaps are replaced, never hidden.
        markers.removeAll { m in row.gaps.contains { $0.contains(m.lowerBound) } }
    }

    // MARK: Inline syntax

    /// Code spans, escapes, autolinks, links, images, emphasis and bare URLs in `range`.
    static func parseInline(_ b: [UInt8], _ range: Range<Int>, into d: inout MDLineDeco, markers: inout [Range<Int>]) {
        guard !range.isEmpty else { return }
        var protected = [Bool](repeating: false, count: b.count + 1)
        func protect(_ r: Range<Int>) { for k in r where k < protected.count { protected[k] = true } }

        // 1. Code spans (backtick runs of equal length).
        var i = range.lowerBound
        while i < range.upperBound {
            if b[i] == UInt8(ascii: "\\") { i += 2; continue }
            guard b[i] == UInt8(ascii: "`") else { i += 1; continue }
            var n = 0
            while i + n < range.upperBound && b[i + n] == UInt8(ascii: "`") { n += 1 }
            var j = i + n
            var closed: Int?
            while j < range.upperBound {
                if b[j] == UInt8(ascii: "`") {
                    var m = 0
                    while j + m < range.upperBound && b[j + m] == UInt8(ascii: "`") { m += 1 }
                    if m == n { closed = j; break }
                    j += m
                } else { j += 1 }
            }
            if let c = closed {
                markers.append(i..<(i + n))
                markers.append(c..<(c + n))
                if c > i + n { d.runs.append(MDRun(range: (i + n)..<c, style: .code)) }
                protect(i..<(c + n))
                i = c + n
            } else { i += n }
        }

        // 2. Backslash escapes.
        i = range.lowerBound
        while i + 1 < range.upperBound {
            if !protected[i] && b[i] == UInt8(ascii: "\\") && isPunct(b[i + 1]) {
                markers.append(i..<(i + 1))
                protect(i..<(i + 2))
                i += 2
            } else { i += 1 }
        }

        // 3. Autolinks <scheme:...> and <user@host>.
        i = range.lowerBound
        while i < range.upperBound {
            guard !protected[i], b[i] == UInt8(ascii: "<"), let close = b[(i + 1)..<range.upperBound].firstIndex(of: UInt8(ascii: ">")) else { i += 1; continue }
            let inner = String(decoding: b[(i + 1)..<close], as: UTF8.self)
            if !inner.contains(" "), inner.contains(":") || (inner.contains("@") && !inner.contains("/")),
               let first = inner.unicodeScalars.first, CharacterSet.letters.contains(first) {
                let url = inner.contains(":") ? inner : "mailto:" + inner
                markers.append(i..<(i + 1))
                markers.append(close..<(close + 1))
                d.runs.append(MDRun(range: (i + 1)..<close, style: .link))
                d.links.append(MDLink(textRange: (i + 1)..<close, range: i..<(close + 1), url: url))
                protect(i..<(close + 1))
                i = close + 1
            } else { i += 1 }
        }

        // 4. Links and images: [text](dest "title") / ![alt](src).
        i = range.lowerBound
        while i < range.upperBound {
            guard !protected[i], b[i] == UInt8(ascii: "[") else { i += 1; continue }
            guard let close = matchingBracket(b, from: i, limit: range.upperBound, protected: protected),
                  close + 1 < range.upperBound, b[close + 1] == UInt8(ascii: "("),
                  let (dest, end) = parseDestination(b, from: close + 2, limit: range.upperBound) else { i += 1; continue }
            let isImage = i > range.lowerBound && b[i - 1] == UInt8(ascii: "!") && !protected[i - 1]
            let start = isImage ? i - 1 : i
            let text = (i + 1)..<close
            if isImage {
                d.images.append(MDImageRef(range: start..<end, alt: String(decoding: b[text], as: UTF8.self), src: dest))
                markers.append(start..<end)
                d.runs.append(MDRun(range: text, style: .dim))
                protect(start..<end)
            } else {
                markers.append(start..<(i + 1))
                markers.append(close..<end)
                d.runs.append(MDRun(range: text, style: .link))
                d.links.append(MDLink(textRange: text, range: start..<end, url: dest))
                // The URL part is opaque; the text stays open to emphasis.
                protect(start..<(i + 1))
                protect(close..<end)
            }
            i = isImage ? end : close + 1
        }

        // 5. Emphasis and strikethrough (simplified CommonMark delimiter runs).
        parseEmphasis(b, range, protected: protected, into: &d, markers: &markers)

        // 6. Bare http(s) URLs.
        i = range.lowerBound
        while i < range.upperBound {
            guard !protected[i], b[i] == UInt8(ascii: "h"), i == range.lowerBound || isBlank(b[i - 1]) || b[i - 1] == UInt8(ascii: "("),
                  hasPrefix(b, i, "https://") || hasPrefix(b, i, "http://") else { i += 1; continue }
            var e = i
            while e < range.upperBound && !isBlank(b[e]) && b[e] != UInt8(ascii: "<") && !protected[e] { e += 1 }
            while e > i && ".,:;!?*_~'\"".utf8.contains(b[e - 1]) { e -= 1 }
            if e > i && b[e - 1] == UInt8(ascii: ")") && !b[i..<e].contains(UInt8(ascii: "(")) { e -= 1 }
            if e - i > 8 {
                d.runs.append(MDRun(range: i..<e, style: .link))
                d.links.append(MDLink(textRange: i..<e, range: i..<e, url: String(decoding: b[i..<e], as: UTF8.self)))
            }
            i = max(e, i + 1)
        }
    }

    static func hasPrefix(_ b: [UInt8], _ i: Int, _ s: String) -> Bool {
        let u = Array(s.utf8)
        guard i + u.count <= b.count else { return false }
        return Array(b[i..<(i + u.count)]) == u
    }

    /// Index of the `]` matching the `[` at `open` (nested brackets allowed, escapes skipped).
    static func matchingBracket(_ b: [UInt8], from open: Int, limit: Int, protected: [Bool]) -> Int? {
        var depth = 0
        var k = open
        while k < limit {
            if protected[k] && k != open { k += 1; continue }
            let c = b[k]
            if c == UInt8(ascii: "\\") { k += 2; continue }
            if c == UInt8(ascii: "[") { depth += 1 } else if c == UInt8(ascii: "]") {
                depth -= 1
                if depth == 0 { return k }
            }
            k += 1
        }
        return nil
    }

    /// Link destination after `(`: `<...>` or a run without blanks (balanced parens), then an
    /// optional title, then `)`. Returns (destination, index after `)`).
    static func parseDestination(_ b: [UInt8], from start: Int, limit: Int) -> (String, Int)? {
        var k = start
        while k < limit && isBlank(b[k]) { k += 1 }
        var dest = ""
        if k < limit && b[k] == UInt8(ascii: "<") {
            guard let c = b[(k + 1)..<limit].firstIndex(of: UInt8(ascii: ">")) else { return nil }
            dest = String(decoding: b[(k + 1)..<c], as: UTF8.self)
            k = c + 1
        } else {
            var depth = 0
            let s = k
            while k < limit {
                let c = b[k]
                if c == UInt8(ascii: "\\") && k + 1 < limit { k += 2; continue }
                if isBlank(c) { break }
                if c == UInt8(ascii: "(") { depth += 1 }
                if c == UInt8(ascii: ")") { if depth == 0 { break }; depth -= 1 }
                k += 1
            }
            dest = String(decoding: b[s..<k], as: UTF8.self)
        }
        while k < limit && isBlank(b[k]) { k += 1 }
        if k < limit, b[k] == UInt8(ascii: "\"") || b[k] == UInt8(ascii: "'") || b[k] == UInt8(ascii: "(") {
            let closeCh = b[k] == UInt8(ascii: "(") ? UInt8(ascii: ")") : b[k]
            guard let c = b[(k + 1)..<limit].firstIndex(of: closeCh) else { return nil }
            k = c + 1
            while k < limit && isBlank(b[k]) { k += 1 }
        }
        guard k < limit, b[k] == UInt8(ascii: ")") else { return nil }
        return (dest, k + 1)
    }

    private struct Delim {
        var char: UInt8
        var start: Int
        var count: Int       // remaining
        var origCount: Int
        var canOpen: Bool
        var canClose: Bool
        var active = true
    }

    static func parseEmphasis(_ b: [UInt8], _ range: Range<Int>, protected: [Bool], into d: inout MDLineDeco, markers: inout [Range<Int>]) {
        var delims: [Delim] = []
        var i = range.lowerBound
        while i < range.upperBound {
            let c = b[i]
            guard !protected[i], c == UInt8(ascii: "*") || c == UInt8(ascii: "_") || c == UInt8(ascii: "~") else { i += 1; continue }
            var n = 0
            while i + n < range.upperBound && b[i + n] == c && !protected[i + n] { n += 1 }
            let before: UInt8? = i > range.lowerBound ? b[i - 1] : nil
            let after: UInt8? = i + n < range.upperBound ? b[i + n] : nil
            let beforeBlank = isBlank(before), afterBlank = isBlank(after)
            let beforePunct = before.map(isPunct) ?? false, afterPunct = after.map(isPunct) ?? false
            let left = !afterBlank && (!afterPunct || beforeBlank || beforePunct)
            let right = !beforeBlank && (!beforePunct || afterBlank || afterPunct)
            var canOpen = left, canClose = right
            if c == UInt8(ascii: "_") {
                canOpen = left && (!right || beforePunct)
                canClose = right && (!left || afterPunct)
            }
            if c == UInt8(ascii: "~") && n > 2 { i += n; continue }
            delims.append(Delim(char: c, start: i, count: n, origCount: n, canOpen: canOpen, canClose: canClose))
            i += n
        }
        guard delims.count >= 2 else { return }
        var ci = 0
        while ci < delims.count {
            guard delims[ci].canClose, delims[ci].count > 0 else { ci += 1; continue }
            var oi = ci - 1
            var found = false
            while oi >= 0 {
                let o = delims[oi], cl = delims[ci]
                if o.active && o.count > 0 && o.canOpen && o.char == cl.char {
                    if o.char == UInt8(ascii: "~") {
                        if o.count == cl.count { found = true; break }
                    } else if !((o.canClose || cl.canOpen) && (o.origCount + cl.origCount) % 3 == 0 && !(o.origCount % 3 == 0 && cl.origCount % 3 == 0)) {
                        found = true; break
                    }
                }
                oi -= 1
            }
            guard found else {
                if !delims[ci].canOpen { delims[ci].active = false }
                ci += 1
                continue
            }
            let isTilde = delims[ci].char == UInt8(ascii: "~")
            let use = isTilde ? delims[ci].count : (delims[oi].count >= 2 && delims[ci].count >= 2 ? 2 : 1)
            // Opener's delimiters are taken from its end, closer's from its start.
            let oEnd = delims[oi].start + delims[oi].count
            let cStart = delims[ci].start + (delims[ci].origCount - delims[ci].count)
            markers.append((oEnd - use)..<oEnd)
            markers.append(cStart..<(cStart + use))
            let style: MDStyle = isTilde ? .strike : (use == 2 ? .bold : .italic)
            if cStart > oEnd { d.runs.append(MDRun(range: oEnd..<cStart, style: style)) }
            delims[oi].count -= use
            delims[ci].count -= use
            for k in (oi + 1)..<ci { delims[k].active = false }
            if delims[ci].count == 0 { ci += 1 }
        }
    }
}
