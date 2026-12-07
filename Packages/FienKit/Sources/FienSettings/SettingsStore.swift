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
    /// inserting the key before the final `}`). Updates `settings` once the file was written; if the
    /// write is refused (unreadable or non-UTF-8 file, IO error) `settings` is left unchanged and
    /// `loadError` says why.
    public func update<V>(_ keyPath: WritableKeyPath<Settings, V>, _ value: V) {
        var copy = settings
        copy[keyPath: keyPath] = value
        guard let key = Settings.jsonKey(for: keyPath), let json = copy.jsonValue(forKey: key) else {
            settings = copy   // not a persisted key path
            return
        }
        guard write(json, forKey: key) else { return }
        settings = copy
    }

    /// Writes a raw value for a top-level key (also usable for unknown or `"[lang]"` keys).
    /// If the write is refused, the specific `loadError` from the write is kept.
    public func setRawValue(_ value: JSONValue, forKey key: String) {
        guard write(value, forKey: key) else { return }
        reload()
    }

    /// Writes `data` atomically to the file `url` resolves to: a symlinked settings.json (e.g.
    /// into a dotfiles repo) stays a symlink and its target is updated, instead of the link being
    /// replaced by a regular file. The target's POSIX permissions are kept.
    nonisolated static func writeThroughSymlinks(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let fm = FileManager.default
        let perms = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions]
        try data.write(to: target, options: .atomic)
        if let perms { try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: target.path) }
    }

    /// Returns false (and sets `loadError`) if the file was not written.
    @discardableResult
    private func write(_ value: JSONValue, forKey key: String) -> Bool {
        do {
            // A missing file starts empty; a file that can't be read as UTF-8 is never replaced.
            let text: String
            if let data = FileManager.default.contents(atPath: fileURL.path) {
                guard let s = String(data: data, encoding: .utf8) else {
                    loadError = "Can’t update settings.json: it isn’t valid UTF-8, so it wasn’t changed. Re-save it as UTF-8."
                    return false
                }
                text = s
            } else if FileManager.default.fileExists(atPath: fileURL.path) {
                loadError = "Can’t update settings.json: the file can’t be read, so it wasn’t changed."
                return false
            } else {
                text = ""
            }
            let updated = try JSONCEditor.setTopLevelValue(value, forKey: key, in: text)
            if updated != text { try Self.writeThroughSymlinks(Data(updated.utf8), to: fileURL) }
            return true
        } catch let e as JSONCError {
            loadError = "Can’t update settings.json: \(e.message)."
            return false
        } catch {
            loadError = "Can’t update settings.json: \(error.localizedDescription)"
            return false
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
