import CryptoKit
import Foundation
import os

/// Where a server executable was found.
public enum ServerSource: String, Sendable, Hashable, Codable {
    /// User-configured path in settings.
    case custom
    /// Installed by Fien under the install root.
    case fien
    /// Found on the (augmented) PATH.
    case path
    /// Located via `xcrun --find`.
    case system
}

public enum ServerStatus: Sendable, Hashable {
    case notInstalled
    case installed(path: URL, source: ServerSource)
    case installing(progress: String)
    case failed(String)

    public var isInstalled: Bool { if case .installed = self { return true }; return false }
    public var executableURL: URL? { if case .installed(let p, _) = self { return p }; return nil }
}

/// A status row for the server manager UI.
public struct ServerStatusEntry: Sendable, Hashable, Identifiable {
    public var definition: ServerDefinition
    public var status: ServerStatus
    public var id: String { definition.id }
}

/// Everything needed to launch a server.
public struct ResolvedServer: Sendable, Hashable {
    public var definition: ServerDefinition
    public var executableURL: URL
    public var arguments: [String]
    /// Full environment, with an augmented PATH so node-based servers find `node`.
    public var environment: [String: String]
    public var source: ServerSource
    /// Definition's initialization options, augmented with discovered paths
    /// (e.g. `tsserver.path` for a globally installed typescript-language-server).
    public var initializationOptions: JSONValue?
    public var settings: JSONValue? { definition.settings }
}

public enum ServerManagerError: Error, Sendable, Equatable, LocalizedError {
    case unknownServer(String)
    /// The server cannot be installed by Fien; the message tells the user how.
    case manualInstallRequired(String)
    case missingTool(tool: String, hint: String)
    case alreadyInstalling(String)
    case commandFailed(command: String, status: Int32, output: String)
    case assetNotFound(pattern: String, available: [String])
    case network(String)
    case binaryMissingAfterInstall(String)
    /// The downloaded file's SHA-256 did not match the digest published for the release asset.
    case checksumMismatch(asset: String, expected: String, actual: String)
    /// The release asset is not served over https from GitHub.
    case untrustedDownload(String)

    public var errorDescription: String? {
        switch self {
        case .unknownServer(let id): "Can’t find language server \(id)."
        case .manualInstallRequired(let hint): hint
        case .missingTool(let tool, let hint): "Can’t install: \(tool) not found. \(hint)"
        case .alreadyInstalling(let id): "\(id) is already being installed."
        case .commandFailed(let cmd, let status, let output):
            "Can’t install: \(cmd) exited with status \(status).\n\(output.suffix(2000))"
        case .assetNotFound(let pattern, let available):
            "Can’t find a release asset matching \(pattern). Available: \(available.joined(separator: ", "))"
        case .network(let m): "Can’t download: \(m)"
        case .binaryMissingAfterInstall(let p): "Can’t find \(p) after installing."
        case .checksumMismatch(let asset, let expected, let actual):
            "Can’t install \(asset): checksum mismatch (expected SHA-256 \(expected), got \(actual)). The download was discarded."
        case .untrustedDownload(let url): "Can’t download from \(url): the location isn’t trusted."
        }
    }
}

/// Discovers, installs and resolves language servers.
public actor ServerManager {
    public static var defaultInstallRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Fien/servers", directoryHint: .isDirectory)
    }

    public let installRoot: URL
    public private(set) var registry: [ServerDefinition]
    public private(set) var customPaths: [String: String]

    private let baseSearchPath: [String]?
    private let useLoginShellPath: Bool
    private let useXcrun: Bool
    private var cachedSearchPath: [String]?
    private var searchPathTask: Task<[String], Never>?
    /// Login-shell PATH lookup; replaceable in tests (counts spawns, avoids a real shell).
    let loginShellPathProvider: @Sendable () async -> [String]?
    private var xcrunCache: [String: URL?] = [:]
    private var installing: [String: String] = [:]
    private var failures: [String: String] = [:]
    private var subscribers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var changeCallback: (@Sendable () -> Void)?
    /// language id → resolved server (PATH scans are expensive; invalidated on any config change).
    private var resolutionCache: [String: (server: ResolvedServer, at: ContinuousClock.Instant)] = [:]
    /// Positive resolutions are re-scanned after this long, so newly installed preferred servers are found.
    public var resolutionTTL: Duration = .seconds(300)
    /// language id → when we last found no server (re-checked after `negativeResolutionTTL`).
    private var negativeResolutionCache: [String: ContinuousClock.Instant] = [:]
    public var negativeResolutionTTL: Duration = .seconds(30)
    /// Number of uncached resolutions performed (for tests).
    public private(set) var resolutionScans = 0
    private let urlSession: URLSession

    /// - Parameters:
    ///   - searchPath: if non-nil, replaces the discovered PATH entirely (used by tests).
    ///   - useLoginShellPath: query the user's login shell for its PATH (once, with a timeout).
    ///   - useXcrun: allow `xcrun --find` for `.system` servers.
    public init(installRoot: URL = ServerManager.defaultInstallRoot, customPaths: [String: String] = [:],
                registry: [ServerDefinition] = ServerRegistry.builtIn, searchPath: [String]? = nil,
                useLoginShellPath: Bool = true, useXcrun: Bool = true, urlSession: URLSession = .shared,
                loginShellPath: (@Sendable () async -> [String]?)? = nil) {
        self.loginShellPathProvider = loginShellPath ?? { await ServerManager.loginShellPath() }
        self.installRoot = installRoot
        self.customPaths = customPaths
        self.registry = registry
        self.baseSearchPath = searchPath
        self.useLoginShellPath = useLoginShellPath
        self.useXcrun = useXcrun
        self.urlSession = urlSession
    }

    // MARK: Configuration & observation

    public func setCustomPaths(_ paths: [String: String]) {
        guard paths != customPaths else { return }
        customPaths = paths
        invalidateResolutions()
        notifyChange()
    }

    public func setRegistry(_ registry: [ServerDefinition]) {
        self.registry = registry
        invalidateResolutions()
        notifyChange()
    }

    /// Drops cached language → server resolutions (settings, installs and registry changes call this).
    public func invalidateResolutions() {
        resolutionCache.removeAll()
        negativeResolutionCache.removeAll()
    }

    /// A stream that yields whenever any server's status may have changed.
    public func statusUpdates() -> AsyncStream<Void> {
        let (stream, cont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = cont
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    /// Alternative to `statusUpdates()` for callback-style observers.
    public func setChangeHandler(_ handler: (@Sendable () -> Void)?) { changeCallback = handler }

    private func removeSubscriber(_ id: UUID) { subscribers[id] = nil }

    private func notifyChange() {
        for c in subscribers.values { c.yield() }
        changeCallback?()
    }

    // MARK: PATH

    /// The augmented search path: base PATH, login-shell PATH, and common tool locations.
    ///
    /// Only absolute directories are kept: servers run with the project folder as their working
    /// directory, so a relative entry (`.`, `./node_modules/.bin`, `bin`, or an empty entry, which
    /// means `.`) would let a cloned repository supply its own binaries for us to execute.
    /// Concurrent callers share one in-flight lookup, so only one login shell is spawned.
    public func searchPath() async -> [String] {
        if let cachedSearchPath { return cachedSearchPath }
        if let searchPathTask { return await searchPathTask.value }
        let base = baseSearchPath
        let useShell = useLoginShellPath
        let shellLookup = loginShellPathProvider
        let task = Task<[String], Never> {
            var dirs: [String]
            if let base {
                dirs = base
            } else {
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":",
                                                                                   omittingEmptySubsequences: false)
                    .map(String.init)
                if useShell, let shellPath = await shellLookup() {
                    dirs = shellPath + dirs
                }
                dirs += ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/go/bin",
                         "\(home)/.cargo/bin", "\(home)/.bun/bin", "\(home)/.volta/bin", "/usr/bin", "/bin",
                         "/usr/sbin", "/sbin"]
            }
            return Self.sanitizedSearchPath(dirs)
        }
        searchPathTask = task
        let dirs = await task.value
        cachedSearchPath = dirs
        searchPathTask = nil
        return dirs
    }

    /// Drops empty and non-absolute entries (see `searchPath()`) and duplicates, preserving order.
    static func sanitizedSearchPath(_ dirs: [String]) -> [String] {
        var seen = Set<String>()
        return dirs.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    /// Environment for launched servers and installers.
    public func environment() async -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var dirs = await searchPath()
        for sys in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !dirs.contains(sys) { dirs.append(sys) }
        env["PATH"] = dirs.joined(separator: ":")
        return env
    }

    static func loginShellPath() async -> [String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let marker = "__FIEN_PATH__"
        guard let out = try? await ProcessRunner.run(
            URL(fileURLWithPath: shell), ["-l", "-i", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""],
            timeout: .seconds(4)), !out.timedOut else { return nil }
        let parts = out.stdout.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        // Keep empty entries here so `sanitizedSearchPath` sees (and drops) them explicitly.
        return parts[1].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    }

    /// Finds an executable by name on the augmented PATH.
    public func which(_ name: String) async -> URL? {
        for dir in await searchPath() {
            let url = URL(fileURLWithPath: dir).appending(path: name)
            if Self.isExecutable(url) { return url }
        }
        return nil
    }

    static func isExecutable(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    private func xcrunFind(_ name: String) async -> URL? {
        guard useXcrun else { return nil }
        if let cached = xcrunCache[name] { return cached }
        var found: URL?
        if let out = try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["--find", name],
                                                   timeout: .seconds(10)),
           out.status == 0 {
            let path = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, Self.isExecutable(URL(fileURLWithPath: path)) { found = URL(fileURLWithPath: path) }
        }
        xcrunCache[name] = found
        return found
    }

    // MARK: Discovery

    public func definition(id: String) -> ServerDefinition? { registry.first { $0.id == id } }

    /// Directory where Fien installs this server.
    public func installDirectory(for def: ServerDefinition) -> URL {
        installRoot.appending(path: def.installDirectoryName, directoryHint: .isDirectory)
    }

    /// Locates a server's executable: custom path → Fien-installed → PATH → xcrun.
    public func locate(_ def: ServerDefinition) async -> (URL, ServerSource)? {
        if let custom = customPaths[def.id], !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            if expanded.contains("/") {
                let url = URL(fileURLWithPath: expanded)
                if Self.isExecutable(url) { return (url, .custom) }
            } else if let url = await which(expanded) {
                return (url, .custom)
            }
        }
        if let rel = def.installedExecutableRelativePath {
            let dir = installDirectory(for: def)
            let url = dir.appending(path: rel)
            if Self.isExecutable(url), !(def.installGroup != nil && uninstalledMembers(in: dir).contains(def.id)) {
                return (url, .fien)
            }
        }
        for name in def.executableNames {
            if let url = await which(name) { return (url, .path) }
        }
        if case .system = def.install {
            for name in def.executableNames {
                if let url = await xcrunFind(name) { return (url, .system) }
            }
        }
        return nil
    }

    public func status(of id: String) async -> ServerStatus {
        guard let def = definition(id: id) else { return .failed("Unknown server \(id)") }
        if let progress = installing[id] { return .installing(progress: progress) }
        if let (url, source) = await locate(def) { return .installed(path: url, source: source) }
        if let failure = failures[id] { return .failed(failure) }
        return .notInstalled
    }

    public func allStatuses() async -> [ServerStatusEntry] {
        var out: [ServerStatusEntry] = []
        for def in registry { out.append(ServerStatusEntry(definition: def, status: await status(of: def.id))) }
        return out
    }

    /// Servers that can handle a language (preferred first, then fallbacks), in registry order.
    public func candidates(languageId: String) -> [ServerDefinition] {
        registry.filter { $0.languages.contains(languageId) } + registry.filter { $0.fallbackLanguages.contains(languageId) }
    }

    /// The first available server for a language.
    /// Cached: PATH is scanned only on the first lookup per language (or after invalidation).
    public func resolve(languageId: String) async -> ResolvedServer? {
        if let cached = resolutionCache[languageId] {
            if ContinuousClock.now - cached.at < resolutionTTL, Self.isExecutable(cached.server.executableURL) {
                return cached.server
            }
            resolutionCache[languageId] = nil
        }
        if let miss = negativeResolutionCache[languageId], ContinuousClock.now - miss < negativeResolutionTTL {
            return nil
        }
        resolutionScans += 1
        for def in candidates(languageId: languageId) {
            if let r = await resolve(definition: def) {
                resolutionCache[languageId] = (r, .now)
                negativeResolutionCache[languageId] = nil
                return r
            }
        }
        negativeResolutionCache[languageId] = .now
        return nil
    }

    public func resolve(id: String) async -> ResolvedServer? {
        guard let def = definition(id: id) else { return nil }
        return await resolve(definition: def)
    }

    private func resolve(definition def: ServerDefinition) async -> ResolvedServer? {
        guard let (url, source) = await locate(def) else { return nil }
        return ResolvedServer(definition: def, executableURL: url, arguments: def.arguments,
                              environment: await environment(), source: source,
                              initializationOptions: await initializationOptions(for: def, executable: url))
    }

    private func initializationOptions(for def: ServerDefinition, executable: URL) async -> JSONValue? {
        guard def.id == "typescript-language-server" else { return def.initializationOptions }
        var opts = def.initializationOptions?.objectValue ?? [:]
        guard opts["tsserver"]?["path"] == nil, let lib = await typescriptLibDirectory(near: executable) else {
            return opts.isEmpty ? nil : .object(opts)
        }
        var ts = opts["tsserver"]?.objectValue ?? [:]
        ts["path"] = .string(lib.appending(path: "tsserver.js").path)
        opts["tsserver"] = .object(ts)
        return .object(opts)
    }

    /// Finds a `typescript/lib` directory usable as a fallback when the workspace has none:
    /// next to the server's own package (global npm installs), or the `tsc` on PATH.
    func typescriptLibDirectory(near executable: URL) async -> URL? {
        let fm = FileManager.default
        func check(_ lib: URL) -> URL? {
            fm.fileExists(atPath: lib.appending(path: "tsserver.js").path) ? lib : nil
        }
        // .../node_modules/typescript-language-server/lib/cli.mjs -> .../node_modules
        var dir = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<4 {
            if dir.lastPathComponent == "node_modules", let lib = check(dir.appending(path: "typescript/lib")) {
                return lib
            }
            if let lib = check(dir.appending(path: "node_modules/typescript/lib")) { return lib }
            dir.deleteLastPathComponent()
        }
        if let tsc = await which("tsc") {
            // .../typescript/bin/tsc -> .../typescript/lib
            let lib = tsc.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "lib")
            return check(lib)
        }
        return nil
    }

    // MARK: Install

    public func install(id: String, onProgress: @escaping @Sendable (String) -> Void = { _ in }) async throws {
        guard let def = definition(id: id) else { throw ServerManagerError.unknownServer(id) }
        switch def.install {
        case .system(let hint): throw ServerManagerError.manualInstallRequired(hint)
        case .brew(let formula):
            throw ServerManagerError.manualInstallRequired("Install with Homebrew: brew install \(formula)")
        default: break
        }
        guard installing[id] == nil else { throw ServerManagerError.alreadyInstalling(id) }
        installing[id] = "Starting…"
        failures[id] = nil
        notifyChange()

        let report: @Sendable (String) -> Void = { [weak self] line in
            onProgress(line)
            Task { await self?.setProgress(id, line) }
        }
        do {
            try await performInstall(def, report: report)
            installing[id] = nil
            invalidateResolutions()
            notifyChange()
        } catch {
            installing[id] = nil
            failures[id] = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            notifyChange()
            throw error
        }
    }

    private func setProgress(_ id: String, _ line: String) {
        guard installing[id] != nil else { return }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        installing[id] = trimmed
        notifyChange()
    }

    /// Marker in a shared install directory listing members the user uninstalled.
    static let uninstalledMarker = ".fien-uninstalled"

    /// Definitions sharing `def`'s install directory (e.g. the vscode-langservers-extracted trio).
    private func installGroupMembers(of def: ServerDefinition) -> [ServerDefinition] {
        registry.filter { $0.installDirectoryName == def.installDirectoryName }
    }

    private func uninstalledMembers(in dir: URL) -> Set<String> {
        guard let text = try? String(contentsOf: dir.appending(path: Self.uninstalledMarker), encoding: .utf8)
        else { return [] }
        return Set(text.split(whereSeparator: \.isNewline).map(String.init))
    }

    private func writeUninstalledMembers(_ ids: Set<String>, in dir: URL) throws {
        let url = dir.appending(path: Self.uninstalledMarker)
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try Data(ids.sorted().joined(separator: "\n").utf8).write(to: url)
        }
    }

    /// Uninstalls a Fien-installed server. For a shared install (several servers from one package),
    /// the files are only removed once every member has been uninstalled; until then the member is
    /// just marked uninstalled so the others keep working.
    public func uninstall(id: String) async throws {
        guard let def = definition(id: id) else { throw ServerManagerError.unknownServer(id) }
        let dir = installDirectory(for: def)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            let members = Set(installGroupMembers(of: def).map(\.id))
            var removed = uninstalledMembers(in: dir)
            removed.insert(id)
            if members.count <= 1 || members.isSubset(of: removed) {
                try fm.removeItem(at: dir)
            } else {
                try writeUninstalledMembers(removed.intersection(members), in: dir)
            }
        }
        invalidateResolutions()
        failures[id] = nil
        notifyChange()
    }

    private func performInstall(_ def: ServerDefinition, report: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: installRoot, withIntermediateDirectories: true)
        let staging = installRoot.appending(path: ".staging-\(def.installDirectoryName)-\(UUID().uuidString)",
                                            directoryHint: .isDirectory)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let env = await environment()

        switch def.install {
        case .npm(let packages, _):
            guard let npm = await which("npm") else {
                throw ServerManagerError.missingTool(
                    tool: "npm", hint: "Install Node.js (https://nodejs.org or `brew install node`), then try again.")
            }
            report("Running npm install \(packages.joined(separator: " "))…")
            try await runChecked(npm, ["install", "--prefix", staging.path, "--no-audit", "--no-fund",
                                       "--loglevel", "error"] + packages, env: env, cwd: staging, report: report)
        case .goInstall(let module, _):
            guard let go = await which("go") else {
                throw ServerManagerError.missingTool(
                    tool: "go", hint: "Install Go (https://go.dev/dl or `brew install go`), then try again.")
            }
            var goEnv = env
            goEnv["GOBIN"] = staging.appending(path: "bin").path
            report("Running go install \(module)…")
            try await runChecked(go, ["install", module], env: goEnv, cwd: staging, report: report)
        case .githubRelease(let repo, let pattern, let archive, _):
            try await installGitHubRelease(def, repo: repo, pattern: pattern, archive: archive, into: staging,
                                           report: report)
        case .system, .brew:
            return
        }

        guard let rel = def.installedExecutableRelativePath else { return }
        let bin = staging.appending(path: rel)
        guard fm.fileExists(atPath: bin.path) else { throw ServerManagerError.binaryMissingAfterInstall(rel) }
        let resolvedBin = bin.resolvingSymlinksInPath()
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolvedBin.path)
        // Downloads made by this (quarantine-aware) app are tagged com.apple.quarantine, and
        // Gatekeeper refuses to exec a quarantined, un-notarized CLI binary spawned without a UI.
        // We only get here after the install succeeded: for GitHub releases that means the asset
        // came over https from GitHub and its SHA-256 matched the published digest when one exists
        // (`installGitHubRelease` throws and deletes the file on mismatch). npm/go output is written
        // by those tools and is not quarantined in practice; the call is a no-op then.
        _ = removexattr(resolvedBin.path, "com.apple.quarantine", 0)

        let final = installDirectory(for: def)
        if def.installGroup != nil {
            // Reinstalling one member of a shared install keeps the others' uninstalled state.
            var removed = uninstalledMembers(in: final)
            removed.remove(def.id)
            try writeUninstalledMembers(removed, in: staging)
        }
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: staging, to: final)
        report("Installed \(def.name)")
    }

    private func runChecked(_ exe: URL, _ args: [String], env: [String: String], cwd: URL,
                            report: @escaping @Sendable (String) -> Void) async throws {
        let out = try await ProcessRunner.run(exe, args, environment: env, currentDirectory: cwd,
                                              timeout: .seconds(900), onLine: report)
        guard out.status == 0, !out.timedOut else {
            throw ServerManagerError.commandFailed(command: ([exe.lastPathComponent] + args.prefix(2)).joined(separator: " "),
                                                   status: out.status, output: out.stderr.isEmpty ? out.stdout : out.stderr)
        }
    }

    struct Release: Decodable {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: URL
            /// "sha256:<hex>" on releases published since mid-2025; absent on older ones.
            var digest: String?
        }
        var tag_name: String?
        var assets: [Asset]
    }

    static let logger = Logger(subsystem: "app.fien.FienKit", category: "ServerManager")

    /// Hosts GitHub serves release assets from (the API URL, then its CDN redirect targets).
    static let trustedDownloadHosts: Set<String> = [
        "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
    ]

    static func isTrustedDownloadURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        return trustedDownloadHosts.contains(host)
    }

    /// Lowercase hex SHA-256 of a file, streamed.
    static func sha256Hex(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func isSHA256Hex(_ s: some StringProtocol) -> Bool {
        s.count == 64 && s.allSatisfy(\.isHexDigit)
    }

    /// Parses the GitHub asset `digest` field ("sha256:<hex>").
    static func sha256(fromDigest digest: String?) -> String? {
        guard let digest else { return nil }
        let parts = digest.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "sha256", isSHA256Hex(parts[1]) else { return nil }
        return parts[1].lowercased()
    }

    /// Release assets that may carry checksums for `assetName`, most specific first.
    static func checksumAssetCandidates(for assetName: String, in names: [String]) -> [String] {
        let perAsset = ["\(assetName).sha256", "\(assetName).sha256sum", "\(assetName).sha256.txt"]
        let combined: (String) -> Bool = { n in
            let l = n.lowercased()
            return l == "sha256sums" || (l.hasSuffix(".txt") && (l.contains("checksums") || l.contains("sha256")))
        }
        return names.filter { perAsset.contains($0) } + names.filter { !perAsset.contains($0) && combined($0) }
    }

    /// Finds the SHA-256 for `assetName` in a checksum file: `sha256sum` style lines
    /// ("<hex>  name" / "<hex> *name"), BSD style ("SHA256 (name) = <hex>"), or — only when
    /// `perAsset` — a file holding just the hash.
    static func sha256(forAsset assetName: String, inChecksumFile text: String, perAsset: Bool) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            if line.hasPrefix("SHA256 ("), let close = line.range(of: ") = ") {
                let name = line[line.index(line.startIndex, offsetBy: 8)..<close.lowerBound]
                let hash = line[close.upperBound...]
                if name == assetName, isSHA256Hex(hash) { return hash.lowercased() }
                continue
            }
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let first = fields.first, isSHA256Hex(first) else { continue }
            if fields.count == 2 {
                var name = fields[1].trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("*") { name.removeFirst() }
                if name.hasPrefix("./") { name.removeFirst(2) }
                if name == assetName || (perAsset && lines.count == 1) { return first.lowercased() }
            } else if perAsset && lines.count == 1 {
                return first.lowercased()
            }
        }
        return nil
    }

    /// The expected SHA-256 for `asset`: its API `digest`, else a published checksums asset.
    /// Returns nil (unverifiable) when the release publishes neither.
    private func expectedSHA256(for asset: Release.Asset, in release: Release,
                                report: @escaping @Sendable (String) -> Void) async throws -> (hex: String, source: String)? {
        if let hex = Self.sha256(fromDigest: asset.digest) { return (hex, "GitHub asset digest") }
        let names = release.assets.map(\.name)
        for name in Self.checksumAssetCandidates(for: asset.name, in: names) {
            guard let sumAsset = release.assets.first(where: { $0.name == name }) else { continue }
            guard Self.isTrustedDownloadURL(sumAsset.browser_download_url) else {
                throw ServerManagerError.untrustedDownload(sumAsset.browser_download_url.absoluteString)
            }
            report("Fetching \(name)…")
            var req = URLRequest(url: sumAsset.browser_download_url)
            req.setValue("Fien", forHTTPHeaderField: "User-Agent")
            let data: Data
            do {
                let (d, resp) = try await urlSession.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                    throw ServerManagerError.network("HTTP \(http.statusCode) downloading \(name)")
                }
                guard Self.isTrustedDownloadURL(resp.url ?? req.url) else {
                    throw ServerManagerError.untrustedDownload((resp.url ?? req.url)?.absoluteString ?? name)
                }
                data = d
            } catch let e as ServerManagerError {
                throw e
            } catch {
                throw ServerManagerError.network(error.localizedDescription)
            }
            let perAsset = name.hasPrefix(asset.name)
            if let hex = Self.sha256(forAsset: asset.name, inChecksumFile: String(decoding: data, as: UTF8.self),
                                     perAsset: perAsset) {
                return (hex, name)
            }
        }
        return nil
    }

    private func installGitHubRelease(_ def: ServerDefinition, repo: String, pattern: String,
                                      archive: InstallMethod.Archive, into dir: URL,
                                      report: @escaping @Sendable (String) -> Void) async throws {
        report("Querying latest release of \(repo)…")
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Fien", forHTTPHeaderField: "User-Agent")
        let release: Release
        do {
            let (data, resp) = try await urlSession.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                throw ServerManagerError.network("GitHub API returned HTTP \(http.statusCode)")
            }
            release = try JSONDecoder().decode(Release.self, from: data)
        } catch let e as ServerManagerError {
            throw e
        } catch {
            throw ServerManagerError.network(error.localizedDescription)
        }
        let expanded = ServerRegistry.expandAssetPattern(pattern)
        guard let asset = release.assets.first(where: { ServerRegistry.assetMatches($0.name, pattern: expanded) }) else {
            throw ServerManagerError.assetNotFound(pattern: expanded, available: release.assets.map(\.name))
        }
        guard Self.isTrustedDownloadURL(asset.browser_download_url) else {
            throw ServerManagerError.untrustedDownload(asset.browser_download_url.absoluteString)
        }
        let expected = try await expectedSHA256(for: asset, in: release, report: report)
        report("Downloading \(asset.name) \(release.tag_name ?? "")…")
        let tmp: URL
        do {
            var dl = URLRequest(url: asset.browser_download_url)
            dl.setValue("Fien", forHTTPHeaderField: "User-Agent")
            let (file, resp) = try await urlSession.download(for: dl)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                try? FileManager.default.removeItem(at: file)
                throw ServerManagerError.network("HTTP \(http.statusCode) downloading \(asset.name)")
            }
            // Redirects are followed by URLSession; make sure we ended up on GitHub's CDN.
            guard Self.isTrustedDownloadURL(resp.url ?? dl.url) else {
                try? FileManager.default.removeItem(at: file)
                throw ServerManagerError.untrustedDownload((resp.url ?? dl.url)?.absoluteString ?? asset.name)
            }
            tmp = file
        } catch let e as ServerManagerError {
            throw e
        } catch {
            throw ServerManagerError.network(error.localizedDescription)
        }
        let fm = FileManager.default
        if let expected {
            let actual: String
            do { actual = try Self.sha256Hex(of: tmp) } catch {
                try? fm.removeItem(at: tmp)
                throw error
            }
            guard actual == expected.hex else {
                try? fm.removeItem(at: tmp)
                Self.logger.error("SHA-256 mismatch for \(asset.name, privacy: .public) (\(expected.source, privacy: .public))")
                throw ServerManagerError.checksumMismatch(asset: asset.name, expected: expected.hex, actual: actual)
            }
            report("Verified SHA-256 of \(asset.name) (\(expected.source))")
        } else {
            let msg = "Warning: \(repo) publishes no checksum for \(asset.name); installed unverified (https from GitHub only)."
            Self.logger.warning("\(msg, privacy: .public)")
            report(msg)
        }
        let downloaded = dir.appending(path: asset.name)
        try fm.moveItem(at: tmp, to: downloaded)
        let binRel = def.installedExecutableRelativePath ?? asset.name
        let target = dir.appending(path: binRel)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        report("Extracting…")
        try await Self.extract(downloaded, archive: archive, into: dir, target: target, report: report)
        if let tag = release.tag_name {
            try? Data(tag.utf8).write(to: dir.appending(path: ".fien-version"))
        }
    }

    /// Decompresses a downloaded asset. Exposed internally for tests.
    static func extract(_ file: URL, archive: InstallMethod.Archive, into dir: URL, target: URL,
                        report: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        func run(_ tool: String, _ args: [String]) async throws {
            let out = try await ProcessRunner.run(URL(fileURLWithPath: tool), args, currentDirectory: dir,
                                                  timeout: .seconds(300), onLine: report)
            guard out.status == 0 else {
                throw ServerManagerError.commandFailed(command: tool, status: out.status, output: out.stderr)
            }
        }
        switch archive {
        case .gz:
            let gz = URL(fileURLWithPath: target.path + ".gz")
            if gz.path != file.path {
                if fm.fileExists(atPath: gz.path) { try fm.removeItem(at: gz) }
                try fm.moveItem(at: file, to: gz)
            }
            try await run("/usr/bin/gunzip", ["-f", gz.path])
        case .zip:
            try await run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path])
            try? fm.removeItem(at: file)
        case .tarGz:
            try await run("/usr/bin/tar", ["-xzf", file.path, "-C", dir.path])
            try? fm.removeItem(at: file)
        case .none:
            if file.path != target.path {
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: file, to: target)
            }
        }
    }
}
