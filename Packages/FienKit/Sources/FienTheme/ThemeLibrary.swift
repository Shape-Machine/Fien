import Foundation

/// Built-in plus user-installed themes.
///
/// Thread-safe (`@unchecked Sendable`, internal state behind a lock) so it can be shared freely
/// between the main actor and background highlighters. User themes are loaded lazily and cached by
/// file path + modification date, so edits on disk are picked up on the next lookup.
public final class ThemeLibrary: @unchecked Sendable {
    public static let builtInDarkName = "Fien Dark"
    public static let builtInLightName = "Fien Light"

    public static let builtInDark: Theme = loadBuiltIn(BuiltInThemeSource.dark, name: builtInDarkName)
    public static let builtInLight: Theme = loadBuiltIn(BuiltInThemeSource.light, name: builtInLightName)
    public static var builtInThemes: [Theme] { [builtInDark, builtInLight] }

    public static var defaultUserThemesDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fien", isDirectory: true)
            .appendingPathComponent("Themes", isDirectory: true)
    }

    public let userThemesDirectory: URL

    private struct CachedFile {
        let modified: Date
        let theme: Theme?   // nil = failed to load
        let error: String?
    }

    private let lock = NSLock()
    private var fileCache: [String: CachedFile] = [:]

    public init(userThemesDirectory: URL = ThemeLibrary.defaultUserThemesDirectory) {
        self.userThemesDirectory = userThemesDirectory
    }

    /// Built-in names first, then user themes (`*.json`, `*.jsonc`, `*.tmTheme`) sorted by name.
    /// User themes whose name collides with a built-in or an earlier user theme are skipped.
    public var availableThemeNames: [String] {
        var names = [Self.builtInDarkName, Self.builtInLightName]
        var seen = Set(names)
        for theme in userThemes().sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        where !seen.contains(theme.name) {
            seen.insert(theme.name)
            names.append(theme.name)
        }
        return names
    }

    /// Looks up a theme by name (built-in, then user). Returns nil when not found.
    public func theme(named name: String) -> Theme? {
        if name == Self.builtInDarkName { return Self.builtInDark }
        if name == Self.builtInLightName { return Self.builtInLight }
        return userThemes().first { $0.name == name }
    }

    /// Load errors for user theme files that failed to parse, keyed by file name.
    public var loadErrors: [String: String] {
        _ = userThemes()
        lock.lock(); defer { lock.unlock() }
        var result: [String: String] = [:]
        for (path, entry) in fileCache { if let e = entry.error { result[(path as NSString).lastPathComponent] = e } }
        return result
    }

    /// Validates a theme file, copies it into the user themes directory (replacing a file of the
    /// same name) and returns the theme's name.
    @discardableResult
    public func importTheme(from url: URL) throws -> String {
        let theme = try Theme.load(contentsOf: url)
        let fm = FileManager.default
        try fm.createDirectory(at: userThemesDirectory, withIntermediateDirectories: true)
        let destination = userThemesDirectory.appendingPathComponent(url.lastPathComponent)
        if destination.standardizedFileURL != url.standardizedFileURL {
            let data = try Data(contentsOf: url)
            try data.write(to: destination, options: .atomic)
        }
        lock.lock()
        fileCache[destination.path] = nil
        lock.unlock()
        return theme.name
    }

    /// Drops cached user themes so the next lookup re-reads the directory.
    public func reload() {
        lock.lock(); fileCache.removeAll(); lock.unlock()
    }

    // MARK: Private

    private func userThemes() -> [Theme] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: userThemesDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        let candidates = urls
            .filter { ["json", "jsonc", "tmtheme"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        lock.lock(); defer { lock.unlock() }
        var themes: [Theme] = []
        var live = Set<String>()
        for url in candidates {
            let path = url.path
            live.insert(path)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let cached = fileCache[path], cached.modified == modified {
                if let t = cached.theme { themes.append(t) }
                continue
            }
            do {
                let t = try Theme.load(contentsOf: url)
                fileCache[path] = CachedFile(modified: modified, theme: t, error: nil)
                themes.append(t)
            } catch {
                fileCache[path] = CachedFile(modified: modified, theme: nil, error: String(describing: error))
            }
        }
        for key in fileCache.keys where !live.contains(key) { fileCache[key] = nil }
        return themes
    }

    private static func loadBuiltIn(_ json: String, name: String) -> Theme {
        do {
            return try Theme.load(vscodeJSON: Data(json.utf8), fallbackName: name)
        } catch {
            preconditionFailure("Built-in theme \(name) failed to load: \(error)")
        }
    }
}
