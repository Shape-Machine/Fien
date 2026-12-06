import AppKit
import FienTheme

public enum WhitespaceRendering: Sendable { case none, selection, all }

/// Visual configuration of an editor view.
public struct EditorStyle: Equatable {
    public var fontFamily: String = ""
    public var fontSize: CGFloat = 13
    public var lineHeightMultiple: CGFloat = 1.45
    public var ligatures: Bool = true
    public var showLineNumbers: Bool = true
    public var highlightCurrentLine: Bool = true
    public var whitespace: WhitespaceRendering = .selection
    public var indentGuides: Bool = true
    public var rulers: [Int] = []
    public var wordWrap: Bool = false
    public var scrollPastEnd: Bool = true
    public var cursorBlink: Bool = true
    public var showGitGutter: Bool = true
    /// Render Markdown inline (Obsidian-style live preview). Only takes effect for documents
    /// whose language is Markdown.
    public var markdownLivePreview: Bool = false
    /// Folder of the document, for resolving relative image paths in the live preview.
    public var documentDirectory: URL?
    public init() {}
}

public enum DiagnosticSeverity: Int, Sendable, Comparable {
    case error = 1, warning, info, hint
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct DiagnosticMark: Sendable, Hashable {
    public var range: Range<Int>
    public var severity: DiagnosticSeverity
    public var message: String
    public init(range: Range<Int>, severity: DiagnosticSeverity, message: String) {
        self.range = range
        self.severity = severity
        self.message = message
    }
}

public struct GutterMark: Sendable, Hashable {
    public enum Kind: Sendable { case added, modified, deleted }
    public var lines: Range<Int>
    public var kind: Kind
    public init(lines: Range<Int>, kind: Kind) {
        self.lines = lines
        self.kind = kind
    }
}

/// Overlays supplied by the workspace (diagnostics, git, find, spelling...).
public struct EditorDecorations {
    public var diagnostics: [DiagnosticMark] = []
    public var gutterMarks: [GutterMark] = []
    public var findMatches: [Range<Int>] = []
    public var currentFindMatch: Range<Int>?
    public var spellErrors: [Range<Int>] = []
    public var wordHighlights: [Range<Int>] = []
    public var snippetPlaceholders: [Range<Int>] = []
    public init() {}
}

/// Resolved font metrics.
struct FontMetrics {
    let font: NSFont
    let bold: NSFont
    let italic: NSFont
    let boldItalic: NSFont
    let charWidth: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let lineHeight: CGFloat
    let baseline: CGFloat   // from row top

    init(style: EditorStyle) {
        let size = style.fontSize
        var base: NSFont = style.fontFamily.isEmpty ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            : (NSFont(name: style.fontFamily, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular))
        if !style.ligatures {
            let features: [[NSFontDescriptor.FeatureKey: Any]] = [
                [.typeIdentifier: kLigaturesType, .selectorIdentifier: kCommonLigaturesOffSelector],
                [.typeIdentifier: kContextualAlternatesType, .selectorIdentifier: kContextualAlternatesOffSelector],
            ]
            let d = base.fontDescriptor.addingAttributes([.featureSettings: features])
            base = NSFont(descriptor: d, size: size) ?? base
        }
        font = base
        let fm = NSFontManager.shared
        bold = fm.convert(base, toHaveTrait: .boldFontMask)
        italic = fm.convert(base, toHaveTrait: .italicFontMask)
        boldItalic = fm.convert(bold, toHaveTrait: .italicFontMask)
        let attr = NSAttributedString(string: String(repeating: "0", count: 100), attributes: [.font: base])
        let line = CTLineCreateWithAttributedString(attr)
        charWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / 100
        ascent = base.ascender
        descent = -base.descender
        let natural = ascent + descent + max(0, base.leading)
        lineHeight = ceil(natural * style.lineHeightMultiple)
        baseline = floor((lineHeight - (ascent + descent)) / 2 + ascent)
    }

    func font(bold b: Bool, italic i: Bool) -> NSFont {
        switch (b, i) {
        case (true, true): boldItalic
        case (true, false): bold
        case (false, true): italic
        default: font
        }
    }
}

/// Diagnostics sorted by start offset with a running max of end offsets, so a redraw can find
/// the marks overlapping the visible byte range by binary search instead of scanning them all.
struct DiagnosticIndex {
    let sorted: [DiagnosticMark]
    private let maxUpper: [Int]  // maxUpper[i] = max(sorted[0...i].range.upperBound)

    init(_ marks: [DiagnosticMark]) {
        sorted = marks.sorted { $0.range.lowerBound < $1.range.lowerBound }
        var m: [Int] = []
        m.reserveCapacity(sorted.count)
        var cur = Int.min
        for d in sorted { cur = max(cur, d.range.upperBound); m.append(cur) }
        maxUpper = m
    }

    /// Marks with `range.lowerBound <= hi && range.upperBound >= lo` (same test the drawing used).
    func overlapping(_ lo: Int, _ hi: Int) -> ArraySlice<DiagnosticMark> {
        // End: first index whose lowerBound > hi.
        var a = 0, b = sorted.count
        while a < b { let mid = (a + b) / 2; if sorted[mid].range.lowerBound <= hi { a = mid + 1 } else { b = mid } }
        let end = a
        // Start: first index whose running max upper >= lo (monotonic).
        a = 0; b = end
        while a < b { let mid = (a + b) / 2; if maxUpper[mid] >= lo { b = mid } else { a = mid + 1 } }
        return sorted[a..<end]
    }

    func visible(_ lo: Int, _ hi: Int) -> [DiagnosticMark] {
        overlapping(lo, hi).filter { $0.range.upperBound >= lo }
    }
}
