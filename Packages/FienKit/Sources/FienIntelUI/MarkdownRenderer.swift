import AppKit
import Foundation

/// Minimal Markdown -> NSAttributedString renderer for hover/documentation popups.
/// Block level: fenced code blocks (monospaced, tinted), ATX headings, horizontal rules, bullet lists,
/// paragraphs. Inline: `code`, **strong**, *emphasis*, ~~strike~~, links (via AttributedString(markdown:)).
@MainActor
struct MarkdownRenderer {
    var proseFont: NSFont
    var codeFont: NSFont
    var foreground: NSColor
    var dimmed: NSColor
    var accent: NSColor
    var codeBackground: NSColor

    init(style: PopupStyle) {
        proseFont = style.proseFont
        codeFont = NSFontManager.shared.convert(style.font, toSize: max(9, style.font.pointSize - 0.5))
        foreground = style.foreground
        dimmed = style.dimmed
        accent = style.accent
        codeBackground = style.codeBackground
    }

    func render(_ markdown: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var paragraph: [String] = []

        func separate() {
            if out.length > 0 && !out.string.hasSuffix("\n\n") {
                out.append(NSAttributedString(string: out.string.hasSuffix("\n") ? "\n" : "\n\n", attributes: [.font: proseFont]))
            }
        }
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            separate()
            // Markdown soft breaks become spaces; keep explicit hard breaks (two trailing spaces or backslash).
            var text = ""
            for (k, l) in paragraph.enumerated() {
                let hard = l.hasSuffix("  ") || l.hasSuffix("\\")
                var t = l
                if t.hasSuffix("\\") { t.removeLast() }
                text += t.trimmingCharacters(in: .whitespaces)
                if k < paragraph.count - 1 { text += hard ? "\n" : " " }
            }
            out.append(inline(text, font: proseFont, paragraphStyle: proseParagraph()))
            paragraph.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = String(trimmed.prefix(3))
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[i])
                    i += 1
                }
                i += 1
                separate()
                appendCode(code.joined(separator: "\n"), to: out)
                continue
            }
            if trimmed.isEmpty { flushParagraph(); i += 1; continue }
            if isRule(trimmed) {
                flushParagraph()
                separate()
                let ps = NSMutableParagraphStyle()
                ps.alignment = .center
                out.append(NSAttributedString(string: "\u{2500}\u{2500}\u{2500}\n", attributes: [.font: proseFont, .foregroundColor: dimmed, .paragraphStyle: ps]))
                i += 1
                continue
            }
            if trimmed.hasPrefix("#") {
                let level = trimmed.prefix { $0 == "#" }.count
                let rest = trimmed.dropFirst(level)
                if level <= 6, rest.isEmpty || rest.hasPrefix(" ") {
                    flushParagraph()
                    separate()
                    let size = proseFont.pointSize + CGFloat(max(0, 4 - level))
                    let f = NSFontManager.shared.convert(NSFont.systemFont(ofSize: size), toHaveTrait: .boldFontMask)
                    out.append(inline(rest.trimmingCharacters(in: .whitespaces), font: f, paragraphStyle: proseParagraph()))
                    i += 1
                    continue
                }
            }
            if let item = listItem(trimmed) {
                flushParagraph()
                if out.length > 0 && !out.string.hasSuffix("\n") { out.append(NSAttributedString(string: "\n")) }
                let ps = NSMutableParagraphStyle()
                ps.headIndent = 14
                ps.firstLineHeadIndent = 2
                ps.paragraphSpacing = 2
                let s = NSMutableAttributedString(string: "\u{2022} ", attributes: [.font: proseFont, .foregroundColor: dimmed, .paragraphStyle: ps])
                s.append(inline(item, font: proseFont, paragraphStyle: ps))
                s.append(NSAttributedString(string: "\n", attributes: [.font: proseFont, .paragraphStyle: ps]))
                out.append(s)
                i += 1
                continue
            }
            // Indented code block (4 spaces) when not continuing a paragraph.
            if paragraph.isEmpty, line.hasPrefix("    ") || line.hasPrefix("\t") {
                var code: [String] = []
                while i < lines.count, lines[i].hasPrefix("    ") || lines[i].hasPrefix("\t") || lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    let l = lines[i]
                    code.append(l.hasPrefix("\t") ? String(l.dropFirst()) : String(l.dropFirst(min(4, l.count))))
                    i += 1
                }
                while code.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { code.removeLast() }
                separate()
                appendCode(code.joined(separator: "\n"), to: out)
                continue
            }
            paragraph.append(line)
            i += 1
        }
        flushParagraph()
        // Trim trailing newlines.
        while out.length > 0, out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    func proseParagraph() -> NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 1.5
        return ps
    }

    func appendCode(_ code: String, to out: NSMutableAttributedString) {
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byWordWrapping
        ps.lineSpacing = 1
        out.append(NSAttributedString(string: code + "\n", attributes: [
            .font: codeFont, .foregroundColor: foreground, .backgroundColor: codeBackground, .paragraphStyle: ps,
        ]))
    }

    func isRule(_ s: String) -> Bool {
        let chars = s.filter { $0 != " " }
        guard chars.count >= 3, let f = chars.first, "-*_".contains(f) else { return false }
        return chars.allSatisfy { $0 == f }
    }

    func listItem(_ s: String) -> String? {
        for marker in ["- ", "* ", "+ "] where s.hasPrefix(marker) { return String(s.dropFirst(2)) }
        // Ordered: "1. "
        let digits = s.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count < 4 {
            let rest = s.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") { return digits + ". " + rest.dropFirst(2) }
        }
        return nil
    }

    /// Renders inline Markdown into attributed text with our fonts/colors.
    func inline(_ text: String, font: NSFont, paragraphStyle: NSParagraphStyle) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let opts = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false,
                                                           interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                           failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: opts) else {
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: foreground, .paragraphStyle: paragraphStyle])
        }
        let fm = NSFontManager.shared
        for run in parsed.runs {
            let s = String(parsed[run.range].characters)
            var f = font
            var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: foreground, .paragraphStyle: paragraphStyle]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    f = codeFont
                    attrs[.backgroundColor] = codeBackground
                }
                if intent.contains(.stronglyEmphasized) { f = fm.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = fm.convert(f, toHaveTrait: .italicFontMask) }
                if intent.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link {
                attrs[.foregroundColor] = accent
                attrs[.link] = link
                attrs[.underlineStyle] = 0
            }
            attrs[.font] = f
            out.append(NSAttributedString(string: s, attributes: attrs))
        }
        return out
    }
}
