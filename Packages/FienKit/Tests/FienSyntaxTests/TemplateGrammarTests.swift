import Testing
import FienBuffer
@testable import FienSyntax

/// Template languages: queries load, template syntax is coloured, and the HTML between template
/// tags is coloured too (combined injection).
@MainActor
@Suite struct TemplateGrammarTests {
    /// (grammar, sample, text of a template token that must be coloured)
    nonisolated static let samples: [(String, String, String)] = [
        ("htmldjango", "{% extends \"base.html\" %}\n<div class=\"a\">{{ user.name|upper }}</div>\n{# note #}\n", "extends"),
        ("jinja", "{% for item in items %}\n<li class=\"x\">{{ item.title }}</li>\n{% endfor %}\n", "for"),
        ("erb", "<ul class=\"x\">\n<% items.each do |i| %><li><%= i %></li><% end %>\n</ul>\n", "<%="),
        ("ejs", "<ul class=\"x\">\n<% items.forEach(function (i) { %><li><%= i %></li><% }) %>\n</ul>\n", "function"),
        ("twig", "{% if user %}\n<p class=\"x\">{{ user.name|title }}</p>\n{% endif %}\n", "if"),
        ("blade", "<div class=\"x\">\n@if($user)\n  {{ $user->name }}\n@endif\n</div>\n", "@if"),
        ("liquid", "{% if product %}\n<h1 class=\"x\">{{ product.title | upcase }}</h1>\n{% endif %}\n", "if"),
        ("glimmer", "<div class=\"x\">\n{{#if this.show}}<MyThing @a={{this.b}} />{{/if}}\n</div>\n", "if"),
        ("gotmpl", "<div class=\"x\">\n{{ range .Items }}<p>{{ .Name }}</p>{{ end }}\n</div>\n", "range"),
    ]

    @Test(arguments: samples.map(\.0))
    func queriesLoad(_ name: String) throws {
        let g = try #require(GrammarRegistry.grammar(named: name))
        #expect(g.highlights != nil, "\(name) highlights failed to load")
        if name != "jinja_inline" { #expect(g.injections != nil, "\(name) injections failed to load") }
    }

    @Test func helperGrammarsLoad() throws {
        #expect(GrammarRegistry.grammar(named: "jinja_inline")?.highlights != nil)
        #expect(GrammarRegistry.grammar(named: "gotmpl_yaml")?.injections != nil)
    }

    @Test(arguments: samples)
    func coloursTemplateAndHTML(_ sample: (String, String, String)) throws {
        let (name, text, token) = sample
        let buf = TextBuffer(text)
        let h = try #require(SyntaxHighlighter(grammarName: name, buffer: buf))
        let spans = h.highlights(in: 0..<buf.length)
        let s = buf.string
        func offset(_ needle: String) -> Int { s.utf8.distance(from: s.utf8.startIndex, to: s.range(of: needle)!.lowerBound) }
        let t = offset(token)
        #expect(spans.contains { $0.range.contains(t) }, "\(name): template token “\(token)” not coloured: \(spans.map { ($0.range, $0.capture) })")
        // HTML attribute name, from the combined HTML parse (Blade and Glimmer parse HTML themselves).
        let attr = offset("class")
        #expect(spans.contains { $0.range.contains(attr) && $0.capture.hasPrefix("attribute") },
                "\(name): HTML around the template isn’t coloured: \(spans.map { ($0.range, $0.capture) })")
    }

    @Test func yamlTemplates() throws {
        let buf = TextBuffer("apiVersion: v1\nkind: {{ .Values.kind }}\n")
        let h = try #require(SyntaxHighlighter(grammarName: "gotmpl_yaml", buffer: buf))
        let spans = h.highlights(in: 0..<buf.length)
        // YAML around the template (a key at the start) and the template itself.
        #expect(spans.contains { $0.range.lowerBound == 0 }, "\(spans.map { ($0.range, $0.capture) })")
        #expect(spans.contains { $0.capture.hasPrefix("variable") }, "\(spans.map { ($0.range, $0.capture) })")
    }
}
