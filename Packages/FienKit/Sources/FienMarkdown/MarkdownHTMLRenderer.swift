import Foundation
import Markdown

/// Renders GitHub-flavored Markdown to HTML for the preview pane.
public enum MarkdownHTMLRenderer {
    /// Renders GitHub-flavored markdown to an HTML fragment. Every block-level element carries
    /// `data-line="<0-based source line where the block starts>"`.
    public static func renderBody(_ markdown: String) -> String {
        let document = Document(parsing: markdown, options: [.disableSmartOpts])
        var walker = HTMLBodyWriter()
        walker.visit(document)
        return walker.result
    }

    /// The page's Content-Security-Policy. Only our own script (carrying `nonce`) runs: script
    /// tags and `on…` handlers in the Markdown's raw HTML don't, and nothing can be framed,
    /// posted or fetched. Images may come from the document's folder and data: URLs; from the
    /// web only when `allowRemoteImages` is set (remote images let a document phone home).
    public static func contentSecurityPolicy(nonce: String, allowRemoteImages: Bool = false) -> String {
        let img = allowRemoteImages ? "img-src file: data: https: http:" : "img-src file: data:"
        let media = allowRemoteImages ? "media-src file: https: http:" : "media-src file:"
        return "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline' file:; \(img); "
            + "\(media); font-src file: data:; base-uri 'none'; form-action 'none'; frame-src 'none'; object-src 'none'"
    }

    /// Full HTML page: embedded CSS (light & dark via `isDark`, with a prefers-color-scheme
    /// fallback) + the scroll-sync / live-update JS + an empty `#fien-content` shell.
    ///
    /// The rendered Markdown is untrusted markup, so it never shares the HTML parse stream with
    /// the page's own markup: an unterminated `<!--`, `<style>`, `<textarea>` or a stray
    /// `</article>` could otherwise swallow or escape Fien's script and shell. Instead, the
    /// nonce'd script lives in `<head>` and carries the initial body as a JS string literal,
    /// which it installs through `fienSetBody` on DOMContentLoaded (the same path live updates use).
    public static func renderPage(_ markdown: String, isDark: Bool, baseFontSize: Double = 15,
                                  allowRemoteImages: Bool = false) -> String {
        let body = renderBody(markdown)
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let size = baseFontSize.isFinite && baseFontSize > 0 ? baseFontSize : 15
        let sizeString = size == size.rounded() ? String(Int(size)) : String(size)
        return """
        <!DOCTYPE html>
        <html class="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy(nonce: nonce, allowRemoteImages: allowRemoteImages))">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <style>
        :root { --fien-font-size: \(sizeString)px; }
        \(PreviewAssets.css)
        </style>
        <script nonce="\(nonce)">
        \(PreviewAssets.js)
        (function () {
          var initial = \(javaScriptStringLiteral(body));
          function install() { window.fienSetBody(initial); initial = null; }
          if (document.readyState === "loading") {
            document.addEventListener("DOMContentLoaded", install, { once: true });
          } else {
            install();
          }
        })();
        </script>
        </head>
        <body>
        <article id="fien-content" class="markdown-body"></article>
        </body>
        </html>
        """
    }

    /// JavaScript source that calls `window.fienSetBody(html)` with `html` safely encoded as a
    /// JS string literal. Pass to `WKWebView.evaluateJavaScript`.
    public static func setBodyScript(forBody html: String) -> String {
        "window.fienSetBody(\(javaScriptStringLiteral(html)));"
    }

    /// Encodes `s` as a double-quoted JavaScript string literal.
    public static func javaScriptStringLiteral(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 16)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "<": out += "\\u003C" // avoid "</script>" if ever inlined
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}

// MARK: - Escaping

enum HTMLEscape {
    /// Escapes text content and attribute values (`&`, `<`, `>`, `"`, `'`).
    static func escape(_ s: some StringProtocol) -> String {
        var needs = false
        for b in s.utf8 where b == 0x26 || b == 0x3C || b == 0x3E || b == 0x22 || b == 0x27 {
            needs = true
            break
        }
        if !needs { return String(s) }
        var out = ""
        out.reserveCapacity(s.utf8.count + 16)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}

// MARK: - Writer

struct HTMLBodyWriter: MarkupWalker {
    var result = ""
    private var usedSlugs: [String: Int] = [:]
    private var tightListStack: [Bool] = []
    private var linkDepth = 0
    private var tableAlignments: [Table.ColumnAlignment?] = []
    private var currentColumn = 0
    private var inTableHead = false

    init() {}

    // MARK: Helpers

    private func lineAttr(_ markup: Markup) -> String {
        guard let range = markup.range else { return "" }
        return " data-line=\"\(max(0, range.lowerBound.line - 1))\""
    }

    private mutating func slug(for text: String) -> String {
        var s = ""
        for ch in text.lowercased() {
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                s.append(ch)
            } else if ch == " " {
                s.append("-")
            }
        }
        if s.isEmpty { s = "section" }
        if let n = usedSlugs[s] {
            usedSlugs[s] = n + 1
            var candidate = "\(s)-\(n + 1)"
            while usedSlugs[candidate] != nil { candidate += "-1" }
            usedSlugs[candidate] = 0
            return candidate
        }
        usedSlugs[s] = 0
        return s
    }

    /// cmark doesn't expose list tightness; infer it from source ranges: a list is loose if any
    /// two adjacent items, or adjacent blocks inside an item, are separated by a blank line.
    private func isTight(_ list: Markup) -> Bool {
        var prevEnd: Int?
        for item in list.children {
            guard let r = item.range else { continue }
            if let pe = prevEnd, r.lowerBound.line > pe + 1 { return false }
            var innerPrev: Int?
            for child in item.children {
                guard let cr = child.range else { continue }
                if let ip = innerPrev, cr.lowerBound.line > ip + 1 { return false }
                innerPrev = cr.upperBound.line
            }
            // Item ranges can swallow trailing blank lines; use the last child's end instead.
            prevEnd = innerPrev ?? r.upperBound.line
        }
        return true
    }

    // MARK: Blocks

    mutating func defaultVisit(_ markup: Markup) {
        descendInto(markup)
    }

    mutating func visitDocument(_ document: Document) {
        descendInto(document)
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
        let tightInItem = paragraph.parent is ListItem && (tightListStack.last ?? false)
        if tightInItem {
            descendInto(paragraph)
            result += "\n"
        } else {
            result += "<p\(lineAttr(paragraph))>"
            descendInto(paragraph)
            result += "</p>\n"
        }
    }

    mutating func visitHeading(_ heading: Heading) {
        let level = min(max(heading.level, 1), 6)
        let id = slug(for: heading.plainText)
        result += "<h\(level) id=\"\(HTMLEscape.escape(id))\"\(lineAttr(heading))>"
        descendInto(heading)
        result += "</h\(level)>\n"
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
        result += "<blockquote\(lineAttr(blockQuote))>\n"
        descendInto(blockQuote)
        result += "</blockquote>\n"
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        var classAttr = ""
        if let lang = codeBlock.language?.split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
           !lang.isEmpty {
            classAttr = " class=\"language-\(HTMLEscape.escape(lang))\""
        }
        result += "<pre\(lineAttr(codeBlock))><code\(classAttr)>\(HTMLEscape.escape(codeBlock.code))</code></pre>\n"
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) {
        result += "<hr\(lineAttr(thematicBreak)) />\n"
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) {
        // Raw HTML can't carry our attribute without being re-parsed; emit a zero-height anchor
        // before it so scroll sync still has a target.
        result += "<div class=\"fien-anchor\"\(lineAttr(html))></div>\n"
        result += html.rawHTML
        if !html.rawHTML.hasSuffix("\n") { result += "\n" }
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) {
        let start = orderedList.startIndex != 1 ? " start=\"\(orderedList.startIndex)\"" : ""
        let hasTasks = orderedList.listItems.contains { $0.checkbox != nil }
        result += "<ol\(start)\(hasTasks ? " class=\"contains-task-list\"" : "")\(lineAttr(orderedList))>\n"
        tightListStack.append(isTight(orderedList))
        descendInto(orderedList)
        tightListStack.removeLast()
        result += "</ol>\n"
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
        let hasTasks = unorderedList.listItems.contains { $0.checkbox != nil }
        result += "<ul\(hasTasks ? " class=\"contains-task-list\"" : "")\(lineAttr(unorderedList))>\n"
        tightListStack.append(isTight(unorderedList))
        descendInto(unorderedList)
        tightListStack.removeLast()
        result += "</ul>\n"
    }

    mutating func visitListItem(_ listItem: ListItem) {
        if let checkbox = listItem.checkbox {
            result += "<li class=\"task-list-item\"\(lineAttr(listItem))>"
            result += "<input type=\"checkbox\" class=\"task-list-item-checkbox\" disabled=\"\""
            if checkbox == .checked { result += " checked=\"\"" }
            result += " /> "
        } else {
            result += "<li\(lineAttr(listItem))>"
        }
        let loose = !(tightListStack.last ?? true)
        if loose { result += "\n" }
        descendInto(listItem)
        if result.hasSuffix("\n") && !loose { result.removeLast() }
        result += "</li>\n"
    }

    // MARK: Tables

    mutating func visitTable(_ table: Table) {
        tableAlignments = table.columnAlignments
        result += "<table\(lineAttr(table))>\n"
        descendInto(table)
        result += "</table>\n"
        tableAlignments = []
    }

    mutating func visitTableHead(_ tableHead: Table.Head) {
        inTableHead = true
        currentColumn = 0
        result += "<thead>\n<tr\(lineAttr(tableHead))>\n"
        descendInto(tableHead)
        result += "</tr>\n</thead>\n"
        inTableHead = false
    }

    mutating func visitTableBody(_ tableBody: Table.Body) {
        guard tableBody.childCount > 0 else { return }
        result += "<tbody>\n"
        descendInto(tableBody)
        result += "</tbody>\n"
    }

    mutating func visitTableRow(_ tableRow: Table.Row) {
        currentColumn = 0
        result += "<tr\(lineAttr(tableRow))>\n"
        descendInto(tableRow)
        result += "</tr>\n"
    }

    mutating func visitTableCell(_ tableCell: Table.Cell) {
        defer { currentColumn += Int(max(tableCell.colspan, 1)) }
        guard tableCell.colspan > 0 && tableCell.rowspan > 0 else { return }
        let tag = inTableHead ? "th" : "td"
        result += "<\(tag)"
        if currentColumn < tableAlignments.count, let alignment = tableAlignments[currentColumn] {
            switch alignment {
            case .left: result += " style=\"text-align: left\""
            case .center: result += " style=\"text-align: center\""
            case .right: result += " style=\"text-align: right\""
            }
        }
        if tableCell.rowspan > 1 { result += " rowspan=\"\(tableCell.rowspan)\"" }
        if tableCell.colspan > 1 { result += " colspan=\"\(tableCell.colspan)\"" }
        result += ">"
        descendInto(tableCell)
        result += "</\(tag)>\n"
    }

    // MARK: Inlines

    mutating func visitText(_ text: Text) {
        if linkDepth > 0 {
            result += HTMLEscape.escape(text.string)
        } else {
            result += Autolinker.render(text.string)
        }
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) {
        result += "<em>"; descendInto(emphasis); result += "</em>"
    }

    mutating func visitStrong(_ strong: Strong) {
        result += "<strong>"; descendInto(strong); result += "</strong>"
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
        result += "<del>"; descendInto(strikethrough); result += "</del>"
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
        result += "<code>\(HTMLEscape.escape(inlineCode.code))</code>"
    }

    mutating func visitLink(_ link: Link) {
        result += "<a href=\"\(HTMLEscape.escape(link.destination ?? ""))\""
        if let title = link.title, !title.isEmpty {
            result += " title=\"\(HTMLEscape.escape(title))\""
        }
        result += ">"
        linkDepth += 1
        descendInto(link)
        linkDepth -= 1
        result += "</a>"
    }

    mutating func visitImage(_ image: Image) {
        result += "<img src=\"\(HTMLEscape.escape(image.source ?? ""))\" alt=\"\(HTMLEscape.escape(image.plainText))\""
        if let title = image.title, !title.isEmpty {
            result += " title=\"\(HTMLEscape.escape(title))\""
        }
        result += " />"
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
        result += inlineHTML.rawHTML
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        result += "\n"
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) {
        result += "<br />\n"
    }

    mutating func visitSymbolLink(_ symbolLink: SymbolLink) {
        result += "<code>\(HTMLEscape.escape(symbolLink.destination ?? ""))</code>"
    }

    mutating func visitInlineAttributes(_ attributes: InlineAttributes) {
        descendInto(attributes)
    }
}

// MARK: - GFM extended autolinks (bare URLs / www.)

enum Autolinker {
    /// Escapes `text`, turning bare `http(s)://…`, `www.…` and `mailto:` URLs into links.
    static func render(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard text.contains("://") || text.contains("www.") else { return HTMLEscape.escape(text) }
        var out = ""
        var plainStart = 0
        var i = 0
        func isBoundaryBefore(_ idx: Int) -> Bool {
            if idx == 0 { return true }
            let c = scalars[idx - 1]
            return c == " " || c == "\t" || c == "\n" || c == "(" || c == "*" || c == "_" || c == "~" || c == "\""
        }
        func hasPrefix(_ p: String, at idx: Int) -> Bool {
            let ps = Array(p.unicodeScalars)
            guard idx + ps.count <= scalars.count else { return false }
            for k in 0..<ps.count {
                let a = scalars[idx + k].properties.lowercaseMapping
                if a != String(ps[k]) { return false }
            }
            return true
        }
        while i < scalars.count {
            var prefixLen = 0
            var hrefPrefix = ""
            if isBoundaryBefore(i) {
                if hasPrefix("https://", at: i) { prefixLen = 8 }
                else if hasPrefix("http://", at: i) { prefixLen = 7 }
                else if hasPrefix("www.", at: i) { prefixLen = 4; hrefPrefix = "http://" }
            }
            if prefixLen > 0 {
                var j = i + prefixLen
                while j < scalars.count {
                    let c = scalars[j]
                    if c == " " || c == "\t" || c == "\n" || c == "<" || c == ">" || c == "\"" { break }
                    j += 1
                }
                // Trim trailing punctuation and unbalanced ')'.
                while j > i + prefixLen {
                    let c = scalars[j - 1]
                    if "?!.,:*_~'".unicodeScalars.contains(c) {
                        j -= 1
                    } else if c == ")" {
                        var open = 0, close = 0
                        for k in i..<j { if scalars[k] == "(" { open += 1 } else if scalars[k] == ")" { close += 1 } }
                        if close > open { j -= 1 } else { break }
                    } else {
                        break
                    }
                }
                // Require a domain-ish character after the prefix.
                if j > i + prefixLen {
                    var plain = String.UnicodeScalarView()
                    plain.append(contentsOf: scalars[plainStart..<i])
                    out += HTMLEscape.escape(String(plain))
                    var url = String.UnicodeScalarView()
                    url.append(contentsOf: scalars[i..<j])
                    let urlString = String(url)
                    out += "<a href=\"\(HTMLEscape.escape(hrefPrefix + urlString))\">\(HTMLEscape.escape(urlString))</a>"
                    plainStart = j
                    i = j
                    continue
                }
            }
            i += 1
        }
        var tail = String.UnicodeScalarView()
        tail.append(contentsOf: scalars[plainStart...])
        out += HTMLEscape.escape(String(tail))
        return out
    }
}
