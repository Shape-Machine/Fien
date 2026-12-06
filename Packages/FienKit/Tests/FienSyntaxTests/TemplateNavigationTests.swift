import Testing
@testable import FienSyntax

struct TemplateNavigationTests {
    @Test func blockSymbols() {
        let text = "{% extends \"base.html\" %}\n{% block content %}\n  {% block inner %}x{% endblock %}\n{% endblock %}\n{% macro row(x) %}{% endmacro %}"
        let s = TemplateNavigation.symbols(grammar: "jinja", text: text)
        #expect(s.map(\.name) == ["content", "inner", "row"])
        #expect(s.map(\.depth) == [0, 1, 0])
        #expect(s.map(\.line) == [1, 2, 4])
        let bytes = Array(text.utf8)
        #expect(String(decoding: bytes[s[0].range], as: UTF8.self) == "content")
    }

    @Test func otherLanguages() {
        #expect(TemplateNavigation.symbols(grammar: "gotmpl", text: "{{ define \"header\" }}x{{ end }}").map(\.name) == ["header"])
        #expect(TemplateNavigation.symbols(grammar: "blade", text: "@section('title', 'Home')\n@section('body')\nx\n@endsection").map(\.depth) == [0, 0])
        #expect(TemplateNavigation.symbols(grammar: "glimmer", text: "{{#*inline \"nav\"}}x{{/inline}}").map(\.name) == ["nav"])
    }

    @Test func references() {
        let line = "{% extends \"layouts/base.html\" %}"
        #expect(TemplateNavigation.reference(grammar: "htmldjango", line: line, column: 15) == "layouts/base.html")
        #expect(TemplateNavigation.reference(grammar: "htmldjango", line: line, column: 3) == nil)
        #expect(TemplateNavigation.reference(grammar: "htmldjango", line: "<a href=\"x.html\">", column: 11) == nil)
        #expect(TemplateNavigation.reference(grammar: "glimmer", line: "{{> user-card }}", column: 6) == "user-card")
        #expect(TemplateNavigation.reference(grammar: "blade", line: "@include('partials.nav')", column: 12) == "partials.nav")
    }

    @Test func resolution() {
        let files = ["/p/app/templates/base.html", "/p/other/base.html", "/p/resources/views/partials/nav.blade.php",
                     "/p/app/views/shared/_form.html.erb", "/p/snippets/card.liquid"]
        #expect(TemplateNavigation.resolve(grammar: "htmldjango", name: "base.html", files: files, from: "/p/app/templates/x.html").first == "/p/app/templates/base.html")
        #expect(TemplateNavigation.resolve(grammar: "blade", name: "partials.nav", files: files, from: "").first == "/p/resources/views/partials/nav.blade.php")
        #expect(TemplateNavigation.resolve(grammar: "erb", name: "shared/form", files: files, from: "").first == "/p/app/views/shared/_form.html.erb")
        #expect(TemplateNavigation.resolve(grammar: "liquid", name: "card", files: files, from: "").first == "/p/snippets/card.liquid")
        #expect(TemplateNavigation.resolve(grammar: "htmldjango", name: "missing.html", files: files, from: "").isEmpty)
    }
}
