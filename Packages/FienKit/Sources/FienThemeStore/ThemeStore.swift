import Foundation
import Observation
import FienTheme

/// Browse, preview, install and update themes from Open VSX, plus the installed list.
///
/// Network use: only while browsing (search pages, each result's package.json, and the `.vsix` of
/// cards on screen) and when checking for updates. Downloads are kept in the Caches folder.
@MainActor @Observable
public final class ThemeStore {
    public enum KindFilter: String, CaseIterable, Sendable {
        case all, dark, light
        public var title: String { rawValue.capitalized }
    }

    public let library: ThemeLibrary
    let client: OpenVSXClient
    let cacheDirectory: URL

    // Browse
    public var query = ""
    public var sort: CatalogSort = .popular
    public var kind: KindFilter = .all
    public private(set) var entries: [CatalogEntry] = []
    public private(set) var isSearching = false
    public private(set) var canLoadMore = false
    public private(set) var searchError: String?
    private var nextOffset = 0
    private var total = 0
    private var searchGeneration = 0
    /// The running page load (tests await it).
    private(set) var loadTask: Task<Void, Never>?
    /// Most pages one `loadMore()` fetches while they add nothing visible (all filtered out).
    var maxEmptyPages = 5
    var pageSize = 24

    // Previews: themes loaded from downloaded packages (not installed), by entry id.
    public private(set) var previews: [String: [Theme]] = [:]
    public private(set) var previewErrors: [String: String] = [:]
    /// When each preview last failed; a failure is retried once `previewRetryInterval` has passed.
    private var previewFailedAt: [String: Date] = [:]
    var previewRetryInterval: TimeInterval = 30
    private var previewTasks: [String: Task<[Theme], any Error>] = [:]
    private let downloads = Limiter(4)

    // Installed
    public private(set) var installed: [ThemePackageManifest] = []
    public private(set) var looseFiles: [(file: String, name: String)] = []
    public private(set) var latestVersions: [String: String] = [:]
    public private(set) var busy: Set<String> = []
    /// Bumped whenever the set of installed themes changes.
    public private(set) var revision = 0

    public init(library: ThemeLibrary, client: OpenVSXClient = OpenVSXClient(),
                cacheDirectory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Fien/ThemeStore", isDirectory: true)) {
        self.library = library
        self.client = client
        self.cacheDirectory = cacheDirectory
        refreshInstalled()
    }

    /// Entries that pass the Dark/Light filter.
    public var visibleEntries: [CatalogEntry] {
        switch kind {
        case .all: entries
        case .dark: entries.filter(\.hasDark)
        case .light: entries.filter(\.hasLight)
        }
    }

    public func isInstalled(_ id: String) -> Bool { installed.contains { $0.id == id } }

    public func hasUpdate(_ m: ThemePackageManifest) -> Bool {
        guard let v = latestVersions[m.id] else { return false }
        return v.compare(m.version, options: .numeric) == .orderedDescending
    }

    // MARK: Search

    /// Starts a new search (first page). Earlier, slower searches are discarded.
    public func search() {
        searchGeneration += 1
        entries = []
        nextOffset = 0
        total = 0
        canLoadMore = false
        searchError = nil
        loadMore()
    }

    /// Loads the next page. Results without color themes (icon themes, miscategorized extensions) are dropped.
    /// When a page adds nothing visible (every result dropped or filtered out by the Dark/Light
    /// filter), the following pages are fetched too, up to `maxEmptyPages`, so infinite scroll
    /// does not stall with nothing new on screen.
    public func loadMore() {
        guard !isSearching || nextOffset == 0 else { return }
        let gen = searchGeneration
        let q = query, s = (query.isEmpty && sort == .relevance) ? .popular : sort
        isSearching = true
        loadTask = Task {
            defer { if gen == self.searchGeneration { self.isSearching = false } }
            var pages = 0
            repeat {
                let visibleBefore = visibleEntries.count
                let offset = nextOffset
                do {
                    let page = try await client.search(query: q, sort: s, offset: offset, size: pageSize)
                    guard gen == searchGeneration else { return }
                    let client = self.client
                    let withVariants = await withTaskGroup(of: (Int, [ThemeVariant]).self) { group in
                        for (i, e) in page.entries.enumerated() {
                            group.addTask { (i, (try? await client.variants(for: e)) ?? []) }
                        }
                        var out = page.entries
                        for await (i, v) in group { out[i].variants = v }
                        return out
                    }
                    guard gen == searchGeneration else { return }
                    let known = Set(entries.map(\.id))
                    entries += withVariants.filter { !$0.variants.isEmpty && !known.contains($0.id) }
                    nextOffset = offset + page.entries.count
                    total = page.total
                    canLoadMore = nextOffset < total && !page.entries.isEmpty
                } catch {
                    guard gen == searchGeneration else { return }
                    searchError = Self.isOffline(error) ? Self.describe(error) : "Can’t search Open VSX: \(Self.describe(error))."
                    return
                }
                pages += 1
                if visibleEntries.count > visibleBefore { return }
            } while canLoadMore && pages < maxEmptyPages && !Task.isCancelled
        }
    }

    /// A one-off search for the command palette (does not touch the Browse page's results).
    public func quickSearch(_ query: String, limit: Int = 20) async -> [CatalogEntry] {
        let client = self.client
        guard var page = try? await client.search(query: query, sort: .relevance, offset: 0, size: limit) else { return [] }
        // Relevance alone ranks forks and remixes above the original: prefer the popular ones.
        page.entries.sort { $0.downloads > $1.downloads }
        return await withTaskGroup(of: (Int, [ThemeVariant]).self) { group in
            for (i, e) in page.entries.enumerated() { group.addTask { (i, (try? await client.variants(for: e)) ?? []) } }
            var out = page.entries
            for await (i, v) in group { out[i].variants = v }
            return out.filter { !$0.variants.isEmpty }
        }
    }

    // MARK: Previews

    /// The themes of a catalog entry: installed ones if it is installed, otherwise downloaded on demand.
    public func themes(for e: CatalogEntry) -> [Theme]? {
        if installed.contains(where: { $0.id == e.id }) {
            let t = library.themes(inPackage: e.id)
            if !t.isEmpty { return t }
        }
        return previews[e.id]
    }

    /// Downloads (or reuses) an entry's package and loads its themes for previewing.
    ///
    /// A failure is not permanent: it is reported through `previewErrors`, and the next call after
    /// `previewRetryInterval` tries again (with a fresh download, as a bad cached file is deleted).
    @discardableResult
    public func loadPreview(_ e: CatalogEntry) async -> [Theme]? {
        if let t = themes(for: e) { return t }
        if previewTasks[e.id] == nil, let failed = previewFailedAt[e.id] {
            if Date().timeIntervalSince(failed) < previewRetryInterval { return nil }
            previewFailedAt[e.id] = nil
            previewErrors[e.id] = nil
        }
        let task = previewTasks[e.id] ?? Task { [client, cacheDirectory, downloads] in
            let file = try Self.cacheFile(for: e, in: cacheDirectory)
            if !FileManager.default.fileExists(atPath: file.path) {
                await downloads.acquire()
                defer { Task { await downloads.release() } }
                try await client.download(e.downloadURL, to: file, sha256URL: e.sha256URL)
            }
            return try await Task.detached(priority: .userInitiated) {
                let ext: ThemeExtension
                do { ext = try ThemeExtension.open(vsix: file) } catch {
                    // A corrupt cached package: drop it so the next attempt downloads it again.
                    try? FileManager.default.removeItem(at: file)
                    throw error
                }
                let themes = ext.variants.compactMap { try? ext.theme($0) }
                if themes.isEmpty { throw StoreError.notAThemePackage }
                return themes
            }.value
        }
        previewTasks[e.id] = task
        do {
            let t = try await task.value
            previews[e.id] = t
            previewTasks[e.id] = nil
            return t
        } catch {
            previewErrors[e.id] = Self.isOffline(error) ? Self.describe(error) : "Can’t load the preview: \(Self.describe(error))."
            previewFailedAt[e.id] = Date()
            previewTasks[e.id] = nil
            return nil
        }
    }

    // MARK: Install

    /// Installs an entry (reusing the preview download) and returns the installed package.
    @discardableResult
    public func install(_ e: CatalogEntry) async throws -> ThemePackageManifest {
        busy.insert(e.id)
        defer { busy.remove(e.id) }
        let file = try Self.cacheFile(for: e, in: cacheDirectory)
        if !FileManager.default.fileExists(atPath: file.path) {
            try await client.download(e.downloadURL, to: file, sha256URL: e.sha256URL)
        }
        let library = self.library
        let m = try await Task.detached(priority: .userInitiated) {
            let ext: ThemeExtension
            do { ext = try ThemeExtension.open(vsix: file) } catch {
                try? FileManager.default.removeItem(at: file)   // corrupt cache entry
                throw error
            }
            return try library.install(ext, source: "open-vsx")
        }.value
        latestVersions[m.id] = m.version
        refreshInstalled()
        return m
    }

    /// Installs themes from files: `.vsix`, VS Code `.json`, `.tmTheme`, `.sublime-color-scheme`.
    /// Returns the names of the themes added and one message per file that failed.
    public func importFiles(_ urls: [URL]) -> (names: [String], errors: [String]) {
        var names: [String] = [], errors: [String] = []
        for u in urls {
            do { names.append(try library.importTheme(from: u)) } catch { errors.append("\(u.lastPathComponent): \(Self.describe(error))") }
        }
        refreshInstalled()
        return (names, errors)
    }

    public func uninstall(_ id: String) throws {
        try library.uninstall(id)
        previews[id] = nil
        refreshInstalled()
    }

    public func removeLooseFile(_ file: String) throws {
        try library.removeLooseTheme(file: file)
        refreshInstalled()
    }

    /// Asks Open VSX for the latest version of every package installed from it.
    public func checkForUpdates() async {
        let client = self.client
        let targets = installed.filter { $0.source == "open-vsx" }.compactMap { m in m.openVSXCoordinates.map { (m.id, $0) } }
        let found = await withTaskGroup(of: (String, String?).self) { group in
            for (id, c) in targets {
                group.addTask { (id, try? await client.latest(namespace: c.namespace, name: c.name).version) }
            }
            var out: [String: String] = [:]
            for await (id, v) in group { if let v { out[id] = v } }
            return out
        }
        latestVersions.merge(found) { _, b in b }
    }

    public func update(_ m: ThemePackageManifest) async throws {
        guard let c = m.openVSXCoordinates else { return }
        busy.insert(m.id)
        defer { busy.remove(m.id) }
        let e = try await client.latest(namespace: c.namespace, name: c.name)
        try await install(e)
    }

    public func refreshInstalled() {
        library.reload()
        installed = library.installedPackages
        looseFiles = library.looseThemeFiles
        revision += 1
    }

    /// Where an entry's `.vsix` is cached: `<cache>/<namespace>.<name>-<version>.vsix`.
    /// The coordinates come from the registry, so they are validated (plain identifiers, no `/` or
    /// `..`) and the result is checked to stay directly inside the cache directory.
    nonisolated static func cacheFile(for e: CatalogEntry, in cacheDirectory: URL) throws -> URL {
        guard OpenVSXClient.isSafe(namespace: e.namespace, name: e.name, version: e.version) else {
            throw StoreError.badResponse("the server returned an invalid extension id")
        }
        let dir = cacheDirectory.standardizedFileURL
        let file = dir.appendingPathComponent("\(e.namespace).\(e.name)-\(e.version).vsix", isDirectory: false)
            .standardizedFileURL
        guard file.deletingLastPathComponent().path == dir.path else {
            throw StoreError.badResponse("the server returned an invalid extension id")
        }
        return file
    }

    /// True for network errors that `describe` turns into a full sentence of its own.
    static func isOffline(_ error: any Error) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut, .dnsLookupFailed:
            return true
        default: return false
        }
    }

    /// The reason part of an error message (lowercase start, no trailing period), or a full
    /// sentence for network errors (see `isOffline`).
    static func describe(_ error: any Error) -> String {
        if isOffline(error) { return "Can’t reach Open VSX. Check your connection." }
        var s = error.localizedDescription
        while s.hasSuffix(".") { s.removeLast() }
        // Fien's own errors are already written as reasons; only system text needs lowercasing.
        if error is StoreError || error is ThemeError { return s }
        if let f = s.first, f.isUppercase, s.dropFirst().first?.isLowercase ?? true { s = f.lowercased() + s.dropFirst() }
        return s
    }
}

/// A counting semaphore for async code.
actor Limiter {
    private var available: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(_ n: Int) { available = n }
    func acquire() async {
        if available > 0 { available -= 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        if waiters.isEmpty { available += 1 } else { waiters.removeFirst().resume() }
    }
}
