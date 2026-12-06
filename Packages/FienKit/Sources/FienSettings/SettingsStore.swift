import Foundation
import Observation

public enum FienPaths {
    /// `~/Library/Application Support/Fien`
    public static var supportDirectory: URL {
        #if DEBUG
        // Debug builds only: run against a separate folder (settings, keymap, session, themes).
        if let dir = ProcessInfo.processInfo.environment["FIEN_SUPPORT_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fien", isDirectory: true)
    }
    public static var settingsFile: URL { supportDirectory.appendingPathComponent("settings.json") }
    public static var keymapFile: URL { supportDirectory.appendingPathComponent("keymap.json") }
}

/// Owns the user settings file: loads it, watches it for external edits, and writes GUI changes
/// back with minimal text edits (comments and formatting are preserved).
@MainActor @Observable
public final class SettingsStore {
    public private(set) var settings: Settings
    /// Last parse/IO error (shown in the UI). The last good settings stay active meanwhile.
    public var loadError: String?
    public let fileURL: URL

    @ObservationIgnored private let watcher: FileWatcher

    public init(fileURL: URL = FienPaths.settingsFile) {
        self.fileURL = fileURL
        self.settings = Settings()
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            try? Data(Settings.userFileTemplate.utf8).write(to: fileURL, options: .atomic)
        }
        let box = WeakBox()
        watcher = FileWatcher(url: fileURL) { box.fire() }
        box.action = { [weak self] in self?.reload() }
        reload()
    }

    deinit { watcher.stop() }

    /// Effective settings for a language id (built-in language defaults + `"[id]"` overrides).
    public func settings(forLanguage id: String) -> Settings {
        settings.resolved(forLanguage: id)
    }

    /// Re-reads the file. On error keeps the previous settings and sets `loadError`.
    public func reload() {
        do {
            let data = try Data(contentsOf: fileURL)
            let new = try Settings.parse(data)
            if new != settings { settings = new }
            if loadError != nil { loadError = nil }
        } catch let e as JSONCError {
            loadError = "settings.json: \(e.message)"
        } catch {
            loadError = "settings.json: \(error.localizedDescription)"
        }
    }

    /// Sets a value and writes it to the file, replacing only that top-level key's value text (or
    /// inserting the key before the final `}`). Updates `settings` immediately.
    public func update<V>(_ keyPath: WritableKeyPath<Settings, V>, _ value: V) {
        var copy = settings
        copy[keyPath: keyPath] = value
        guard let key = Settings.jsonKey(for: keyPath), let json = copy.jsonValue(forKey: key) else {
            settings = copy   // not a persisted key path
            return
        }
        settings = copy
        write(json, forKey: key)
    }

    /// Writes a raw value for a top-level key (also usable for unknown or `"[lang]"` keys).
    public func setRawValue(_ value: JSONValue, forKey key: String) {
        write(value, forKey: key)
        reload()
    }

    private func write(_ value: JSONValue, forKey key: String) {
        do {
            let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
            let updated = try JSONCEditor.setTopLevelValue(value, forKey: key, in: text)
            if updated != text { try Data(updated.utf8).write(to: fileURL, options: .atomic) }
        } catch let e as JSONCError {
            loadError = "settings.json: \(e.message)"
        } catch {
            loadError = "settings.json: \(error.localizedDescription)"
        }
    }
}

/// Bridges a Sendable file-watcher callback to a main-actor action.
final class WeakBox: @unchecked Sendable {
    nonisolated(unsafe) var action: (@MainActor () -> Void)?
    init() {}
    func fire() {
        Task { @MainActor in self.action?() }
    }
}
