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

    /// `~/Library/Application Support/Fien/Themes`. Debug builds honour `FIEN_SUPPORT_DIR` the same
    /// way `FienPaths.supportDirectory` does (settings, keymap and session), so a test folder is
    /// fully separate from the real one.
    public static var defaultUserThemesDirectory: URL {
        userThemesDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func userThemesDirectory(environment: [String: String]) -> URL {
        #if DEBUG
        if let dir = environment["FIEN_SUPPORT_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("Themes", isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Fien", isDirectory: true)
            .appendingPathComponent("Themes", isDirectory: true)
    }

    public let userThemesDirectory: URL

    private struct CachedFile {
        let modified: Date
        let theme: Theme?   // nil = failed to load
        let error: String?
    }

    /// Where a user theme comes from. Two themes may carry the same name; the origin tells them apart.
    enum Origin: Hashable {
        /// A loose theme file in the Themes folder (file name).
        case file(String)
        /// A variant of an installed package.
        case package(id: String, publisher: String, label: String)
    }

    /// One user theme from a folder scan, under its unique (possibly disambiguated) name.
    struct Entry {
        let theme: Theme
        let origin: Origin
    }

    private let lock = NSLock()
    /// Parsed themes keyed by file path (or `<manifest>#<label>`) and checked against the file's
    /// modification date, so a rescan only re-parses what changed on disk.
    private var fileCache: [String: CachedFile] = [:]
    /// Themes renamed to disambiguate a duplicate name, reused while the source theme is unchanged
    /// (so a rescan hands back the same instance).
    private var renamedCache: [String: (source: Theme, theme: Theme)] = [:]
    /// The last full scan of the themes folder. Lookups within `scanInterval` reuse it instead of
    /// listing the folder and decoding every package manifest again; `reload()` drops it.
    private var lastScan: (at: Date, entries: [Entry])?
    var scanInterval: TimeInterval = 2
    /// Number of folder scans so far (tests).
    private(set) var scanCount = 0

    public init(userThemesDirectory: URL = ThemeLibrary.defaultUserThemesDirectory) {
        self.userThemesDirectory = userThemesDirectory
    }

    /// Built-in names first, then user themes (loose files and installed packages) sorted by name.
    /// Every user theme is listed: one whose name is already taken (by a built-in or a theme found
    /// earlier) gets a qualified name such as “Dracula (publisher)” or “Dracula (file.json)”.
    public var availableThemeNames: [String] {
        let user = userThemes().map(\.theme.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return [Self.builtInDarkName, Self.builtInLightName] + user
    }

    /// Looks up a theme by name (built-in, then user). Returns nil when not found.
    public func theme(named name: String) -> Theme? {
        let name = Self.legacyNames[name] ?? name
        if name == Self.builtInDarkName { return Self.builtInDark }
        if name == Self.builtInLightName { return Self.builtInLight }
        return userThemes().first { $0.theme.name == name }?.theme
    }

    /// The themes of an installed package, in variant order, under their unique names.
    public func themes(inPackage id: String) -> [Theme] {
        userThemes().compactMap { e in
            if case .package(id, _, _) = e.origin { return e.theme }
            return nil
        }
    }

    /// The names (as listed in `availableThemeNames`) of an installed package's themes.
    public func themeNames(inPackage id: String) -> [String] {
        themes(inPackage: id).map(\.name)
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
    ///
    /// A VS Code theme that `include`s other files (or keeps `tokenColors` in a separate file) is
    /// stored with those files merged in, since they are not copied along; an include that cannot
    /// be read fails the import. The stored copy is loaded again before it replaces anything, so
    /// an import never reports success for a theme that then fails to load.
    @discardableResult
    public func importTheme(from url: URL) throws -> String {
        if url.pathExtension.lowercased() == "vsix" {
            let pkg = try install(try ThemeExtension.open(vsix: url), source: "file")
            return themeNames(inPackage: pkg.id).joined(separator: ", ")
        }
        var data = try Data(contentsOf: url)
        let theme: Theme
        switch url.pathExtension.lowercased() {
        case "json", "jsonc":
            let dir = url.deletingLastPathComponent()
            var includedFiles = false
            let root = try Theme.vscodeRoot(data, include: { path in
                includedFiles = true
                do {
                    return try Data(contentsOf: dir.appendingPathComponent(ThemePath.join("", path)))
                } catch {
                    throw ThemeError.invalidFormat("\(url.lastPathComponent) includes “\(path)”, which can't be read")
                }
            }, depth: 0)
            theme = try Theme.theme(fromVSCode: root, fallbackName: url.deletingPathExtension().lastPathComponent)
            if includedFiles {
                data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            }
        default:
            theme = try Theme.load(contentsOf: url)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: userThemesDirectory, withIntermediateDirectories: true)
        let destination = userThemesDirectory.appendingPathComponent(url.lastPathComponent)
        if destination.standardizedFileURL != url.standardizedFileURL {
            // Hidden while staged, so a concurrent scan skips it.
            let staged = userThemesDirectory.appendingPathComponent(".import-\(UUID().uuidString)-\(url.lastPathComponent)")
            try data.write(to: staged)
            do {
                _ = try Theme.load(contentsOf: staged)
                guard rename(staged.path, destination.path) == 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
                }
            } catch {
                try? fm.removeItem(at: staged)
                throw error
            }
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

    /// The package folder for `id`, only when it is a direct child of the Themes folder.
    func safePackageDirectory(_ id: String) throws -> URL {
        let dir = packageDirectory(id)
        guard !id.isEmpty, !id.contains("/"), id != ".", id != "..",
              dir.standardizedFileURL.deletingLastPathComponent().path == userThemesDirectory.standardizedFileURL.path else {
            throw ThemeError.invalidFormat("“\(id)” isn't a valid package id")
        }
        return dir
    }

    /// Installed theme packages (one folder each, with a `fien-package.json`), sorted by name.
    public var installedPackages: [ThemePackageManifest] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: userThemesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return dirs.compactMap { Self.readManifest($0) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Themes installed as loose files (not from a package): file name → theme name (as listed in
    /// `availableThemeNames`). Served from the parse cache: only changed files are parsed again.
    public var looseThemeFiles: [(file: String, name: String)] {
        userThemes().compactMap { e -> (file: String, name: String)? in
            if case .file(let f) = e.origin { return (f, e.theme.name) }
            return nil
        }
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
        let dir = try safePackageDirectory(ext.id)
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
        try Self.swapIn(staging, at: dir)
        lock.lock()
        let prefix = dir.path + "/"
        for key in fileCache.keys where key.hasPrefix(prefix) { fileCache[key] = nil }
        lock.unlock()
        reload()
        return manifest
    }

    /// Puts the fully written `staging` folder at `dir`. An existing `dir` is swapped out in one
    /// step (the old copy ends up at `staging`, for the caller to delete), so a failed or
    /// interrupted reinstall never leaves the package missing.
    static func swapIn(_ staging: URL, at dir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            try fm.moveItem(at: staging, to: dir)
            return
        }
        if renamex_np(staging.path, dir.path, UInt32(RENAME_SWAP)) == 0 { return }
        // No atomic swap on this volume: move the old copy aside, then the new one in.
        let aside = dir.deletingLastPathComponent().appendingPathComponent(".old-\(UUID().uuidString)", isDirectory: true)
        try fm.moveItem(at: dir, to: aside)
        do {
            try fm.moveItem(at: staging, to: dir)
        } catch {
            try? fm.moveItem(at: aside, to: dir)
            throw error
        }
        try? fm.removeItem(at: staging)
        try? fm.moveItem(at: aside, to: staging)
    }

    /// Removes an installed package.
    public func uninstall(_ id: String) throws {
        let dir = try safePackageDirectory(id)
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

    /// Makes the next lookup re-read the directory. Parsed themes stay cached by path and
    /// modification date, so only files that changed are parsed again.
    public func reload() {
        lock.lock(); lastScan = nil; lock.unlock()
    }

    // MARK: Private

    private func userThemes() -> [Entry] {
        lock.lock()
        if let last = lastScan, Date().timeIntervalSince(last.at) < scanInterval {
            lock.unlock()
            return last.entries
        }
        lock.unlock()
        let entries = scanUserThemes()
        lock.lock(); lastScan = (Date(), entries); scanCount += 1; lock.unlock()
        return entries
    }

    private func scanUserThemes() -> [Entry] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: userThemesDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        func modDate(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let candidates = urls
            .filter { Self.themeExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        // Packages in install order (then id), so the earliest install keeps an unqualified name.
        let packages = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .compactMap { dir in Self.readManifest(dir).map { (dir: dir, manifest: $0) } }
            .sorted { ($0.manifest.installed, $0.manifest.id) < ($1.manifest.installed, $1.manifest.id) }

        lock.lock(); defer { lock.unlock() }
        var found: [(key: String, theme: Theme, origin: Origin)] = []
        var live = Set<String>()
        for url in candidates {
            let path = url.path
            live.insert(path)
            let modified = modDate(url)
            if let cached = fileCache[path], cached.modified == modified {
                if let t = cached.theme { found.append((path, t, .file(url.lastPathComponent))) }
                continue
            }
            do {
                let t = try Theme.load(contentsOf: url)
                fileCache[path] = CachedFile(modified: modified, theme: t, error: nil)
                found.append((path, t, .file(url.lastPathComponent)))
            } catch {
                fileCache[path] = CachedFile(modified: modified, theme: nil, error: String(describing: error))
            }
        }
        for (dir, manifest) in packages {
            let manifestURL = dir.appendingPathComponent(Self.manifestName)
            let manifestModified = modDate(manifestURL)
            var ext: ThemeExtension?
            for v in manifest.variants {
                let key = manifestURL.path + "#" + v.label
                live.insert(key)
                let origin = Origin.package(id: manifest.id, publisher: manifest.publisher, label: v.label)
                let modified = max(manifestModified, modDate(dir.appendingPathComponent(v.path)))
                if let cached = fileCache[key], cached.modified == modified {
                    if let t = cached.theme { found.append((key, t, origin)) }
                    continue
                }
                do {
                    if ext == nil { ext = try ThemeExtension.open(directoryWithoutManifest: dir, manifest: manifest) }
                    let t = try ext!.theme(v)
                    fileCache[key] = CachedFile(modified: modified, theme: t, error: nil)
                    found.append((key, t, origin))
                } catch {
                    fileCache[key] = CachedFile(modified: modified, theme: nil, error: String(describing: error))
                }
            }
        }
        for key in fileCache.keys where !live.contains(key) { fileCache[key] = nil }

        // Unique names: a name already taken gets the publisher (or file name) appended.
        var taken: Set<String> = [Self.builtInDarkName, Self.builtInLightName]
        taken.formUnion(Self.legacyNames.keys)
        var entries: [Entry] = []
        var usedRenames = Set<String>()
        for (key, t, origin) in found {
            let base = t.name
            var name = base
            if taken.contains(name) {
                let qualifier: String
                var alternate: String?
                switch origin {
                case .file(let f): qualifier = f
                case .package(let id, let publisher, _): qualifier = publisher; alternate = id
                }
                name = "\(base) (\(qualifier))"
                if taken.contains(name), let alternate { name = "\(base) (\(alternate))" }
                var n = 2
                while taken.contains(name) { name = "\(base) (\(alternate ?? qualifier) \(n))"; n += 1 }
            }
            taken.insert(name)
            guard name != base else { entries.append(Entry(theme: t, origin: origin)); continue }
            let renameKey = key + "\u{0}" + name
            usedRenames.insert(renameKey)
            if let hit = renamedCache[renameKey], hit.source.isSameInstance(as: t) {
                entries.append(Entry(theme: hit.theme, origin: origin))
            } else {
                let r = t.renamed(name)
                renamedCache[renameKey] = (t, r)
                entries.append(Entry(theme: r, origin: origin))
            }
        }
        for key in renamedCache.keys where !usedRenames.contains(key) { renamedCache[key] = nil }
        return entries
    }

    private static func loadBuiltIn(_ json: String, name: String) -> Theme {
        do {
            return try Theme.load(vscodeJSON: Data(json.utf8), fallbackName: name)
        } catch {
            preconditionFailure("Built-in theme \(name) failed to load: \(error)")
        }
    }
}
