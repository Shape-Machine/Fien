import CryptoKit
import Foundation
import FienTheme

/// An extension in the Open VSX "Themes" category.
public struct CatalogEntry: Identifiable, Sendable, Hashable {
    /// `namespace.name`, the same id an installed package gets.
    public var id: String { "\(namespace).\(name)" }
    public let namespace: String
    public let name: String
    public let displayName: String
    public let description: String
    public let version: String
    public let downloads: Int
    public let rating: Double?
    public let updated: Date?
    public let iconURL: URL?
    public let downloadURL: URL
    /// The registry's SHA-256 checksum file for the `.vsix` (`files.sha256`), when it publishes one.
    public var sha256URL: URL?
    /// The color themes it contributes (from its package.json). Empty for icon themes and the like.
    public var variants: [ThemeVariant] = []

    public var hasDark: Bool { variants.contains { $0.isDark != false } }
    public var hasLight: Bool { variants.contains { $0.isDark == false } }
}

public enum CatalogSort: String, CaseIterable, Sendable {
    case popular, rating, updated, relevance

    public var title: String {
        switch self {
        case .popular: "Most popular"
        case .rating: "Top rated"
        case .updated: "Recently updated"
        case .relevance: "Best match"
        }
    }

    var apiValue: String {
        switch self {
        case .popular: "downloadCount"
        case .rating: "rating"   // the API accepts relevance, timestamp, rating, downloadCount
        case .updated: "timestamp"
        case .relevance: "relevance"
        }
    }
}

/// A small client for the public Open VSX registry API (https://open-vsx.org).
/// No account and no telemetry: only search, extension metadata and `.vsix` downloads.
public struct OpenVSXClient: Sendable {
    public var baseURL = URL(string: "https://open-vsx.org/api")!
    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// One page of the Themes category. Entries come back without `variants` (see `variants(for:)`).
    public func search(query: String, sort: CatalogSort, offset: Int, size: Int) async throws -> (entries: [CatalogEntry], total: Int) {
        var c = URLComponents(url: baseURL.appendingPathComponent("-/search"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "category", value: "Themes"),
            URLQueryItem(name: "size", value: String(size)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "sortBy", value: sort.apiValue),
            URLQueryItem(name: "sortOrder", value: "desc"),
        ]
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { items.append(URLQueryItem(name: "query", value: q)) }
        c.queryItems = items
        let root = try await json(c.url!)
        let list = root["extensions"] as? [[String: Any]] ?? []
        return (list.compactMap(Self.entry), root["totalSize"] as? Int ?? list.count)
    }

    /// Whether Open VSX coordinates are plain identifiers, safe in URL paths and file names.
    public static func isSafe(namespace: String, name: String, version: String) -> Bool {
        ThemeExtension.isSafeIDPart(namespace) && ThemeExtension.isSafeIDPart(name) && ThemeExtension.isSafeVersion(version)
    }

    /// The latest published version of an extension.
    public func latest(namespace: String, name: String) async throws -> CatalogEntry {
        guard ThemeExtension.isSafeIDPart(namespace), ThemeExtension.isSafeIDPart(name) else {
            throw StoreError.badResponse("invalid extension id")
        }
        let root = try await json(baseURL.appendingPathComponent(namespace).appendingPathComponent(name))
        guard let e = Self.entry(root) else { throw StoreError.badResponse("no such extension") }
        return e
    }

    /// The color themes an extension contributes, read from its package.json.
    public func variants(for e: CatalogEntry) async throws -> [ThemeVariant] {
        guard Self.isSafe(namespace: e.namespace, name: e.name, version: e.version) else {
            throw StoreError.badResponse("invalid extension id")
        }
        let url = baseURL.appendingPathComponent(e.namespace).appendingPathComponent(e.name)
            .appendingPathComponent(e.version).appendingPathComponent("file/package.json")
        let pkg = try await json(url)
        // Language support and tools that happen to ship a theme are not theme packages.
        let contributes = pkg["contributes"] as? [String: Any] ?? [:]
        if ["languages", "debuggers", "grammars", "notebooks"].contains(where: { contributes[$0] != nil }) { return [] }
        let themes = (pkg["contributes"] as? [String: Any])?["themes"] as? [[String: Any]] ?? []
        return themes.compactMap { t in
            guard let path = t["path"] as? String else { return nil }
            var label = t["label"] as? String ?? t["id"] as? String ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            if label.hasPrefix("%"), let id = t["id"] as? String { label = id }   // localized: resolved properly on download
            return ThemeVariant(label: label, uiTheme: t["uiTheme"] as? String, path: path)
        }
    }

    /// Downloads a `.vsix` to `destination`. The file is verified before it is put in place: its
    /// SHA-256 must match the registry's checksum file (when `sha256URL` is given and the registry
    /// has one) and it must open as an extension package. A download that fails either check is
    /// deleted and reported; `destination` only ever receives a verified file (atomic rename).
    public func download(_ url: URL, to destination: URL, sha256URL: URL? = nil) async throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let (tmp, response) = try await session.download(from: url)
        let staged = dir.appendingPathComponent(".download-\(UUID().uuidString).vsix")
        do {
            try Self.check(response)
            try fm.moveItem(at: tmp, to: staged)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        do {
            if let sha256URL, let expected = try await expectedSHA256(sha256URL) {
                let actual = try Self.sha256(ofFile: staged)
                guard actual == expected else {
                    throw StoreError.badResponse("the download of \(destination.lastPathComponent) is corrupt (checksum mismatch)")
                }
            }
            do {
                _ = try ThemeExtension.open(vsix: staged)
            } catch {
                throw StoreError.badResponse("the download of \(destination.lastPathComponent) isn’t a valid extension package: \(error)")
            }
            guard rename(staged.path, destination.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination.path])
            }
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    /// The hex digest in a registry checksum file (`<hex>` or `<hex>  <file name>`), or nil when the
    /// registry has none for this version (HTTP 404).
    func expectedSHA256(_ url: URL) async throws -> String? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        let (data, response) = try await session.data(for: req)
        if let h = response as? HTTPURLResponse, h.statusCode == 404 { return nil }
        try Self.check(response)
        guard let digest = Self.parseSHA256(String(decoding: data, as: UTF8.self)) else {
            throw StoreError.badResponse("the server returned an unreadable checksum")
        }
        return digest
    }

    static func parseSHA256(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: { $0.isWhitespace }).first else { return nil }
        let hex = first.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }

    /// Lowercase hex SHA-256 of a file, read in chunks.
    static func sha256(ofFile url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func json(_ url: URL) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        let (data, response) = try await session.data(for: req)
        try Self.check(response)
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError.badResponse("unexpected response")
        }
        if let e = o["error"] as? String { throw StoreError.badResponse(e) }
        return o
    }

    private static func check(_ response: URLResponse) throws {
        if let h = response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw StoreError.badResponse("the server returned HTTP \(h.statusCode)")
        }
    }

    static func entry(_ o: [String: Any]) -> CatalogEntry? {
        guard let ns = o["namespace"] as? String, let name = o["name"] as? String, let version = o["version"] as? String,
              let files = o["files"] as? [String: Any], let dl = (files["download"] as? String).flatMap(URL.init(string:))
        else { return nil }
        if o["deprecated"] as? Bool == true { return nil }
        // namespace, name and version end up in URL paths and in the cache file name: refuse anything
        // that could traverse paths (`..`, `/`) or is otherwise not a plain identifier.
        guard Self.isSafe(namespace: ns, name: name, version: version) else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return CatalogEntry(
            namespace: ns, name: name,
            displayName: (o["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
            description: o["description"] as? String ?? "",
            version: version,
            downloads: o["downloadCount"] as? Int ?? 0,
            rating: o["averageRating"] as? Double,
            updated: (o["timestamp"] as? String).flatMap { iso.date(from: $0) },
            iconURL: (files["icon"] as? String).flatMap(URL.init(string:)),
            downloadURL: dl,
            sha256URL: (files["sha256"] as? String).flatMap(URL.init(string:)))
    }
}

/// An Open VSX failure. The text is the reason part of an error message
/// (`Can't install Dracula: <reason>.`): lowercase start, no trailing period.
public enum StoreError: Error, CustomStringConvertible, Sendable, LocalizedError {
    case badResponse(String)
    case notAThemePackage

    public var description: String {
        switch self {
        case .badResponse(let m): m
        case .notAThemePackage: "the extension has no color themes"
        }
    }
    public var errorDescription: String? { description }
}
