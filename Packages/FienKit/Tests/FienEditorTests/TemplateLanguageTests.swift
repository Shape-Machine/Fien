import Testing
import Foundation
import FienBuffer
@testable import FienEditor

@MainActor
struct TemplateLanguageTests {
    func lang(_ id: String) -> Language { LanguageRegistry.language(id: id)! }

    @Test func extensions() {
        let cases: [(String, String)] = [
            ("/p/page.html.erb", "erb"), ("/p/home.blade.php", "blade"), ("/p/x.php", "plaintext"),
            ("/p/base.html.twig", "twig"), ("/p/a.j2", "jinja"), ("/p/a.njk", "jinja"),
            ("/p/card.liquid", "liquid"), ("/p/x.hbs", "handlebars"), ("/p/x.gohtml", "go-template"),
            ("/p/values.yaml.tmpl", "helm"), ("/p/v.ejs", "ejs"), ("/p/a.html", "html"),
        ]
        for (path, id) in cases {
            #expect(LanguageRegistry.detect(path: path, fileExists: { _ in false }).id == id, "\(path)")
        }
    }

    @Test func associationsWin() {
        let a = ["*.html": "django-html", "emails/**/*.txt": "Jinja"]
        #expect(LanguageRegistry.detect(path: "/p/a.html", associations: a, fileExists: { _ in false }).id == "django-html")
        #expect(LanguageRegistry.detect(path: "/p/emails/welcome/body.txt", associations: a, fileExists: { _ in false }).id == "jinja")
        #expect(LanguageRegistry.detect(path: "/p/notes.txt", associations: a, fileExists: { _ in false }).id == "plaintext")
    }

    @Test func projectFolders() {
        let files: Set<String> = ["/site/manage.py", "/chart/Chart.yaml", "/blog/hugo.toml"]
        let exists: (String) -> Bool = { files.contains($0) }
        #expect(LanguageRegistry.detect(path: "/site/app/templates/app/x.html", fileExists: exists).id == "django-html")
        #expect(LanguageRegistry.detect(path: "/chart/templates/deploy.yaml", fileExists: exists).id == "helm")
        #expect(LanguageRegistry.detect(path: "/chart/templates/_helpers.tpl", fileExists: exists).id == "helm")
        #expect(LanguageRegistry.detect(path: "/blog/layouts/_default/single.html", fileExists: exists).id == "go-template")
        #expect(LanguageRegistry.detect(path: "/other/templates/x.html", fileExists: exists).id == "html")
    }

    @Test func contentSniffing() {
        let none: (String) -> Bool = { _ in false }
        #expect(LanguageRegistry.detect(path: "/p/a.html", head: "{% extends \"base.html\" %}", fileExists: none).id == "django-html")
        #expect(LanguageRegistry.detect(path: "/p/a.html", head: "<ul>{{#each items}}", fileExists: none).id == "handlebars")
        #expect(LanguageRegistry.detect(path: "/p/a.html", head: "<p><%= user.name %></p>", fileExists: none).id == "ejs")
        #expect(LanguageRegistry.detect(path: "/p/a.html", head: "<p>{{ name }}</p>", fileExists: none).id == "html")
    }

    @Test func autoCloseTags() {
        let e = make("<p>|</p>", lang("django-html"))
        e.insertText("{")
        e.insertText("%")
        #expect(render(e) == "<p>{% | %}</p>")
        let g = make("|", lang("django-html"))
        g.insertText("{")
        g.insertText("{")
        #expect(render(g) == "{{ | }}")
        let r = make("|", lang("erb"))
        r.insertText("<")
        r.insertText("%")
        #expect(render(r) == "<% | %>")
        let h = make("|", lang("handlebars"))
        h.insertText("{")
        h.insertText("{")
        #expect(render(h) == "{{|}}")
        // Not in languages without template tags.
        let s = make("|", lang("swift"))
        s.insertText("{")
        s.insertText("{")
        #expect(s.buffer.string == "{{}}")
    }

    @Test func lineComments() {
        let e = make("  <p>a</p>\n  {{ b }}", lang("django-html"))
        e.selectAll()
        e.toggleLineComment()
        #expect(e.buffer.string == "  {# <p>a</p> #}\n  {# {{ b }} #}")
        e.toggleLineComment()
        #expect(e.buffer.string == "  <p>a</p>\n  {{ b }}")
        let b = make("@if($x)|", lang("blade"))
        b.toggleLineComment()
        #expect(b.buffer.string == "{{-- @if($x) --}}")
    }

    @Test func foldsUnindentedBlocks() {
        let text = "{% block content %}\n<p>a</p>\n{% block inner %}\nx\n{% endblock %}\n<p>b</p>\n{% endblock %}\n"
        let e = make(text, lang("django-html"))
        #expect(e.isFoldable(line: 0))
        #expect(e.foldRange(at: 0) == Fold(header: 0, end: 6))
        #expect(e.foldRange(at: 2) == Fold(header: 2, end: 4))
        // Indented blocks include their end tag.
        let i = make("{% if x %}\n  a\n  b\n{% endif %}\n", lang("django-html"))
        #expect(i.foldRange(at: 0) == Fold(header: 0, end: 3))
    }
}
