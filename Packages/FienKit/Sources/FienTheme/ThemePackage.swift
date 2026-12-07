import Foundation

/// One color theme contributed by a VS Code extension (`contributes.themes[]`).
public struct ThemeVariant: Codable, Sendable, Hashable {
    /// The name the theme is known by (VS Code shows and stores the label).
    public var label: String
    /// `vs` (light), `vs-dark` (dark), `hc-black` or `hc-light`.
    public var uiTheme: String?
    /// Path of the theme file relative to the extension root, normalized (no `./`).
    public var path: String

    public init(label: String, uiTheme: String?, path: String) {
        self.label = label
        self.uiTheme = uiTheme
        self.path = path
    }

    public var isDark: Bool? {
        switch uiTheme?.lowercased() {
        case "vs-dark", "hc-black": true
        case "vs", "hc-light": false
        default: nil
        }
    }
}

/// What Fien records about an installed theme package (`fien-package.json` in its folder).
public struct ThemePackageManifest: Codable, Sendable, Hashable, Identifiable {
    /// `publisher.name`, also the folder name.
    public var id: String
    public var displayName: String
    public var publisher: String
    public var version: String
    /// `open-vsx` for packages installed from the catalog, `file` for imported `.vsix` files.
    public var source: String
    public var description: String
    public var variants: [ThemeVariant]
    public var installed: Date

    /// The Open VSX namespace and name, when `id` has the `publisher.name` form.
    public var openVSXCoordinates: (namespace: String, name: String)? {
        guard let dot = id.firstIndex(of: ".") else { return nil }
        return (String(id[..<dot]), String(id[id.index(after: dot)...]))
    }
}

/// The color themes of a VS Code extension, read from a `.vsix` file or an unpacked folder.
/// Only theme files are read; nothing in the extension is ever run.
public struct ThemeExtension: @unchecked Sendable {
    public let id: String
    public let displayName: String
    public let publisher: String
    public let version: String
    public let description: String
    public let variants: [ThemeVariant]
    /// Reads a file by path relative to the extension root.
    let read: (String) throws -> Data

    /// Opens a `.vsix` (a zip with the extension under `extension/`).
    public static func open(vsix: URL) throws -> ThemeExtension {
        let zip = ZipReader(url: vsix)
        let entries = try zip.entries()
        // Usually "extension/", but accept a package.json at any single top level.
        guard let pkg = entries.filter({ $0.hasSuffix("package.json") && $0.split(separator: "/").count <= 2 })
            .min(by: { $0.count < $1.count }) else {
            throw ThemeError.invalidFormat("no package.json in \(vsix.lastPathComponent)")
        }
        let prefix = String(pkg.dropLast("package.json".count))
        let names = Set(entries)
        return try make { path in
            let entry = prefix + path
            guard names.contains(entry) else { throw ThemeError.invalidFormat("missing file \(path)") }
            return try zip.data(entry)
        }
    }

    /// Opens an unpacked extension folder (the one holding `package.json`).
    public static func open(directory: URL) throws -> ThemeExtension {
        try make { path in try Data(contentsOf: directory.appendingPathComponent(path)) }
    }

    /// Opens an installed package folder from its manifest (no `package.json` needed).
    static func open(directoryWithoutManifest dir: URL, manifest m: ThemePackageManifest) throws -> ThemeExtension {
        ThemeExtension(id: m.id, displayName: m.displayName, publisher: m.publisher, version: m.version,
                       description: m.description, variants: m.variants,
                       read: { path in try Data(contentsOf: dir.appendingPathComponent(path)) })
    }

    /// A publisher or extension name: ASCII letters, digits and `-_+~$`, starting with a letter or digit
    /// (so never `.`, `..`, empty, or anything holding a `/`). Safe to use as a path component.
    public static func isSafeIDPart(_ s: String) -> Bool {
        guard let f = s.unicodeScalars.first, s.count <= 128, f.isASCII, CharacterSet.alphanumerics.contains(f) else { return false }
        return s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_+~$".unicodeScalars.contains($0)) }
    }

    /// A version string: ASCII letters, digits and `.-+_`, starting with a letter or digit, no `..`.
    /// Safe to use inside a file name or URL path component.
    public static func isSafeVersion(_ s: String) -> Bool {
        guard let f = s.unicodeScalars.first, s.count <= 64, f.isASCII, CharacterSet.alphanumerics.contains(f),
              !s.contains("..") else { return false }
        return s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-+_".unicodeScalars.contains($0)) }
    }

    private static func make(read: @escaping (String) throws -> Data) throws -> ThemeExtension {
        guard let pkg = try Theme.jsonObject(try read("package.json")) as? [String: Any] else {
            throw ThemeError.invalidFormat("package.json is not an object")
        }
        // "%key%" strings are looked up in package.nls.json.
        let nls = (try? read("package.nls.json")).flatMap { try? Theme.jsonObject($0) as? [String: Any] } ?? [:]
        func localized(_ v: Any?) -> String? {
            guard let s = v as? String else { return nil }
            if s.count > 2, s.hasPrefix("%"), s.hasSuffix("%") {
                let key = String(s.dropFirst().dropLast())
                if let t = nls[key] as? String { return t }
                if let t = (nls[key] as? [String: Any])?["message"] as? String { return t }
            }
            return s
        }
        let contributes = pkg["contributes"] as? [String: Any] ?? [:]
        var variants: [ThemeVariant] = []
        for case let t as [String: Any] in contributes["themes"] as? [Any] ?? [] {
            guard let path = t["path"] as? String else { continue }
            let label = localized(t["label"]) ?? localized(t["id"]) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            variants.append(ThemeVariant(label: label, uiTheme: t["uiTheme"] as? String, path: ThemePath.join("", path)))
        }
        guard !variants.isEmpty else { throw ThemeError.invalidFormat("the extension has no color themes") }
        let name = pkg["name"] as? String ?? "theme"
        let publisher = pkg["publisher"] as? String ?? "unknown"
        // The id names the install folder, so it must be a plain name (no "/", "..").
        guard isSafeIDPart(name), isSafeIDPart(publisher) else {
            throw ThemeError.invalidFormat("the extension's name or publisher isn't a valid identifier")
        }
        return ThemeExtension(id: "\(publisher).\(name)", displayName: localized(pkg["displayName"]) ?? name,
                              publisher: publisher, version: pkg["version"] as? String ?? "0.0.0",
                              description: localized(pkg["description"]) ?? "", variants: variants, read: read)
    }

    /// Loads one variant, following its `include` chain, under the variant's label.
    public func theme(_ v: ThemeVariant) throws -> Theme {
        try load(v, record: nil)
    }

    /// Loads one variant and reports every file it read (the theme plus anything it includes).
    func load(_ v: ThemeVariant, record: ((String, Data) -> Void)?) throws -> Theme {
        func fetch(_ p: String) throws -> Data {
            let d = try read(p)
            record?(p, d)
            return d
        }
        let data = try fetch(v.path)
        let base = ((v.path as NSString).lastPathComponent as NSString).deletingPathExtension
        let t: Theme
        if Theme.isPlistPath(v.path) {
            t = try Theme.load(tmTheme: data, fallbackName: base)
        } else {
            let dir = (v.path as NSString).deletingLastPathComponent
            t = try Theme.load(vscodeJSON: data, fallbackName: base, include: { try fetch(ThemePath.join(dir, $0)) })
        }
        return t.renamed(v.label, isDark: v.isDark)
    }
}

/// Reads a zip through `/usr/bin/unzip`. Entries are piped to memory, so nothing is written to disk.
///
/// Zip-bomb limits: at most `maxBytes` from any one entry (or the listing), at most
/// `maxTotalBytes` across every entry read from this archive, and at most `maxEntries` entries.
/// A class so the running total is shared by every reader of one package (`@unchecked Sendable`:
/// the counter is behind a lock).
final class ZipReader: @unchecked Sendable {
    let url: URL
    /// Most bytes read from one entry (or the listing): stops zip bombs from filling memory.
    var maxBytes = 32 * 1_048_576
    /// Most uncompressed bytes read across all entries of this archive.
    var maxTotalBytes = 64 * 1_048_576
    /// Most entries an archive may list.
    var maxEntries = 10_000

    private let lock = NSLock()
    private var totalRead = 0

    init(url: URL) {
        self.url = url
    }

    /// Bytes of entry data read so far (tests).
    var totalBytesRead: Int { lock.withLock { totalRead } }

    func entries() throws -> [String] {
        let out = try run(["-Z1", url.path], limit: maxBytes)
        let names = String(decoding: out, as: UTF8.self).split(separator: "\n").map(String.init)
        guard names.count <= maxEntries else {
            throw ThemeError.invalidFormat("\(url.lastPathComponent) has more than \(maxEntries) entries")
        }
        return names
    }

    func data(_ entry: String) throws -> Data {
        // unzip treats names as patterns: escape the wildcard characters.
        var escaped = ""
        for c in entry { if "[]*?\\".contains(c) { escaped.append("\\") }; escaped.append(c) }
        let remaining = lock.withLock { maxTotalBytes - totalRead }
        guard remaining > 0 else { throw totalError() }
        let limit = min(maxBytes, remaining)
        do {
            let d = try run(["-p", url.path, escaped], limit: limit)
            lock.withLock { totalRead += d.count }
            return d
        } catch ZipLimit.exceeded {
            // Tell apart "this entry is too big" from "the package as a whole is too big".
            if limit < maxBytes { throw totalError() }
            throw ThemeError.invalidFormat("\(url.lastPathComponent) holds a file larger than \(maxBytes / 1_048_576) MB")
        }
    }

    private func totalError() -> ThemeError {
        lock.withLock { totalRead = maxTotalBytes }
        return ThemeError.invalidFormat("\(url.lastPathComponent) unpacks to more than \(maxTotalBytes / 1_048_576) MB")
    }

    private enum ZipLimit: Error { case exceeded }

    private func run(_ args: [String], limit: Int) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        var data = Data()
        let h = pipe.fileHandleForReading
        while true {
            let chunk = h.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
            if data.count > limit {
                p.terminate()
                p.waitUntilExit()
                if args.first == "-Z1" {
                    throw ThemeError.invalidFormat("\(url.lastPathComponent) has too large a file listing")
                }
                throw ZipLimit.exceeded
            }
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw ThemeError.invalidFormat("can’t read \(url.lastPathComponent) (unzip exited with status \(p.terminationStatus))")
        }
        return data
    }
}
