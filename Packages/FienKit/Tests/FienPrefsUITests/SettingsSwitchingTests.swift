import AppKit
import Testing
@testable import FienPrefsUI

/// Switching Settings pages must not rebuild a page already shown, or rebuild the font lists:
/// both made every switch take 100–800 ms.
@MainActor
@Suite struct SettingsSwitchingTests {
    @Test func panesAreBuiltOnceAndReused() {
        let container = PaneHost.Container(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var made: [PreferencesTab: NSView] = [:]
        func show(_ tab: PreferencesTab) {
            container.show(tab) { let v = NSView(); made[tab] = v; return v }
        }
        show(.general)
        show(.editor)
        show(.general)
        show(.editor)
        show(.editor)
        #expect(container.buildCount == 2)
        #expect(container.subviews.count == 1)
        #expect(container.subviews.first === made[.editor])
        #expect(container.subviews.first?.frame == container.bounds)
        show(.general)
        #expect(container.subviews.first === made[.general])
    }

    @Test func fontListsAreBuiltOnce() async {
        let a = await FontLists.load()
        let b = await FontLists.load()
        FontLists.prewarm()
        #expect(FontLists.buildCount == 1)
        #expect(a.fixedPitch == b.fixedPitch)
        #expect(!a.fixedPitch.isEmpty)
        #expect(!a.families.isEmpty)
        #expect(a.fixedPitch.allSatisfy { !$0.postScriptName.hasPrefix(".") && !$0.displayName.isEmpty })
        #expect(FontLists.ready != nil)
    }

    @Test func pagesSurviveTheSettingsTabBeingHidden() {
        let cache = PaneHost.Cache()
        let first = cache.container()
        first.show(.editor) { NSView() }
        // The tab is hidden (the container leaves its superview) and shown again.
        #expect(cache.container() === first)
        #expect(first.buildCount == 1)
        // While it is on screen, a second Settings view gets its own container.
        let window = NSView()
        window.addSubview(first)
        let second = cache.container()
        #expect(second !== first)
        first.removeFromSuperview()
        #expect(cache.container() === first)
    }
}
