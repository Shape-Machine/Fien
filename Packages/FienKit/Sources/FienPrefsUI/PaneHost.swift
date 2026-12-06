import AppKit
import SwiftUI
import FienTheme

/// Shows the selected Settings pane. Each pane gets its own hosting view the first time it is
/// shown and is kept afterwards, so switching back is a view swap rather than a rebuild of the
/// whole form (large pickers such as the font lists are expensive to rebuild). The container lives
/// in the model's `Cache`, so the pages also survive the Settings tab being hidden and shown.
struct PaneHost: NSViewRepresentable {
    let model: PreferencesModel
    let selected: PreferencesTab

    final class Container: NSView {
        var panes: [PreferencesTab: NSView] = [:]
        private(set) var shown: PreferencesTab?
        /// How many panes were built (for tests).
        var buildCount = 0
        var environment: PaneEnvironment?

        func show(_ tab: PreferencesTab, make: () -> NSView) {
            guard tab != shown else { return }
            subviews.forEach { $0.removeFromSuperview() }
            let view: NSView
            if let cached = panes[tab] {
                view = cached
            } else {
                view = make()
                panes[tab] = view
                buildCount += 1
            }
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            shown = tab
        }
    }

    /// Holds the container between uses of the Settings tab.
    @MainActor final class Cache {
        private var container: Container?

        /// The cached container, or a new one if there is none or it is still showing elsewhere
        /// (Settings open in two windows at once: the second gets its own, uncached).
        func container(_ make: () -> Container = { Container() }) -> Container {
            if let c = container, c.superview == nil { return c }
            if container != nil { return make() }
            let c = make()
            container = c
            return c
        }
    }

    func makeNSView(context: Context) -> Container { model.paneCache.container() }

    func updateNSView(_ container: Container, context: Context) {
        let model = model
        // Hosting views made here don't inherit this view's environment; pass on what the
        // controls need to look right (the window's key state drives toggle and button colors).
        let env = context.environment
        let key = PaneEnvironment(activeState: env.controlActiveState, colorScheme: env.colorScheme)
        let root = { (tab: PreferencesTab) in
            AnyView(Self.pane(for: tab, model: model)
                .interfaceFont()
                .environment(\.controlActiveState, key.activeState)
                .environment(\.colorScheme, key.colorScheme))
        }
        if container.environment != key {
            container.environment = key
            for (tab, view) in container.panes { (view as? NSHostingView<AnyView>)?.rootView = root(tab) }
        }
        container.show(selected) {
            let host = NSHostingView(rootView: root(selected))
            host.sizingOptions = []
            return host
        }
    }

    struct PaneEnvironment: Equatable {
        var activeState: ControlActiveState
        var colorScheme: ColorScheme
    }

    @MainActor @ViewBuilder
    static func pane(for tab: PreferencesTab, model: PreferencesModel) -> some View {
        switch tab {
        case .general: GeneralPane(model: model)
        case .editor: EditorPane(model: model)
        case .appearance: AppearancePane(model: model)
        case .themes: ThemesPane(model: model)
        case .keybindings: KeybindingsPane(model: model)
        case .languageServers: LanguageServersPane(model: model)
        }
    }
}
