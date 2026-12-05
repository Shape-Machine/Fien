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
struct ZipReader {
    let url: URL

    func entries() throws -> [String] {
        let out = try run(["-Z1", url.path])
        return String(decoding: out, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    func data(_ entry: String) throws -> Data {
        // unzip treats names as patterns: escape the wildcard characters.
        var escaped = ""
        for c in entry { if "[]*?\\".contains(c) { escaped.append("\\") }; escaped.append(c) }
        return try run(["-p", url.path, escaped])
    }

    private func run(_ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw ThemeError.invalidFormat("could not read \(url.lastPathComponent) (unzip exit \(p.terminationStatus))")
        }
        return data
    }
}
