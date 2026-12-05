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
        case .rating: "averageRating"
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

    /// The latest published version of an extension.
    public func latest(namespace: String, name: String) async throws -> CatalogEntry {
        let root = try await json(baseURL.appendingPathComponent(namespace).appendingPathComponent(name))
        guard let e = Self.entry(root) else { throw StoreError.badResponse("no such extension") }
        return e
    }

    /// The color themes an extension contributes, read from its package.json.
    public func variants(for e: CatalogEntry) async throws -> [ThemeVariant] {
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

    /// Downloads a `.vsix` to `destination` (atomically).
    public func download(_ url: URL, to destination: URL) async throws {
        let (tmp, response) = try await session.download(from: url)
        try Self.check(response)
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: tmp, to: destination)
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
            throw StoreError.badResponse("Open VSX returned HTTP \(h.statusCode)")
        }
    }

    static func entry(_ o: [String: Any]) -> CatalogEntry? {
        guard let ns = o["namespace"] as? String, let name = o["name"] as? String, let version = o["version"] as? String,
              let files = o["files"] as? [String: Any], let dl = (files["download"] as? String).flatMap(URL.init(string:))
        else { return nil }
        if o["deprecated"] as? Bool == true { return nil }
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
            downloadURL: dl)
    }
}

public enum StoreError: Error, CustomStringConvertible, Sendable {
    case badResponse(String)
    case notAThemePackage

    public var description: String {
        switch self {
        case .badResponse(let m): m
        case .notAThemePackage: "This extension has no color themes."
        }
    }
}
