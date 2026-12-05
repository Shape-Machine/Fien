import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FienSettings
import FienTheme

struct AppearancePane: View {
    let model: PreferencesModel

    @State private var importError: String?
    @State private var importedName: String?

    var body: some View {
        let store = model.settings
        let s = store.settings
        _ = model.themesRevision   // re-evaluate after imports
        let names = model.themes.availableThemeNames
        let loadErrors = model.themes.loadErrors
        return VStack(spacing: 0) {
            PaneHeader(title: "Appearance", subtitle: "Fien follows the system light/dark appearance.") {
                Button("Import Theme…", systemImage: "square.and.arrow.down") { importTheme() }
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
                }
                Section("Themes") {
                    themePicker("Light appearance", value: s.themeLight, names: names, keyPath: \.themeLight)
                    themePicker("Dark appearance", value: s.themeDark, names: names, keyPath: \.themeDark)
                    if let importedName {
                        Label("Imported “\(importedName)”.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                    }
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
                Section {
                    Text("Imported themes are copied to \(model.themes.userThemesDirectory.path). Supported formats: TextMate (.tmTheme), VS Code (.json / .jsonc).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
        }
        .alert("Could Not Import Theme", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) { importError = nil }
        } message: {
            Text(importError ?? "")
        }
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

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.title = "Import Theme"
        panel.prompt = "Import"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.json, .propertyList]
        for ext in ["tmTheme", "jsonc"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        var imported: [String] = []
        var errors: [String] = []
        for url in panel.urls {
            do {
                imported.append(try model.themes.importTheme(from: url))
            } catch {
                errors.append("\(url.lastPathComponent): \(Self.describe(error))")
            }
        }
        if !imported.isEmpty {
            importedName = imported.joined(separator: "”, “")
            model.themesRevision += 1
            model.onThemesChanged()
        }
        if !errors.isEmpty { importError = errors.joined(separator: "\n") }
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
            Text(label).font(.caption).foregroundStyle(.secondary)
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
                        Text(theme.name).font(.caption2).foregroundStyle(Color(nsColor: theme.gutterForeground.nsColor))
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: theme.background.nsColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
            } else {
                Text("Theme not found")
                    .font(.callout).foregroundStyle(.secondary)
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
