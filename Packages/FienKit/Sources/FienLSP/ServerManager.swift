import Foundation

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

    public var errorDescription: String? {
        switch self {
        case .unknownServer(let id): "Unknown language server “\(id)”."
        case .manualInstallRequired(let hint): hint
        case .missingTool(let tool, let hint): "\(tool) was not found. \(hint)"
        case .alreadyInstalling(let id): "\(id) is already being installed."
        case .commandFailed(let cmd, let status, let output):
            "\(cmd) failed (exit \(status)).\n\(output.suffix(2000))"
        case .assetNotFound(let pattern, let available):
            "No release asset matches “\(pattern)”. Available: \(available.joined(separator: ", "))"
        case .network(let m): "Download failed: \(m)"
        case .binaryMissingAfterInstall(let p): "Installation finished but \(p) was not found."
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
                useLoginShellPath: Bool = true, useXcrun: Bool = true, urlSession: URLSession = .shared) {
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
    public func searchPath() async -> [String] {
        if let cachedSearchPath { return cachedSearchPath }
        var dirs: [String]
        if let baseSearchPath {
            dirs = baseSearchPath
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            if useLoginShellPath, let shellPath = await Self.loginShellPath() {
                dirs = shellPath + dirs
            }
            dirs += ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/go/bin",
                     "\(home)/.cargo/bin", "\(home)/.bun/bin", "\(home)/.volta/bin", "/usr/bin", "/bin",
                     "/usr/sbin", "/sbin"]
        }
        var seen = Set<String>()
        dirs = dirs.filter { !$0.isEmpty && seen.insert($0).inserted }
        cachedSearchPath = dirs
        return dirs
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
        return parts[1].split(separator: ":").map(String.init)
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
            let url = installDirectory(for: def).appending(path: rel)
            if Self.isExecutable(url) { return (url, .fien) }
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

    public func uninstall(id: String) async throws {
        guard let def = definition(id: id) else { throw ServerManagerError.unknownServer(id) }
        let dir = installDirectory(for: def)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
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
        _ = removexattr(resolvedBin.path, "com.apple.quarantine", 0)

        let final = installDirectory(for: def)
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: staging, to: final)
        report("Installed \(def.name).")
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

    private struct Release: Decodable {
        struct Asset: Decodable {
            var name: String
            var browser_download_url: URL
        }
        var tag_name: String?
        var assets: [Asset]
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
        report("Downloading \(asset.name) \(release.tag_name ?? "")…")
        let tmp: URL
        do {
            var dl = URLRequest(url: asset.browser_download_url)
            dl.setValue("Fien", forHTTPHeaderField: "User-Agent")
            let (file, resp) = try await urlSession.download(for: dl)
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                throw ServerManagerError.network("HTTP \(http.statusCode) downloading \(asset.name)")
            }
            tmp = file
        } catch let e as ServerManagerError {
            throw e
        } catch {
            throw ServerManagerError.network(error.localizedDescription)
        }
        let fm = FileManager.default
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
