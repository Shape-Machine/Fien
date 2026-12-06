import AppKit
import SwiftUI
import Testing
import FienTheme
@testable import FienPrefsUI

/// The Settings page uses the interface font, and follows changes to it in place.
@MainActor
@Suite(.serialized) struct SettingsInterfaceFontTests {
    @Test func textStylesScaleWithTheInterfaceFont() {
        #expect(InterfaceFont.designMetrics(for: .body).size == 13)
        #expect(InterfaceFont.designMetrics(for: .callout).size == 12)
        #expect(InterfaceFont.designMetrics(for: .caption).size == 10)
        #expect(InterfaceFont.designMetrics(for: .title3).size == 15)
        #expect(InterfaceFont.designMetrics(for: .headline).weight == .bold)
    }

    /// A pane's hosting view (made once and cached, like `PaneHost`'s) re-lays-out when the
    /// interface font changes, without being rebuilt.
    @Test func cachedPaneFollowsInterfaceFontChanges() async throws {
        let font = InterfaceFont.shared
        let saved = (font.family, font.size)
        defer { font.update(family: saved.0, size: saved.1) }
        font.update(family: "", size: 13)

        let container = PaneHost.Container(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
        var host: NSHostingView<AnyView>?
        container.show(.general) {
            let h = NSHostingView(rootView: AnyView(Text("Interface font sample").interfaceFont()))
            host = h
            return h
        }
        let h = try #require(host)
        let before = h.fittingSize

        font.update(family: "", size: 20)
        for _ in 0..<50 where h.fittingSize.width <= before.width {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(h.fittingSize.width > before.width * 1.3)
        #expect(h.fittingSize.height > before.height)

        container.show(.editor) { NSView() }
        container.show(.general) { Issue.record("rebuilt"); return NSView() }
        #expect(container.subviews.first === h)
        #expect(container.buildCount == 2)
    }
}
