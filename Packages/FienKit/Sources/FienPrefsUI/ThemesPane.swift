import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FienSettings
import FienTheme
import FienThemeStore

/// Settings ▸ Themes: browse Open VSX, preview live, install; manage installed themes.
struct ThemesPane: View {
    let model: PreferencesModel

    enum Page: String, CaseIterable { case browse = "Browse", installed = "Installed" }
    /// Remembered across Settings tabs and launches, so returning to Themes keeps the sub-tab.
    @AppStorage("fien.settings.themes.page") private var page: Page = .browse
    @State private var message: String?
    @State private var errors: String?
    @State private var dropTargeted = false

    var body: some View {
        let store = model.themeStore
        VStack(spacing: 0) {
            PaneHeader(title: "Themes", subtitle: "VS Code themes from Open VSX. Drop .vsix, .json, .tmTheme or .sublime-color-scheme files here to import.") {
                Button("Import…", systemImage: "square.and.arrow.down") { chooseFiles() }
                    .buttonStyle(.glass)
            }
            HStack {
                Picker("", selection: $page) {
                    ForEach(Page.allCases, id: \.self) { p in
                        Text(p == .installed ? "Installed (\(store.installed.count + store.looseFiles.count))" : p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if let message {
                    Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.ui(.callout)).lineLimit(1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)

            Group {
                switch page {
                case .browse: BrowseThemesView(model: model, store: store)
                case .installed: InstalledThemesView(model: model, store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            importFiles(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .onDisappear { model.cancelPreview() }
        .alert("Can’t import some themes", isPresented: Binding(get: { errors != nil }, set: { if !$0 { errors = nil } })) {
            Button("OK", role: .cancel) { errors = nil }
        } message: { Text(errors ?? "") }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.title = "Import themes"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        var types: [UTType] = [.json, .propertyList]
        for ext in ["vsix", "tmTheme", "jsonc", "sublime-color-scheme"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls)
    }

    private func importFiles(_ urls: [URL]) {
        let r = model.themeStore.importFiles(urls)
        if !r.names.isEmpty {
            message = "Imported \(r.names.joined(separator: ", "))"
            model.themesRevision += 1
            model.onThemesChanged()
            page = .installed
        }
        if !r.errors.isEmpty { errors = r.errors.joined(separator: "\n") }
    }
}

// MARK: Browse

struct BrowseThemesView: View {
    let model: PreferencesModel
    @Bindable var store: ThemeStore
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search themes", text: $store.query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onSubmit { store.search() }
                    if !store.query.isEmpty {
                        Button { store.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Picker("", selection: $store.kind) {
                    ForEach(ThemeStore.KindFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Picker("", selection: $store.sort) {
                    ForEach(CatalogSort.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 14)], spacing: 14) {
                    ForEach(store.visibleEntries) { e in
                        ThemeCard(model: model, store: store, entry: e)
                            .onAppear { if e.id == store.visibleEntries.last?.id, store.canLoadMore { store.loadMore() } }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, model.previewing == nil ? 20 : 90)
                footer
            }
        }
        .overlay(alignment: .bottom) {
            if let p = model.previewing, let e = store.entries.first(where: { $0.id == p.entryID }) {
                PreviewBar(model: model, store: store, entry: e, theme: p.theme)
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: model.previewing?.theme.name)
        .onAppear { if store.entries.isEmpty && !store.isSearching { store.search() } }
        .onChange(of: store.query) { _, _ in
            // Debounce typing.
            searchTask?.cancel()
            searchTask = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                if !store.query.isEmpty && store.sort == .popular { store.sort = .relevance } else { store.search() }
            }
        }
        .onChange(of: store.sort) { _, _ in store.search() }
    }

    @ViewBuilder private var footer: some View {
        if let err = store.searchError {
            VStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark").font(.ui(.title2)).foregroundStyle(.secondary)
                Text(err).foregroundStyle(.secondary)
                Button("Try again") { store.search() }
            }
            .padding(30)
        } else if store.isSearching {
            ProgressView().controlSize(.small).padding(24)
        } else if store.visibleEntries.isEmpty {
            Text(store.query.isEmpty ? "No themes" : "No themes match \(store.query)")
                .foregroundStyle(.secondary).padding(30)
        }
    }
}

/// One catalog entry: a code sample drawn in its theme, name, publisher and variants.
struct ThemeCard: View {
    let model: PreferencesModel
    let store: ThemeStore
    let entry: CatalogEntry
    @State private var hovering = false

    private var themes: [Theme]? { store.themes(for: entry) }

    /// The variant shown on the card: one matching the Dark/Light filter, else the system appearance.
    private var shown: Theme? {
        guard let themes, !themes.isEmpty else { return nil }
        let wantDark: Bool = switch store.kind {
        case .dark: true
        case .light: false
        case .all: model.systemIsDark
        }
        return themes.first { $0.isDark == wantDark } ?? themes.first
    }

    var body: some View {
        let selected = model.previewing?.entryID == entry.id
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                if let t = shown {
                    ThemeCodeSample(theme: t)
                } else if let err = store.previewErrors[entry.id] {
                    VStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(err).font(.ui(.caption2)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary.opacity(0.4))
                } else {
                    Rectangle().fill(.quaternary.opacity(0.4)).overlay { ProgressView().controlSize(.small) }
                }
            }
            .frame(height: 136)
            .clipped()

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(entry.displayName).font(.ui(.callout, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    if store.isInstalled(entry.id) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Installed")
                    }
                }
                HStack(spacing: 6) {
                    Text(entry.namespace).lineLimit(1)
                    Text("·")
                    Label(Self.count(entry.downloads), systemImage: "arrow.down.circle").labelStyle(.titleAndIcon)
                    Spacer(minLength: 4)
                    variantDots
                }
                .font(.ui(.caption))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator.opacity(hovering ? 1 : 0.5)),
                              lineWidth: selected ? 2 : 1)
        }
        .scaleEffect(hovering && !selected ? 1.015 : 1)
        .animation(.snappy(duration: 0.15), value: hovering)
        .onHover { hovering = $0 }
        .contentShape(Rectangle())
        .onTapGesture { if let t = shown { model.preview(t, entryID: entry.id) } }
        .help(entry.description)
        .task(id: entry.id) { await store.loadPreview(entry) }
    }

    @ViewBuilder private var variantDots: some View {
        let list = themes ?? []
        if list.count > 1 {
            HStack(spacing: 3) {
                ForEach(Array(list.prefix(5).enumerated()), id: \.offset) { _, t in
                    Circle().fill(Color(nsColor: t.background.nsColor))
                        .overlay(Circle().strokeBorder(.separator, lineWidth: 0.5))
                        .frame(width: 9, height: 9)
                        .help(t.name)
                }
                if list.count > 5 { Text("+\(list.count - 5)").lineLimit(1) }
            }
            .fixedSize()
        }
    }

    static func count(_ n: Int) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000)
        case 1_000...: String(format: "%.0fK", Double(n) / 1_000)
        default: "\(n)"
        }
    }
}

/// Shown while a theme is previewed: pick a variant, then use it, or cancel.
struct PreviewBar: View {
    let model: PreferencesModel
    let store: ThemeStore
    let entry: CatalogEntry
    let theme: Theme
    @State private var working = false
    @State private var error: String?

    var body: some View {
        let variants = store.themes(for: entry) ?? [theme]
        let darks = variants.filter(\.isDark), lights = variants.filter { !$0.isDark }
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Previewing").font(.ui(.caption)).foregroundStyle(.secondary)
                if variants.count > 1 {
                    Picker("", selection: Binding(get: { theme.name }, set: { name in
                        if let t = variants.first(where: { $0.name == name }) { model.preview(t, entryID: entry.id) }
                    })) {
                        ForEach(variants, id: \.name) { Text($0.name).tag($0.name) }
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Text(theme.name).font(.ui(.callout, weight: .semibold))
                }
            }
            if let error { Text(error).font(.ui(.caption)).foregroundStyle(.red).lineLimit(2) }
            Spacer(minLength: 8)
            if working { ProgressView().controlSize(.small) }
            Button("Cancel") { model.cancelPreview() }
                .keyboardShortcut(.cancelAction)
            if !darks.isEmpty && !lights.isEmpty {
                // A pack with both kinds: set both slots at once.
                let d = theme.isDark ? theme : darks[0], l = theme.isDark ? lights[0] : theme
                Button("Use \(l.name) & \(d.name)") { use(dark: d.name, light: l.name) }
                    .help("Use \(l.name) for light appearance and \(d.name) for dark")
            }
            Button(theme.isDark ? "Use for dark appearance" : "Use for light appearance") {
                use(dark: theme.isDark ? theme.name : nil, light: theme.isDark ? nil : theme.name)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .disabled(working)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func use(dark: String?, light: String?) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                if !store.isInstalled(entry.id) { try await store.install(entry) }
                model.useTheme(dark: dark, light: light)
            } catch {
                self.error = "Can’t install \(entry.displayName): \(errorReason(error))."
            }
        }
    }
}

/// An error as the reason part of `Can't <verb> <thing>: <reason>.`: lowercase start, no
/// trailing period.
func errorReason(_ error: any Error) -> String {
    var s = error.localizedDescription
    while s.hasSuffix(".") { s.removeLast() }
    // Lowercase a leading capital unless it starts an acronym ("URL", "SHA-256").
    if let f = s.first, f.isUppercase, s.dropFirst().first?.isLowercase ?? true {
        s = f.lowercased() + s.dropFirst()
    }
    return s
}

// MARK: Installed

struct InstalledThemesView: View {
    let model: PreferencesModel
    let store: ThemeStore
    @State private var checked = false
    @State private var error: String?

    var body: some View {
        let s = model.settings.settings
        Form {
            Section("Built-in") {
                ThemeRow(model: model, names: [ThemeLibrary.builtInDarkName, ThemeLibrary.builtInLightName],
                         title: "Fien", subtitle: "Included with Fien", current: s)
            }
            if !store.installed.isEmpty {
                Section("From Open VSX and .vsix files") {
                    ForEach(store.installed) { m in
                        ThemeRow(model: model, names: model.themes.themeNames(inPackage: m.id), title: m.displayName,
                                 subtitle: "\(m.publisher) · v\(m.version)\(m.source == "file" ? " · imported" : "")", current: s) {
                            if store.busy.contains(m.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                if store.hasUpdate(m) {
                                    Button("Update to \(store.latestVersions[m.id] ?? "")") { update(m) }
                                }
                                Button("Uninstall", role: .destructive) { remove("uninstall \(m.displayName)") { try store.uninstall(m.id) } }
                            }
                        }
                    }
                }
            }
            if !store.looseFiles.isEmpty {
                Section("Theme files") {
                    ForEach(store.looseFiles, id: \.file) { f in
                        ThemeRow(model: model, names: [f.name], title: f.name, subtitle: f.file, current: s) {
                            Button("Delete", role: .destructive) { remove("delete \(f.file)") { try store.removeLooseFile(f.file) } }
                        }
                    }
                }
            }
            let errors = model.themes.loadErrors
            if !errors.isEmpty {
                Section("Problems") {
                    ForEach(errors.keys.sorted(), id: \.self) { k in ErrorText(message: "\(k): \(errors[k] ?? "")") }
                }
            }
            if let error { Section { ErrorText(message: error) } }
            Section {
                Text("Themes are stored in \(model.themes.userThemesDirectory.path).")
                    .font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .task {
            guard !checked else { return }
            checked = true
            await store.checkForUpdates()
        }
    }

    private func update(_ m: ThemePackageManifest) {
        Task {
            do { try await store.update(m); model.themesRevision += 1; model.onThemesChanged() } catch { self.error = "Can’t update \(m.displayName): \(errorReason(error))." }
        }
    }

    /// Runs `body`; on failure shows `Can't <action>: <reason>.` (`action` is e.g. "delete x.json").
    private func remove(_ action: String, _ body: () throws -> Void) {
        do { try body(); model.themesRevision += 1; model.onThemesChanged() } catch let e { error = "Can’t \(action): \(errorReason(e))." }
    }
}

/// A package or file: its variants as chips (click to use in the matching mode), plus trailing actions.
struct ThemeRow<Trailing: View>: View {
    let model: PreferencesModel
    let names: [String]
    let title: String
    let subtitle: String
    let current: FienSettings.Settings
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.ui(.body, weight: .medium))
                    Text(subtitle).font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Spacer()
                trailing()
            }
            FlowChips(names: names, model: model, current: current)
        }
        .padding(.vertical, 2)
    }
}

extension ThemeRow where Trailing == EmptyView {
    init(model: PreferencesModel, names: [String], title: String, subtitle: String, current: FienSettings.Settings) {
        self.init(model: model, names: names, title: title, subtitle: subtitle, current: current) { EmptyView() }
    }
}

struct FlowChips: View {
    let names: [String]
    let model: PreferencesModel
    let current: FienSettings.Settings

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(names, id: \.self) { name in
                    let t = model.themes.theme(named: name)
                    let inUse = name == current.themeDark || name == current.themeLight
                    Menu {
                        Button("Use for dark appearance") { model.useTheme(dark: name, light: nil) }
                        Button("Use for light appearance") { model.useTheme(dark: nil, light: name) }
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(Color(nsColor: (t?.background ?? .init(hex: "#808080")).nsColor))
                                .overlay(Circle().strokeBorder(.separator, lineWidth: 0.5))
                                .frame(width: 10, height: 10)
                            Text(name).font(.ui(.caption))
                            if name == current.themeDark { Image(systemName: "moon.fill").font(.ui(.caption2)) }
                            if name == current.themeLight { Image(systemName: "sun.max.fill").font(.ui(.caption2)) }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(inUse ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: Capsule())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
        }
        .scrollIndicators(.never)
    }
}

// MARK: Code sample

/// A few lines of code drawn with a theme's colors, used on cards and in previews.
struct ThemeCodeSample: View {
    let theme: Theme

    private typealias Tok = (String, String?)   // text, scope (nil = plain foreground)
    private static let lines: [[Tok]] = [
        [("// Greet everyone, politely", "comment.line")],
        [("func", "storage.type.function keyword"), (" ", nil), ("greet", "entity.name.function"), ("(", nil),
         ("names", "variable.parameter"), (": [", nil), ("String", "entity.name.type support.type"), ("]) {", nil)],
        [("    ", nil), ("let", "keyword"), (" count = ", nil), ("42", "constant.numeric"), (" * ", nil), ("names", "variable"),
         (".", nil), ("count", "variable.other.property")],
        [("    ", nil), ("for", "keyword.control"), (" name ", nil), ("in", "keyword.control"), (" names {", nil)],
        [("        ", nil), ("print", "support.function"), ("(", nil), ("\"Hello, \\(name)!\"", "string.quoted.double"), (")", nil)],
        [("    }", nil)],
        [("    ", nil), ("return", "keyword.control"), (" ", nil), ("true", "constant.language")],
        [("}", nil)],
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            ForEach(Array(Self.lines.enumerated()), id: \.offset) { i, line in
                HStack(spacing: 6) {
                    Text("\(i + 1)").foregroundStyle(Color(nsColor: theme.gutterForeground.nsColor)).frame(width: 12, alignment: .trailing)
                    line.reduce(Text("")) { acc, tok in acc + styled(tok) }
                        .lineLimit(1)
                }
                .padding(.vertical, 0.5)
                .background(i == 2 ? Color(nsColor: theme.lineHighlight.nsColor) : .clear)
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: theme.background.nsColor))
    }

    private func styled(_ tok: Tok) -> Text {
        var style: TokenStyle?
        if let scopes = tok.1 {
            for s in scopes.split(separator: " ") {
                if let st = theme.style(forScope: String(s)), st.foreground != nil { style = st; break }
            }
        }
        var t = Text(tok.0).foregroundColor(Color(nsColor: (style?.foreground ?? theme.foreground).nsColor))
        if style?.bold == true { t = t.bold() }
        if style?.italic == true { t = t.italic() }
        return t
    }
}
