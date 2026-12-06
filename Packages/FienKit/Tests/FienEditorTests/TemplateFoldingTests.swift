import Testing
import FienBuffer
@testable import FienEditor

@MainActor @Suite struct TemplateFoldingTests {
    let django = LanguageRegistry.language(id: "django-html")!

    @Test func oneLineBlocksDontFold() {
        let e = make("{% block t %}x{% endblock %}\n<p>a</p>\n<p>b</p>\n{% endblock %}\n", django)
        #expect(e.foldRange(at: 0) == nil)
        #expect(!e.isFoldable(line: 0))
        let i = make("{% if a %}x{% endif %}\n<p>a</p>\n<p>b</p>\n{% endif %}\n", django)
        #expect(i.foldRange(at: 0) == nil)
        // A second opener on the header line needs its own end tag.
        let two = make("{% if a %}{% if b %}\nx\n{% endif %}\ny\n{% endif %}\n", django)
        #expect(two.foldRange(at: 0) == Fold(header: 0, end: 4))
    }

    @Test func nonBlockTagsDontOpenFolds() {
        let e = make("{% include \"a.html\" %}\n<p>a</p>\n<p>b</p>\n{% endinclude %}\n", django)
        #expect(e.foldRange(at: 0) == nil)
        let assign = make("{% set x = 1 %}\na\nb\n{% endset %}\n", django)
        #expect(assign.foldRange(at: 0) == nil)
        let capture = make("{% set x %}\na\nb\n{% endset %}\n", django)
        #expect(capture.foldRange(at: 0) == Fold(header: 0, end: 3))
    }

    @Test func enclosingFoldFindsUnindentedBlocks() {
        let text = "{% block content %}\n<p>a</p>\n{% block inner %}\nx\n{% endblock %}\n<p>b</p>\n{% endblock %}\n"
        let e = make(text, django)
        #expect(e.enclosingFold(of: 1) == Fold(header: 0, end: 6))
        #expect(e.enclosingFold(of: 3) == Fold(header: 2, end: 4))
        #expect(e.enclosingFold(of: 5) == Fold(header: 0, end: 6))
        // Innermost wins over an indentation fold further out.
        let m = make("<div>\n  {% if x %}\n  <p>\n  {% endif %}\n</div>\n", django)
        #expect(m.enclosingFold(of: 2) == Fold(header: 1, end: 3))
    }
}
