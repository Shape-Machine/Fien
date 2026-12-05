import AppKit
import SwiftUI
import FienSettings
import FienLSP
import FienTheme

/// The tabs of the preferences window.
public enum PreferencesTab: String, CaseIterable, Sendable {
    case general, editor, appearance, keybindings, languageServers

    var title: String {
        switch self {
        case .general: "General"
        case .editor: "Editor"
        case .appearance: "Appearance"
        case .keybindings: "Key Bindings"
        case .languageServers: "Languages"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .editor: "character.cursor.ibeam"
        case .appearance: "paintpalette"
        case .keybindings: "keyboard"
        case .languageServers: "server.rack"
        }
    }

    /// Words a user might search for, so the sidebar search can find the pane that holds a setting.
    var keywords: [String] {
        switch self {
        case .general: ["session", "hot exit", "restore", "exclude", "files", "search", "gitignore", "terminal", "shell",
                        "large file", "threshold", "limits"]
        case .editor: ["font", "size", "ligatures", "line height", "tab", "spaces", "indent", "indentation", "wrap",
                       "rulers", "whitespace", "line numbers", "cursor", "blink", "scroll", "brackets", "trim",
                       "newline", "spell", "git gutter", "completion", "suggest", "words"]
        case .appearance: ["theme", "dark", "light", "color", "colour", "import", "layout", "tabs", "vertical tabs",
                           "sidebar", "left", "right", "top", "bottom"]
        case .keybindings: ["keys", "shortcut", "keymap", "binding", "chord"]
        case .languageServers: ["lsp", "language server", "install", "completion", "diagnostics", "restart", "path"]
        }
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return true }
        return title.lowercased().contains(q) || keywords.contains { $0.contains(q) || q.contains($0) }
    }
}

/// Shared state and callbacks for the preference panes.
@MainActor @Observable
final class PreferencesModel {
    var selectedTab: PreferencesTab = .general
    /// Bumped after a theme import so pickers re-read `availableThemeNames`.
    var themesRevision = 0

    let settings: SettingsStore
    let keymap: KeymapStore
    let themes: ThemeLibrary
    let servers: ServerManager
    let onOpenFile: (URL) -> Void
    let onThemesChanged: () -> Void
    let onRestartServers: () -> Void

    init(settings: SettingsStore, keymap: KeymapStore, themes: ThemeLibrary, servers: ServerManager,
         onOpenFile: @escaping (URL) -> Void, onThemesChanged: @escaping () -> Void,
         onRestartServers: @escaping () -> Void) {
        self.settings = settings
        self.keymap = keymap
        self.themes = themes
        self.servers = servers
        self.onOpenFile = onOpenFile
        self.onThemesChanged = onThemesChanged
        self.onRestartServers = onRestartServers
    }
}

/// The single Fien settings window.
@MainActor
public final class PreferencesWindowController: NSWindowController {
    private let model: PreferencesModel

    public init(settings: SettingsStore, keymap: KeymapStore, themes: ThemeLibrary, servers: ServerManager,
                onOpenFile: @escaping (URL) -> Void,
                onThemesChanged: @escaping () -> Void,
                onRestartServers: @escaping () -> Void) {
        let model = PreferencesModel(settings: settings, keymap: keymap, themes: themes, servers: servers,
                                     onOpenFile: onOpenFile, onThemesChanged: onThemesChanged,
                                     onRestartServers: onRestartServers)
        self.model = model
        let hosting = NSHostingController(rootView: PreferencesRootView(model: model))
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.contentViewController = hosting
        window.title = "Settings"
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 680, height: 440)
        window.setContentSize(NSSize(width: 820, height: 560))
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FienPreferencesWindow")
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows the window (bringing it to the front), optionally switching to `tab`.
    public func show(tab: PreferencesTab?) {
        if let tab { model.selectedTab = tab }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// Owns the Settings page state so it can be shown inside an editor tab.
@MainActor
public final class PreferencesController {
    let model: PreferencesModel

    public init(settings: SettingsStore, keymap: KeymapStore, themes: ThemeLibrary, servers: ServerManager,
                onOpenFile: @escaping (URL) -> Void,
                onThemesChanged: @escaping () -> Void,
                onRestartServers: @escaping () -> Void) {
        model = PreferencesModel(settings: settings, keymap: keymap, themes: themes, servers: servers,
                                 onOpenFile: onOpenFile, onThemesChanged: onThemesChanged,
                                 onRestartServers: onRestartServers)
    }

    /// Switches the page shown (nil keeps the current one).
    public func select(_ tab: PreferencesTab?) {
        if let tab { model.selectedTab = tab }
    }

    /// The whole Settings page: section list plus the selected section.
    public var view: some View { PreferencesRootView(model: model) }
}

struct PreferencesRootView: View {
    @Bindable var model: PreferencesModel
    @State private var query = ""

    private var visibleTabs: [PreferencesTab] { PreferencesTab.allCases.filter { $0.matches(query) } }

    var body: some View {
        // A plain split (not NavigationSplitView), so it can live inside an editor tab
        // without adding a toolbar to the window.
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search settings", text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(spacing: 2) {
                    ForEach(visibleTabs, id: \.self) { tab in
                        let selected = tab == model.selectedTab
                        Button { model.selectedTab = tab } label: {
                            Label(tab.title, systemImage: tab.systemImage)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .frame(height: 28)
                                .background(selected ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.clear),
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if visibleTabs.isEmpty {
                        Text("No matching settings").foregroundStyle(.secondary).font(.callout).padding(.top, 8)
                    }
                }
                Spacer(minLength: 0)
                Button("Edit settings.json", systemImage: "curlybraces") { model.onOpenFile(model.settings.fileURL) }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(width: 210)
            Divider()
            pane(for: model.selectedTab)
                .id(model.selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: query) { _, _ in
            if let first = visibleTabs.first, !visibleTabs.contains(model.selectedTab) { model.selectedTab = first }
        }
        .onSubmit { if let first = visibleTabs.first { model.selectedTab = first } }
    }

    @ViewBuilder
    private func pane(for tab: PreferencesTab) -> some View {
        switch tab {
        case .general: GeneralPane(model: model)
        case .editor: EditorPane(model: model)
        case .appearance: AppearancePane(model: model)
        case .keybindings: KeybindingsPane(model: model)
        case .languageServers: LanguageServersPane(model: model)
        }
    }
}
