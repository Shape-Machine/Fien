import Foundation

/// Built-in plus user-installed themes.
///
/// Thread-safe (`@unchecked Sendable`, internal state behind a lock) so it can be shared freely
/// between the main actor and background highlighters. User themes are loaded lazily and cached by
/// file path + modification date, so edits on disk are picked up on the next lookup.
public final class ThemeLibrary: @unchecked Sendable {
    public static let builtInDarkName = "GitHub Dark Default"
    public static let builtInLightName = "GitHub Light Default"
    /// Names of themes Fien used to ship, mapped to the built-in that replaced them (old settings keep working).
    static let legacyNames = ["Fien Dark": builtInDarkName, "Fien Light": builtInLightName]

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
    /// The last full scan of the themes folder. Lookups within `scanInterval` reuse it instead of
    /// listing the folder and decoding every package manifest again; `reload()` drops it.
    private var lastScan: (at: Date, themes: [Theme])?
    var scanInterval: TimeInterval = 2
    /// Number of folder scans so far (tests).
    private(set) var scanCount = 0

    public init(userThemesDirectory: URL = ThemeLibrary.defaultUserThemesDirectory) {
        self.userThemesDirectory = userThemesDirectory
    }

    /// Built-in names first, then user themes (loose files and installed packages) sorted by name.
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
        let name = Self.legacyNames[name] ?? name
        if name == Self.builtInDarkName { return Self.builtInDark }
        if name == Self.builtInLightName { return Self.builtInLight }
        return userThemes().first { $0.name == name }
    }

    /// Load errors for user theme files that failed to parse, keyed by file name.
    public var loadErrors: [String: String] {
        _ = userThemes()
        lock.lock(); defer { lock.unlock() }
        var result: [String: String] = [:]
        for (path, entry) in fileCache {
            guard let e = entry.error else { continue }
            // Package variants are keyed "<dir>/fien-package.json#<label>".
            if let hash = path.range(of: "#") {
                let dir = ((String(path[..<hash.lowerBound]) as NSString).deletingLastPathComponent as NSString).lastPathComponent
                result["\(dir): \(path[hash.upperBound...])"] = e
            } else {
                result[(path as NSString).lastPathComponent] = e
            }
        }
        return result
    }

    /// Validates a theme file, copies it into the user themes directory (replacing a file of the
    /// same name) and returns the theme's name.
    @discardableResult
    public func importTheme(from url: URL) throws -> String {
        if url.pathExtension.lowercased() == "vsix" {
            let pkg = try install(try ThemeExtension.open(vsix: url), source: "file")
            return pkg.variants.map(\.label).joined(separator: ", ")
        }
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
        lastScan = nil
        lock.unlock()
        return theme.name
    }

    // MARK: Packages

    /// The folder of an installed package.
    public func packageDirectory(_ id: String) -> URL {
        userThemesDirectory.appendingPathComponent(id, isDirectory: true)
    }

    /// Installed theme packages (one folder each, with a `fien-package.json`), sorted by name.
    public var installedPackages: [ThemePackageManifest] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: userThemesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return dirs.compactMap { Self.readManifest($0) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Themes installed as loose files (not from a package): file name → theme name.
    public var looseThemeFiles: [(file: String, name: String)] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: userThemesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return urls.filter { Self.themeExtensions.contains($0.pathExtension.lowercased()) }
            .compactMap { u in (try? Theme.load(contentsOf: u)).map { (u.lastPathComponent, $0.name) } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Copies an extension's theme files (and whatever they include) into its own folder,
    /// replacing an earlier install of the same package. Fails if no variant loads.
    @discardableResult
    public func install(_ ext: ThemeExtension, source: String) throws -> ThemePackageManifest {
        var files: [String: Data] = [:]
        var loaded: [ThemeVariant] = []
        var firstError: (any Error)?
        for v in ext.variants {
            var read: [String: Data] = [:]
            do {
                _ = try ext.load(v, record: { read[$0] = $1 })
                files.merge(read) { a, _ in a }
                loaded.append(v)
            } catch {
                firstError = firstError ?? error
            }
        }
        guard !loaded.isEmpty else { throw firstError ?? ThemeError.invalidFormat("no theme could be loaded") }
        let fm = FileManager.default
        let dir = packageDirectory(ext.id)
        let staging = userThemesDirectory.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for (path, data) in files {
            let dest = staging.appendingPathComponent(path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
        }
        let manifest = ThemePackageManifest(id: ext.id, displayName: ext.displayName, publisher: ext.publisher, version: ext.version,
                                            source: source, description: ext.description, variants: loaded, installed: Date())
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(manifest).write(to: staging.appendingPathComponent(Self.manifestName))
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        try fm.moveItem(at: staging, to: dir)
        reload()
        return manifest
    }

    /// Removes an installed package.
    public func uninstall(_ id: String) throws {
        let dir = packageDirectory(id)
        guard Self.readManifest(dir) != nil else { return }
        try FileManager.default.removeItem(at: dir)
        reload()
    }

    /// Removes a loose theme file imported earlier.
    public func removeLooseTheme(file: String) throws {
        let url = userThemesDirectory.appendingPathComponent(file)
        guard url.deletingLastPathComponent().standardizedFileURL == userThemesDirectory.standardizedFileURL else { return }
        try FileManager.default.removeItem(at: url)
        reload()
    }

    static let manifestName = "fien-package.json"
    static let themeExtensions: Set<String> = ["json", "jsonc", "tmtheme", "sublime-color-scheme"]

    static func readManifest(_ dir: URL) -> ThemePackageManifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(manifestName)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ThemePackageManifest.self, from: data)
    }

    /// Parses the user themes on a background thread, so the first lookup on the main thread
    /// (such as the Settings theme pickers) finds them cached instead of decoding every file.
    public func prewarm() {
        Task.detached(priority: .utility) { [self] in _ = userThemes() }
    }

    /// Drops cached user themes so the next lookup re-reads the directory.
    public func reload() {
        lock.lock(); fileCache.removeAll(); lastScan = nil; lock.unlock()
    }

    // MARK: Private

    private func userThemes() -> [Theme] {
        lock.lock()
        if let last = lastScan, Date().timeIntervalSince(last.at) < scanInterval {
            lock.unlock()
            return last.themes
        }
        lock.unlock()
        let themes = scanUserThemes()
        lock.lock(); lastScan = (Date(), themes); scanCount += 1; lock.unlock()
        return themes
    }

    private func scanUserThemes() -> [Theme] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: userThemesDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        let candidates = urls
            .filter { Self.themeExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let packages = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { $0.appendingPathComponent(Self.manifestName) }
            .filter { fm.fileExists(atPath: $0.path) }
            .sorted { $0.path < $1.path }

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
        for manifestURL in packages {
            let modified = (try? manifestURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let dir = manifestURL.deletingLastPathComponent()
            guard let manifest = Self.readManifest(dir) else { continue }
            let ext = try? ThemeExtension.open(directoryWithoutManifest: dir, manifest: manifest)
            for v in manifest.variants {
                let key = manifestURL.path + "#" + v.label
                live.insert(key)
                if let cached = fileCache[key], cached.modified == modified {
                    if let t = cached.theme { themes.append(t) }
                    continue
                }
                do {
                    guard let ext else { throw ThemeError.invalidFormat("unreadable package") }
                    let t = try ext.theme(v)
                    fileCache[key] = CachedFile(modified: modified, theme: t, error: nil)
                    themes.append(t)
                } catch {
                    fileCache[key] = CachedFile(modified: modified, theme: nil, error: String(describing: error))
                }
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
