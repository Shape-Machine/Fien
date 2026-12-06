import Foundation
import Testing
@testable import FienIntelUI

/// Links in hover / completion docs come from language servers: only safe schemes open.
@Suite struct PopupLinkPolicyTests {
    @Test func webAndMailLinksOpen() {
        let u = URL(string: "https://example.com/doc")!
        #expect(PopupTextView.action(for: u) == .open(u))
        #expect(PopupTextView.action(for: "mailto:a@b.c") == .open(URL(string: "mailto:a@b.c")!))
        #expect(PopupTextView.action(for: "HTTP://x.y") == .open(URL(string: "HTTP://x.y")!))
    }

    @Test func fileLinksAreOnlyRevealed() {
        let u = URL(fileURLWithPath: "/tmp/evil.app")
        #expect(PopupTextView.action(for: u) == .reveal(u))
    }

    @Test func otherSchemesAreIgnored() {
        for s in ["x-man-page://ls", "javascript:alert(1)", "vscode://foo", "smb://host/share", "not a url", ""] {
            #expect(PopupTextView.action(for: s) == .ignore)
        }
        #expect(PopupTextView.action(for: 42) == .ignore)
    }
}
