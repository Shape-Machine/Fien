import Foundation
import Testing
@testable import FienMarkdown

private func render(_ md: String) -> String { MarkdownHTMLRenderer.renderBody(md) }

@Suite struct MarkdownHTMLRendererTests {
    @Test func headingsWithSlugsAndLines() {
        let html = render("# Hello, World!\n\nText\n\n## Hello World\n### Hello world\n")
        #expect(html.contains(#"<h1 id="hello-world" data-line="0">Hello, World!</h1>"#))
        #expect(html.contains(#"<p data-line="2">Text</p>"#))
        #expect(html.contains(#"<h2 id="hello-world-1" data-line="4">Hello World</h2>"#))
        #expect(html.contains(#"<h3 id="hello-world-2" data-line="5">Hello world</h3>"#))
    }

    @Test func setextHeadingAndInlineMarkupInHeading() {
        let html = render("Title *em*\n=====\n")
        #expect(html.contains(#"<h1 id="title-em" data-line="0">Title <em>em</em></h1>"#))
    }

    @Test func emphasisStrongStrikeCode() {
        let html = render("*a* **b** ~~c~~ `d <e>` ***f***")
        #expect(html.contains("<em>a</em>"))
        #expect(html.contains("<strong>b</strong>"))
        #expect(html.contains("<del>c</del>"))
        #expect(html.contains("<code>d &lt;e&gt;</code>"))
        #expect(html.contains("<em><strong>f</strong></em>") || html.contains("<strong><em>f</em></strong>"))
    }

    @Test func fencedCodeBlock() {
        let html = render("intro\n\n```swift title\nlet a = 1 < 2 && \"x\"\n```\n\n    indented\n")
        #expect(html.contains(#"<pre data-line="2"><code class="language-swift">let a = 1 &lt; 2 &amp;&amp; &quot;x&quot;"#))
        #expect(html.contains("</code></pre>"))
        #expect(html.contains(#"<pre data-line="6"><code>indented"#))
    }

    @Test func blockQuote() {
        let html = render("> quoted\n> more\n>\n> second\n")
        #expect(html.contains(#"<blockquote data-line="0">"#))
        #expect(html.contains(#"<p data-line="0">quoted"#))
        #expect(html.contains(#"<p data-line="3">second</p>"#))
    }

    @Test func tightAndNestedLists() {
        let html = render("- one\n- two\n  - nested\n- three\n\n1. a\n2. b\n\n3. c\n")
        #expect(html.contains(#"<ul data-line="0">"#))
        #expect(html.contains(#"<li data-line="0">one</li>"#))
        #expect(html.contains(#"<ul data-line="2">"#))
        #expect(html.contains(#"<li data-line="2">nested</li>"#))
        #expect(!html.contains(#"<p data-line="0">one"#))
        // The ordered list has a blank line between items → loose → paragraphs.
        #expect(html.contains(#"<ol data-line="5">"#))
        #expect(html.contains(#"<p data-line="5">a</p>"#))
    }

    @Test func orderedListStart() {
        let html = render("3. x\n4. y\n")
        #expect(html.contains(#"<ol start="3" data-line="0">"#))
        #expect(html.contains(#"<li data-line="1">y</li>"#))
    }

    @Test func taskList() {
        let html = render("- [ ] todo\n- [x] done\n")
        #expect(html.contains(#"<ul class="contains-task-list" data-line="0">"#))
        #expect(html.contains(#"<li class="task-list-item" data-line="0"><input type="checkbox" class="task-list-item-checkbox" disabled="" /> todo</li>"#))
        #expect(html.contains(#"disabled="" checked="" /> done"#))
    }

    @Test func tableWithAlignment() {
        let md = """
        | Left | Center | Right | None |
        |:-----|:------:|------:|------|
        | a    | b      | c     | <d>  |
        | e    | **f**  | g     | h    |
        """
        let html = render(md)
        #expect(html.contains(#"<table data-line="0">"#))
        #expect(html.contains(#"<th style="text-align: left">Left</th>"#))
        #expect(html.contains(#"<th style="text-align: center">Center</th>"#))
        #expect(html.contains(#"<th style="text-align: right">Right</th>"#))
        #expect(html.contains("<th>None</th>"))
        #expect(html.contains(#"<tr data-line="2">"#))
        #expect(html.contains(#"<td style="text-align: center"><strong>f</strong></td>"#))
        #expect(html.contains(#"<tr data-line="3">"#))
    }

    @Test func thematicBreak() {
        #expect(render("a\n\n---\n\nb").contains(#"<hr data-line="2" />"#))
    }

    @Test func linksAndAutolinks() {
        let html = render(#"[text](https://x.com/a?b=1&c=2 "T\"t") <https://auto.link> see https://bare.example.com/path. and www.example.org"#)
        #expect(html.contains(#"<a href="https://x.com/a?b=1&amp;c=2" title="T&quot;t">text</a>"#))
        #expect(html.contains(#"<a href="https://auto.link">https://auto.link</a>"#))
        #expect(html.contains(#"<a href="https://bare.example.com/path">https://bare.example.com/path</a>."#))
        #expect(html.contains(#"<a href="http://www.example.org">www.example.org</a>"#))
    }

    @Test func noAutolinkInsideLinkOrCode() {
        let html = render("[https://a.com](https://b.com) `https://c.com`")
        #expect(html.contains(#"<a href="https://b.com">https://a.com</a>"#))
        #expect(html.contains("<code>https://c.com</code>"))
        #expect(!html.contains(#"href="https://c.com""#))
    }

    @Test func images() {
        let html = render(#"![Alt *text*](img/pic.png "Title")"#)
        #expect(html.contains(#"<img src="img/pic.png" alt="Alt text" title="Title" />"#))
    }

    @Test func rawHTMLPassthrough() {
        let html = render("<div class=\"x\">\n<b>raw</b>\n</div>\n\nInline <kbd>Cmd</kbd> html.\n")
        #expect(html.contains(#"<div class="fien-anchor" data-line="0"></div>"#))
        #expect(html.contains("<div class=\"x\">\n<b>raw</b>\n</div>"))
        #expect(html.contains(#"<p data-line="4">Inline <kbd>Cmd</kbd> html.</p>"#))
    }

    @Test func softAndHardBreaks() {
        let html = render("line one\nline two  \nline three\\\nfour")
        #expect(html.contains("line one\nline two<br />\nline three<br />\nfour"))
    }

    @Test func escaping() {
        let html = render("5 > 3 & 2 < 4 \"quoted\" 'single'\n\n# A & B < c")
        #expect(html.contains("5 &gt; 3 &amp; 2 &lt; 4 &quot;quoted&quot; &#39;single&#39;"))
        #expect(html.contains(#"<h1 id="a--b--c" data-line="2">A &amp; B &lt; c</h1>"#))
        #expect(!html.contains("“")) // no smart quotes
    }

    @Test func entitiesDecodedThenReescaped() {
        #expect(render("&amp; &copy;").contains("&amp; ©"))
    }

    @Test func dataLinesNested() {
        let md = "# T\n\n> - a\n>   b\n>\n> ```\n> code\n> ```\n\npara\n"
        let html = render(md)
        #expect(html.contains(#"<blockquote data-line="2">"#))
        #expect(html.contains(#"<ul data-line="2">"#))
        #expect(html.contains(#"<pre data-line="5">"#))
        #expect(html.contains(#"<p data-line="9">para</p>"#))
    }

    @Test func everyBlockHasDataLine() {
        let md = "# h\n\np\n\n> q\n\n- l\n\n```\nc\n```\n\n---\n\n| a |\n|---|\n| b |\n"
        let html = render(md)
        for tag in ["<h1", "<p", "<blockquote", "<ul", "<li", "<pre", "<hr", "<table"] {
            var rest = Substring(html)
            while let r = rest.range(of: tag) {
                let tagEnd = rest[r.lowerBound...].firstIndex(of: ">")!
                #expect(rest[r.lowerBound..<tagEnd].contains("data-line="), "\(tag) missing data-line")
                rest = rest[tagEnd...]
            }
        }
    }

    @Test func emptyInput() {
        #expect(render("") == "")
    }

    @Test func pageContainsAssets() {
        let page = MarkdownHTMLRenderer.renderPage("# Hi", isDark: true, baseFontSize: 16)
        #expect(page.hasPrefix("<!DOCTYPE html>"))
        #expect(page.contains(#"<html class="dark">"#))
        #expect(page.contains("--fien-font-size: 16px"))
        #expect(page.contains("prefers-color-scheme: dark"))
        #expect(page.contains("window.fienScrollToLine"))
        #expect(page.contains("window.fienSetBody"))
        #expect(page.contains("messageHandlers.fienScroll"))
        // The body is installed by script, embedded as an escaped JS string literal.
        #expect(page.contains(MarkdownHTMLRenderer.javaScriptStringLiteral(#"<h1 id="hi" data-line="0">Hi</h1>"#).dropFirst().dropLast()))
        let light = MarkdownHTMLRenderer.renderPage("x", isDark: false, baseFontSize: 14.5)
        #expect(light.contains(#"<html class="light">"#))
        #expect(light.contains("--fien-font-size: 14.5px"))
    }

    @Test func setBodyScriptEscapes() {
        let js = MarkdownHTMLRenderer.setBodyScript(forBody: "<p a=\"1\">x\\y\n\u{2028}</p>")
        let bs = "\\"
        #expect(js == "window.fienSetBody(" + "\"" + bs + "u003Cp a=" + bs + "\"1" + bs + "\">x" + bs + bs + "y" + bs + "n" + bs + "u2028" + bs + "u003C/p>\");")
    }
}
