import Foundation
import Testing
import WebKit
@testable import FienMarkdown

/// Loads rendered pages in a real WKWebView: hostile Markdown can't swallow Fien's script or
/// escape `#fien-content`, and live updates (`fienSetBody`) keep working.
@MainActor @Suite(.serialized) struct PreviewPageLoadTests {
    final class Loader: NSObject, WKNavigationDelegate {
        var done: CheckedContinuation<Void, Never>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done?.resume(); done = nil }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done?.resume(); done = nil }
    }

    func load(_ markdown: String) async -> WKWebView {
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let loader = Loader()
        w.navigationDelegate = loader
        await withCheckedContinuation { c in
            loader.done = c
            w.loadHTMLString(MarkdownHTMLRenderer.renderPage(markdown, isDark: false), baseURL: nil)
        }
        _ = loader
        return w
    }

    func eval(_ w: WKWebView, _ js: String) async -> String? {
        (try? await w.evaluateJavaScript(js)) as? String
    }

    @Test(arguments: ["<!-- open", "<style>", "<textarea>", "<script>", "</article><p id=\"out\">x</p>", "<title>"])
    func hostileBodyKeepsLiveUpdate(markdown: String) async throws {
        let w = await load("# Head\n\n" + markdown + "\n\nafter\n")
        #expect(await eval(w, "typeof window.fienSetBody") == "function")
        // Everything rendered stays inside #fien-content.
        #expect(await eval(w, "String(document.body.children.length) + document.body.firstElementChild.id") == "1fien-content")
        #expect(await eval(w, "document.querySelector('#fien-content h1') ? 'yes' : 'no'") == "yes")
        _ = try? await w.evaluateJavaScript(MarkdownHTMLRenderer.setBodyScript(forBody: "<p id=\"live\">updated</p>"))
        #expect(await eval(w, "document.getElementById('live') ? document.getElementById('live').textContent : 'missing'") == "updated")
    }
}
