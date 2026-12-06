import SwiftUI
import FienSettings
import FienTheme
import FienLSP

/// Main-actor state for the language server list (a class so `@Sendable` progress callbacks can
/// hop back to it safely).
@MainActor @Observable
final class LanguageServersState {
    var entries: [ServerStatusEntry] = []
    var loaded = false
    /// Live progress lines from an install started in this window.
    var progress: [String: String] = [:]
    /// Last install/uninstall error per server id.
    var errors: [String: String] = [:]
    var busy: Set<String> = []

    let servers: ServerManager

    init(servers: ServerManager) { self.servers = servers }

    func refresh() async {
        let list = await servers.allStatuses()
        entries = list
        loaded = true
    }

    /// Refreshes now and on each status update until the calling task is cancelled.
    func observe() async {
        let stream = await servers.statusUpdates()
        await refresh()
        for await _ in stream {
            if Task.isCancelled { break }
            await refresh()
        }
    }

    func install(_ id: String) {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        errors[id] = nil
        progress[id] = "Starting…"
        let servers = self.servers
        let onProgress: @Sendable (String) -> Void = { [weak self] line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            Task { @MainActor in
                guard let self, self.busy.contains(id) else { return }
                self.progress[id] = trimmed
            }
        }
        Task { [weak self] in
            do {
                try await servers.install(id: id, onProgress: onProgress)
            } catch {
                self?.errors[id] = Self.describe(error)
            }
            self?.busy.remove(id)
            self?.progress[id] = nil
            await self?.refresh()
        }
    }

    func uninstall(_ id: String) {
        guard !busy.contains(id) else { return }
        busy.insert(id)
        errors[id] = nil
        let servers = self.servers
        Task { [weak self] in
            do {
                try await servers.uninstall(id: id)
            } catch {
                self?.errors[id] = Self.describe(error)
            }
            self?.busy.remove(id)
            await self?.refresh()
        }
    }

    nonisolated static func describe(_ error: any Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return error.localizedDescription
    }
}

struct LanguageServersPane: View {
    let model: PreferencesModel
    @State private var state: LanguageServersState

    init(model: PreferencesModel) {
        self.model = model
        _state = State(initialValue: LanguageServersState(servers: model.servers))
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "Language Servers", subtitle: "Install or point Fien at language servers.") {
                Button("Restart Language Servers", systemImage: "arrow.clockwise") { model.onRestartServers() }
                    .buttonStyle(.glassProminent)
            }
            Form {
                if !state.loaded {
                    HStack { Spacer(); ProgressView().controlSize(.small); Spacer() }
                } else if state.entries.isEmpty {
                    Text("No language servers are registered.").foregroundStyle(.secondary)
                }
                ForEach(state.entries) { entry in
                    Section {
                        ServerRow(entry: entry, model: model, state: state, onPathsChanged: pushCustomPaths)
                    }
                }
                Section {
                    Text("A custom path overrides discovery for that server. Disabled servers are not started. Restart language servers to apply changes to running servers.")
                        .font(.ui(.caption))
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .task { await state.observe() }
    }

    /// Mirrors the workspace's override handling so status rows update right away.
    private func pushCustomPaths() {
        var paths: [String: String] = [:]
        for (id, o) in model.settings.settings.lsp {
            if let p = o.path, !p.isEmpty { paths[id] = (p as NSString).expandingTildeInPath }
        }
        let servers = model.servers
        Task { await servers.setCustomPaths(paths) }
    }
}

struct ServerRow: View {
    let entry: ServerStatusEntry
    let model: PreferencesModel
    let state: LanguageServersState
    let onPathsChanged: () -> Void

    var body: some View {
        let def = entry.definition
        let id = def.id
        let store = model.settings
        let override = store.settings.lsp[id]
        let busy = state.busy.contains(id)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(def.name).font(.ui(.headline))
                    Text(languagesText(def)).font(.ui(.caption)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("Enabled", isOn: Binding(
                    get: { store.settings.lsp[id]?.enabled ?? true },
                    set: { new in
                        var lsp = store.settings.lsp
                        var o = lsp[id] ?? LSPServerOverride()
                        o.enabled = new ? nil : false
                        lsp[id] = Self.isEmpty(o) ? nil : o
                        store.update(\.lsp, lsp)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            statusView(busy: busy)

            if let error = state.errors[id] {
                ErrorText(message: error)
            }

            HStack(spacing: 8) {
                CommitTextField(title: "Custom path", value: override?.path ?? "", prompt: "Custom executable path (optional)") { text in
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    var lsp = store.settings.lsp
                    var o = lsp[id] ?? LSPServerOverride()
                    o.path = trimmed.isEmpty ? nil : trimmed
                    lsp[id] = Self.isEmpty(o) ? nil : o
                    store.update(\.lsp, lsp)
                    onPathsChanged()
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)

                if canInstall {
                    Button(entry.status.isInstalled ? "Reinstall" : "Install") { state.install(id) }
                        .disabled(busy)
                }
                if case .installed(_, .fien) = entry.status {
                    Button("Uninstall", role: .destructive) { state.uninstall(id) }
                        .disabled(busy)
                }
            }
            if let homepage = def.homepage {
                Link(homepage.absoluteString, destination: homepage).font(.ui(.caption))
            }
        }
        .padding(.vertical, 2)
    }

    /// Install is offered for everything not found elsewhere; manual-install servers report their
    /// hint as an error. Already-installed servers can only be re-installed if Fien installs them.
    private var canInstall: Bool {
        switch entry.status {
        case .installed(_, let source): source == .fien && entry.definition.isInstallable
        case .installing: false
        case .notInstalled, .failed: true
        }
    }

    @ViewBuilder
    private func statusView(busy: Bool) -> some View {
        let id = entry.definition.id
        if busy, let line = state.progress[id] {
            progressRow(line)
        } else {
            switch entry.status {
            case .notInstalled:
                Label("Not installed", systemImage: "circle.dashed")
                    .font(.ui(.callout)).foregroundStyle(.secondary)
            case .installed(let path, let source):
                Label {
                    Text("Installed at \(path.path) (\(Self.sourceName(source)))")
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.ui(.callout))
            case .installing(let p):
                progressRow(p)
            case .failed(let message):
                if state.errors[id] == nil { ErrorText(message: message) }
            }
        }
    }

    private func progressRow(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Installing… \(text)")
                .font(.ui(.callout))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func languagesText(_ def: ServerDefinition) -> String {
        var s = def.languages.joined(separator: ", ")
        if !def.fallbackLanguages.isEmpty {
            s += (s.isEmpty ? "" : "; ") + "also: " + def.fallbackLanguages.joined(separator: ", ")
        }
        return s
    }

    static func sourceName(_ source: ServerSource) -> String {
        switch source {
        case .custom: "custom path"
        case .fien: "installed by Fien"
        case .path: "PATH"
        case .system: "system"
        }
    }

    static func isEmpty(_ o: LSPServerOverride) -> Bool {
        o.path == nil && o.args == nil && o.enabled == nil
    }
}
