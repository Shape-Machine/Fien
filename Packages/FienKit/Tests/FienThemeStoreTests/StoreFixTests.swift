import CryptoKit
import Foundation
import Testing
@testable import FienTheme
@testable import FienThemeStore

/// Serves canned responses for `*.test` hosts, so no test touches the network. Each test uses its
/// own host, so tests running in parallel do not see each other's routes.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URL) -> (status: Int, body: Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var requests: [String: [URL]] = [:]

    static func register(host: String, _ handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func requests(host: String) -> [URL] { lock.withLock { requests[host] ?? [] } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let handler = Self.lock.withLock { () -> Handler? in
            Self.requests[host, default: []].append(url)
            return Self.handlers[host]
        }
        let (status, body) = handler?(url) ?? (404, Data())
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("fien-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// A minimal valid theme `.vsix`.
private func makeVSIX() throws -> Data {
    let src = try tempDir()
    defer { try? FileManager.default.removeItem(at: src) }
    let files = [
        "extension/package.json": ##"{ "name": "t", "publisher": "acme", "version": "1.0.0", "contributes": { "themes": [ { "label": "Stub Dark", "uiTheme": "vs-dark", "path": "./t.json" } ] } }"##,
        "extension/t.json": ##"{ "colors": { "editor.background": "#123456" } }"##,
    ]
    for (p, text) in files {
        let u = src.appendingPathComponent(p)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    let out = src.appendingPathComponent("t.vsix")
    let zip = Process()
    zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    zip.currentDirectoryURL = src
    zip.arguments = ["-qr", out.path, "extension"]
    try zip.run(); zip.waitUntilExit()
    return try Data(contentsOf: out)
}

private func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

private func entry(host: String, ns: String = "acme", name: String = "t", sha: Bool = false) -> CatalogEntry {
    CatalogEntry(namespace: ns, name: name, displayName: name, description: "", version: "1.0.0", downloads: 0, rating: nil,
                 updated: nil, iconURL: nil, downloadURL: URL(string: "https://\(host)/dl/\(ns).\(name).vsix")!,
                 sha256URL: sha ? URL(string: "https://\(host)/sha/\(ns).\(name).sha256") : nil)
}

private func hiddenLeftovers(_ dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(".") }
}

@Suite struct DownloadVerificationTests {
    @Test func verifiedDownloadIsKept() async throws {
        let host = "dl-ok-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        StubProtocol.register(host: host) { url in
            url.path.hasPrefix("/sha/") ? (200, Data("\(hex(vsix))  t.vsix\n".utf8)) : (200, vsix)
        }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("acme.t-1.0.0.vsix")
        try Data("stale corrupt".utf8).write(to: dest)   // replaced by the verified file
        let e = entry(host: host, sha: true)
        try await OpenVSXClient(session: StubProtocol.session()).download(e.downloadURL, to: dest, sha256URL: e.sha256URL)
        #expect(try Data(contentsOf: dest) == vsix)
        #expect(hiddenLeftovers(dir).isEmpty)
    }

    @Test func checksumMismatchIsRejectedAndNothingCached() async throws {
        let host = "dl-bad-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        StubProtocol.register(host: host) { url in
            url.path.hasPrefix("/sha/") ? (200, Data(String(repeating: "0", count: 64).utf8)) : (200, vsix)
        }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("acme.t-1.0.0.vsix")
        let e = entry(host: host, sha: true)
        await #expect(throws: StoreError.self) {
            try await OpenVSXClient(session: StubProtocol.session()).download(e.downloadURL, to: dest, sha256URL: e.sha256URL)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        #expect(hiddenLeftovers(dir).isEmpty)
    }

    @Test func unparseablePackageIsRejectedEvenWithMatchingChecksum() async throws {
        let host = "dl-junk-\(UUID().uuidString.prefix(8)).test"
        let junk = Data("this is not a zip".utf8)
        StubProtocol.register(host: host) { url in url.path.hasPrefix("/sha/") ? (200, Data(hex(junk).utf8)) : (200, junk) }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("x.vsix")
        let e = entry(host: host, sha: true)
        await #expect(throws: StoreError.self) {
            try await OpenVSXClient(session: StubProtocol.session()).download(e.downloadURL, to: dest, sha256URL: e.sha256URL)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        #expect(hiddenLeftovers(dir).isEmpty)
    }

    @Test func missingChecksumFileStillValidatesThePackage() async throws {
        let host = "dl-nosha-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        StubProtocol.register(host: host) { url in url.path.hasPrefix("/sha/") ? (404, Data()) : (200, vsix) }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("x.vsix")
        let e = entry(host: host, sha: true)
        try await OpenVSXClient(session: StubProtocol.session()).download(e.downloadURL, to: dest, sha256URL: e.sha256URL)
        #expect(FileManager.default.fileExists(atPath: dest.path))
    }

    @Test func httpErrorLeavesNothingBehind() async throws {
        let host = "dl-500-\(UUID().uuidString.prefix(8)).test"
        StubProtocol.register(host: host) { _ in (500, Data("oops".utf8)) }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("x.vsix")
        await #expect(throws: StoreError.self) {
            try await OpenVSXClient(session: StubProtocol.session()).download(entry(host: host).downloadURL, to: dest)
        }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
        #expect(hiddenLeftovers(dir).isEmpty)
    }

    @Test func registryEntryCarriesTheChecksumURL() throws {
        let e = try #require(OpenVSXClient.entry([
            "namespace": "a", "name": "b", "version": "1.0.0",
            "files": ["download": "https://open-vsx.org/x.vsix", "sha256": "https://open-vsx.org/x.sha256"],
        ]))
        #expect(e.sha256URL?.absoluteString == "https://open-vsx.org/x.sha256")
        #expect(OpenVSXClient.parseSHA256("ABCDEF" + String(repeating: "0", count: 58) + "  file.vsix") == "abcdef" + String(repeating: "0", count: 58))
        #expect(OpenVSXClient.parseSHA256("not a digest") == nil)
    }
}

@MainActor @Suite struct ThemeStoreFixTests {
    private func makeStore(host: String) throws -> (ThemeStore, URL) {
        let root = try tempDir()
        var client = OpenVSXClient(session: StubProtocol.session())
        client.baseURL = URL(string: "https://\(host)/api")!
        let store = ThemeStore(library: ThemeLibrary(userThemesDirectory: root.appendingPathComponent("Themes")),
                               client: client, cacheDirectory: root.appendingPathComponent("Cache"))
        return (store, root)
    }

    @Test func failedPreviewIsRetriedLater() async throws {
        let host = "pv-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        final class Counter: @unchecked Sendable { let lock = NSLock(); var n = 0 }
        let downloads = Counter()
        StubProtocol.register(host: host) { _ in
            let n = downloads.lock.withLock { downloads.n += 1; return downloads.n }
            return n == 1 ? (503, Data()) : (200, vsix)
        }
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        let e = entry(host: host)
        #expect(await store.loadPreview(e) == nil)
        #expect(store.previewErrors[e.id] != nil)
        // Within the retry interval the failure is reported without another download.
        #expect(await store.loadPreview(e) == nil)
        #expect(StubProtocol.requests(host: host).count == 1)
        // Afterwards it is tried again and succeeds.
        store.previewRetryInterval = 0
        let themes = try #require(await store.loadPreview(e))
        #expect(themes.map(\.name) == ["Stub Dark"])
        #expect(store.previewErrors[e.id] == nil)
    }

    @Test func corruptCachedPackageIsDroppedAndRedownloaded() async throws {
        let host = "pvc-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        StubProtocol.register(host: host) { _ in (200, vsix) }
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        let e = entry(host: host)
        let cached = try ThemeStore.cacheFile(for: e, in: root.appendingPathComponent("Cache"))
        try FileManager.default.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: cached)
        #expect(await store.loadPreview(e) == nil)
        #expect(!FileManager.default.fileExists(atPath: cached.path))
        store.previewRetryInterval = 0
        #expect(await store.loadPreview(e)?.count == 1)
        #expect(try Data(contentsOf: cached) == vsix)
    }

    /// Serves search pages of `pageSize` entries; entries before `firstThemeOffset` have no color themes.
    private func registerCatalog(host: String, total: Int, firstThemeOffset: Int, uiTheme: String = "vs-dark") {
        StubProtocol.register(host: host) { url in
            if url.path.hasSuffix("/-/search") {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let offset = Int(items.first { $0.name == "offset" }?.value ?? "0") ?? 0
                let size = Int(items.first { $0.name == "size" }?.value ?? "0") ?? 0
                let list: [[String: Any]] = (offset..<min(offset + size, total)).map { i in
                    ["namespace": "ns", "name": "e\(i)", "version": "1.0.0",
                     "files": ["download": "https://\(host)/dl/e\(i).vsix"]]
                }
                return (200, try! JSONSerialization.data(withJSONObject: ["extensions": list, "totalSize": total]))
            }
            // /api/ns/e<i>/1.0.0/file/package.json
            let parts = url.path.split(separator: "/")
            let i = Int(parts.count > 2 ? parts[2].dropFirst() : "") ?? 0
            let pkg: [String: Any] = i >= firstThemeOffset
                ? ["contributes": ["themes": [["label": "T\(i)", "uiTheme": uiTheme, "path": "./t.json"]]]]
                : ["contributes": ["iconThemes": [["id": "icons"]]]]
            return (200, try! JSONSerialization.data(withJSONObject: pkg))
        }
    }

    private func searchRequests(_ host: String) -> Int {
        StubProtocol.requests(host: host).filter { $0.path.hasSuffix("/-/search") }.count
    }

    @Test func infiniteScrollSkipsPagesThatAddNothingVisible() async throws {
        let host = "scroll-\(UUID().uuidString.prefix(8)).test"
        registerCatalog(host: host, total: 100, firstThemeOffset: 8)
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        store.pageSize = 4
        store.search()
        await store.loadTask?.value
        #expect(store.visibleEntries.map(\.name) == ["e8", "e9", "e10", "e11"])
        #expect(searchRequests(host) == 3)
        #expect(store.canLoadMore)
        #expect(!store.isSearching)
    }

    @Test func filteredOutPagesAlsoKeepLoadingButAreBounded() async throws {
        let host = "scroll2-\(UUID().uuidString.prefix(8)).test"
        registerCatalog(host: host, total: 1000, firstThemeOffset: 0, uiTheme: "vs-dark")
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        store.pageSize = 4
        store.maxEmptyPages = 3
        store.kind = .light   // every result is dark: nothing visible
        store.search()
        await store.loadTask?.value
        #expect(store.visibleEntries.isEmpty)
        #expect(store.entries.count == 12)
        #expect(searchRequests(host) == 3)
        #expect(store.canLoadMore)
    }

    @Test func scrollStopsAtTheEnd() async throws {
        let host = "scroll3-\(UUID().uuidString.prefix(8)).test"
        registerCatalog(host: host, total: 6, firstThemeOffset: 100)
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        store.pageSize = 4
        store.search()
        await store.loadTask?.value
        #expect(store.entries.isEmpty)
        #expect(searchRequests(host) == 2)
        #expect(!store.canLoadMore)
    }

    @Test func installedThemesAreFoundByPackageNotLabel() async throws {
        let host = "inst-\(UUID().uuidString.prefix(8)).test"
        let vsix = try makeVSIX()
        StubProtocol.register(host: host) { _ in (200, vsix) }
        let (store, root) = try makeStore(host: host)
        defer { try? FileManager.default.removeItem(at: root) }
        // A loose theme already uses the package's label, so the package's copy gets a qualified name.
        let themes = root.appendingPathComponent("Themes")
        try FileManager.default.createDirectory(at: themes, withIntermediateDirectories: true)
        try Data(##"{ "name": "Stub Dark", "colors": { "editor.background": "#000000" } }"##.utf8)
            .write(to: themes.appendingPathComponent("loose.json"))
        let e = entry(host: host)
        try await store.install(e)
        let t = try #require(store.themes(for: e))
        #expect(t.map(\.name) == ["Stub Dark (acme)"])
        #expect(t.first?.background.hexString == "#123456")
    }
}
