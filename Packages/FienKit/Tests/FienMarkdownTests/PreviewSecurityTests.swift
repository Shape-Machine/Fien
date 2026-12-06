import Foundation
import Testing
@testable import FienMarkdown

@Suite struct PreviewSecurityTests {
    @Test func onlyOurScriptCarriesTheNonce() throws {
        let page = MarkdownHTMLRenderer.renderPage("# Hi\n\n<script>alert(1)</script>\n\n<img src=x onerror=alert(2)>\n", isDark: false)
        let csp = try #require(page.range(of: #"Content-Security-Policy" content="([^"]+)""#, options: .regularExpression))
        let policy = String(page[csp])
        #expect(policy.contains("default-src 'none'"))
        #expect(!policy.contains("script-src 'unsafe-inline'"))
        // Exactly one script tag with a nonce: ours. The Markdown's script tag has none.
        let nonced = page.components(separatedBy: "<script nonce=\"").count - 1
        #expect(nonced == 1)
        // The Markdown's script tag only ever appears inside the escaped JS string literal.
        #expect(!page.contains("<script>alert(1)</script>"))
        #expect(page.contains("\\u003Cscript>alert(1)\\u003C/script>"))
        // The policy's nonce matches our script's.
        let nonce = try #require(page.firstMatch(of: /<script nonce="([0-9A-F]+)">/)?.1)
        #expect(policy.contains("'nonce-\(nonce)'"))
    }

    @Test func noncesDifferPerPage() throws {
        let a = MarkdownHTMLRenderer.renderPage("x", isDark: false).firstMatch(of: /nonce="([0-9A-F]+)"/)?.1
        let b = MarkdownHTMLRenderer.renderPage("x", isDark: false).firstMatch(of: /nonce="([0-9A-F]+)"/)?.1
        #expect(a != nil && a != b)
    }

    /// Untrusted markup never shares the parse stream with Fien's own markup: the nonce'd
    /// script is in <head>, the body is an empty shell, and hostile constructs that would
    /// swallow a trailing script or escape the article stay inside the JS string literal.
    @Test(arguments: [
        "<!-- unterminated comment",
        "<style>",
        "<textarea>",
        "<script>",
        "<title>",
        "<xmp>",
        "<plaintext>",
        "</article><p>escaped</p>",
        "</script><script>alert(1)</script>",
        "<noscript>",
        "<iframe>",
    ])
    func untrustedBodyCannotBreakPageStructure(markdown: String) throws {
        let page = MarkdownHTMLRenderer.renderPage("# Title\n\n" + markdown + "\n\ntext\n", isDark: false)
        let headEnd = try #require(page.range(of: "</head>"))
        let head = page[..<headEnd.lowerBound]
        let tail = page[headEnd.upperBound...]
        // Our script is in <head>.
        #expect(head.contains("<script nonce=\""))
        #expect(head.contains("window.fienSetBody"))
        // After </head>, only the fixed shell.
        #expect(tail.trimmingCharacters(in: .whitespacesAndNewlines)
                == "<body>\n<article id=\"fien-content\" class=\"markdown-body\"></article>\n</body>\n</html>")
        // Inside <head> nothing raw-HTML-ish from the body survives unescaped: every "<" in the
        // script is one of ours (the script's own close tag is outside the slice we check).
        let scriptStart = try #require(head.range(of: "<script nonce=\""))
        let script = head[scriptStart.upperBound...]
        let closes = script.components(separatedBy: "</script>").count - 1
        #expect(closes == 1)
        #expect(!script.contains("<!--"))
        #expect(!script.contains("</article"))
    }

    @Test func remoteImagesAreOptIn() {
        let off = MarkdownHTMLRenderer.contentSecurityPolicy(nonce: "N")
        #expect(off.contains("img-src file: data:;"))
        #expect(off.contains("media-src file:;"))
        #expect(!off.contains("https:"))
        #expect(!off.contains("http:"))
        let on = MarkdownHTMLRenderer.contentSecurityPolicy(nonce: "N", allowRemoteImages: true)
        #expect(on.contains("img-src file: data: https: http:"))
        #expect(on.contains("media-src file: https: http:"))
        let page = MarkdownHTMLRenderer.renderPage("![x](https://example.com/a.png)", isDark: false)
        #expect(page.contains("img-src file: data:;"))
        let pageOn = MarkdownHTMLRenderer.renderPage("x", isDark: false, allowRemoteImages: true)
        #expect(pageOn.contains("img-src file: data: https: http:"))
    }

    @Test func linkPolicy() {
        let page = URL(fileURLWithPath: "/repo/")
        func d(_ s: String, click: Bool = true, first: Bool = false) -> PreviewLinkPolicy {
            PreviewLinkPolicy.decide(url: URL(string: s), pageURL: page, isLinkClick: click, isFirstLoad: first)
        }
        #expect(d("file:///repo/", click: false, first: true) == .allow)
        #expect(d("https://example.com") == .openExternally)
        #expect(d("mailto:a@example.com") == .openExternally)
        #expect(d("file:///repo/build.command") == .reveal)
        #expect(d("x-apple.systempreferences:com.apple.preference") == .cancel)
        #expect(d("javascript:alert(1)") == .cancel)
        #expect(d("file:///repo/#install") == .allow)
        // Not a click (meta refresh, script, form): never navigates away.
        #expect(d("https://evil.example", click: false) == .cancel)
    }
}
