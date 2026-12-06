import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FienSettings
import FienTheme

struct AppearancePane: View {
    let model: PreferencesModel
    @State private var families: [String] = FontLists.ready?.families ?? []

    var body: some View {
        let store = model.settings
        let s = store.settings
        _ = model.themesRevision   // re-evaluate after imports
        _ = model.themeStore.revision
        let names = model.themes.availableThemeNames
        let loadErrors = model.themes.loadErrors
        return VStack(spacing: 0) {
            PaneHeader(title: "Appearance", subtitle: "Fien follows the system light/dark appearance.") {
                Button("Browse Themes", systemImage: "swatchpalette") { model.selectedTab = .themes }
                    .buttonStyle(.glass)
            }
            Form {
                Section("Layout") {
                    Picker("Tabs", selection: store.binding(\.tabPlacement)) {
                        Text("Left").tag(TabPlacement.left)
                        Text("Right").tag(TabPlacement.right)
                        Text("Top").tag(TabPlacement.top)
                        Text("Bottom").tag(TabPlacement.bottom)
                    }
                    .pickerStyle(.segmented)
                    Picker("Sidebar", selection: store.binding(\.sidebarPosition)) {
                        Text("Left").tag(SidebarPosition.left)
                        Text("Right").tag(SidebarPosition.right)
                    }
                    .pickerStyle(.segmented)
                    Picker("Sidebar rows", selection: Binding(
                        get: { [20.0, 24.0, 30.0].contains(s.sidebarRowHeight) ? s.sidebarRowHeight : -1 },
                        set: { if $0 > 0 { store.update(\.sidebarRowHeight, $0) } })) {
                        Text("Compact").tag(20.0)
                        Text("Regular").tag(24.0)
                        Text("Roomy").tag(30.0)
                        if ![20.0, 24.0, 30.0].contains(s.sidebarRowHeight) { Text("Custom").tag(-1.0) }
                    }
                    .pickerStyle(.segmented)
                    NumberRow(title: "Sidebar row height", value: store.binding(\.sidebarRowHeight), range: 16...44, step: 1, fractionDigits: 0)
                }
                Section("Interface Font") {
                    Picker("Font", selection: store.binding(\.uiFontFamily)) {
                        Text("System (SF Pro)").tag("")
                        if !s.uiFontFamily.isEmpty, !families.contains(s.uiFontFamily) {
                            Text(s.uiFontFamily).tag(s.uiFontFamily)
                        }
                        Divider()
                        ForEach(families, id: \.self) { f in
                            Text(f).font(.custom(f, size: 13)).tag(f)
                        }
                    }
                    NumberRow(title: "Size", value: store.binding(\.uiFontSize), range: 9...24, step: 0.5, fractionDigits: 1)
                    Text("Used by the sidebar, tabs, command palette, status and find bar. The editor font is under Editor.")
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Section("Themes") {
                    themePicker("Light appearance", value: s.themeLight, names: names, keyPath: \.themeLight)
                    themePicker("Dark appearance", value: s.themeDark, names: names, keyPath: \.themeDark)
                    Button("Browse and install more themes…") { model.selectedTab = .themes }
                        .buttonStyle(.link)
                }
                Section("Preview") {
                    HStack(spacing: 16) {
                        ThemeSwatch(label: "Light", theme: model.themes.theme(named: s.themeLight))
                        ThemeSwatch(label: "Dark", theme: model.themes.theme(named: s.themeDark))
                    }
                    .padding(.vertical, 4)
                }
                if !loadErrors.isEmpty {
                    Section("Theme Errors") {
                        ForEach(loadErrors.keys.sorted(), id: \.self) { file in
                            ErrorText(message: "\(file): \(loadErrors[file] ?? "")")
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .task { if families.isEmpty { families = await FontLists.load().families } }
    }

    @ViewBuilder
    private func themePicker(_ title: String, value: String, names: [String],
                             keyPath: WritableKeyPath<FienSettings.Settings, String>) -> some View {
        let store = model.settings
        let onChange = model.onThemesChanged
        nonisolated(unsafe) let kp = keyPath
        Picker(title, selection: Binding(
            get: { store.settings[keyPath: kp] },
            set: { new in
                guard new != store.settings[keyPath: kp] else { return }
                store.update(kp, new)
                onChange()
            }
        )) {
            ForEach(names, id: \.self) { Text($0).tag($0) }
            if !names.contains(value) {
                Text("\(value) (missing)").tag(value)
            }
        }
    }

    static func describe(_ error: any Error) -> String {
        if let e = error as? ThemeError { return e.description }
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return "\(error)"
    }
}

/// A small preview: background with foreground text, accent, selection and a few token colors.
struct ThemeSwatch: View {
    let label: String
    let theme: Theme?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.ui(.caption)).foregroundStyle(.secondary)
            if let theme {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 0) {
                        token("func ", theme.style(forScope: "keyword")?.foreground ?? theme.accent)
                        token("greet", theme.style(forScope: "entity.name.function")?.foreground ?? theme.foreground)
                        token("(", theme.foreground)
                        token("\"hi\"", theme.style(forScope: "string")?.foreground ?? theme.foreground)
                        token(")", theme.foreground)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    HStack(spacing: 4) {
                        chip(theme.foreground)
                        chip(theme.accent)
                        chip(theme.selection)
                        chip(theme.caret)
                        Spacer()
                        Text(theme.name).font(.ui(.caption2)).foregroundStyle(Color(nsColor: theme.gutterForeground.nsColor))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: theme.background.nsColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            } else {
                Text("Theme not found")
                    .font(.ui(.callout)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func token(_ text: String, _ color: ThemeColor) -> Text {
        Text(text).foregroundColor(Color(nsColor: color.nsColor))
    }

    private func chip(_ color: ThemeColor) -> some View {
        Circle()
            .fill(Color(nsColor: color.nsColor))
            .frame(width: 12, height: 12)
            .overlay(Circle().strokeBorder(.white.opacity(0.25)))
    }
}
