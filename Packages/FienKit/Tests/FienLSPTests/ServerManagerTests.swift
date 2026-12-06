import Foundation
import Testing
@testable import FienLSP

func makeTempDir(_ name: String = "fien-lsp") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@discardableResult
func makeFakeExecutable(at url: URL, script: String = "#!/bin/sh\necho fake\n") throws -> URL {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
}

@Suite struct ServerManagerTests {
    let registry: [ServerDefinition] = [
        ServerDefinition(id: "alpha", name: "Alpha", languages: ["alang"], executableNames: ["alpha-ls"],
                         arguments: ["--stdio"], install: .npm(packages: ["alpha-ls"], binName: "alpha-ls")),
        ServerDefinition(id: "beta", name: "Beta", languages: ["blang"], fallbackLanguages: ["alang"],
                         executableNames: ["beta-ls", "beta"], install: .goInstall(module: "x/beta@latest", binName: "beta-ls")),
        ServerDefinition(id: "gamma", name: "Gamma", languages: ["clang"], executableNames: ["gamma-ls"],
                         install: .system(hint: "Comes with Gamma.app")),
        ServerDefinition(id: "delta", name: "Delta", languages: ["dlang"], executableNames: ["delta-ls"],
                         install: .githubRelease(repo: "o/delta", assetPattern: "delta-{arch}.gz", archive: .gz,
                                                 binaryPathInArchive: nil)),
    ]

    func manager(root: URL, path: [URL], custom: [String: String] = [:]) -> ServerManager {
        ServerManager(installRoot: root, customPaths: custom, registry: registry, searchPath: path.map(\.path),
                      useLoginShellPath: false, useXcrun: false)
    }

    @Test func notInstalledByDefault() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let m = manager(root: tmp.appending(path: "servers"), path: [tmp.appending(path: "bin")])
        #expect(await m.status(of: "alpha") == .notInstalled)
        #expect(await m.resolve(languageId: "alang") == nil)
        #expect(await m.allStatuses().count == 4)
    }

    @Test func discoveryOrder() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        let root = tmp.appending(path: "servers")
        let onPath = try makeFakeExecutable(at: bin.appending(path: "alpha-ls"))
        var m = manager(root: root, path: [bin])
        #expect(await m.status(of: "alpha") == .installed(path: onPath, source: .path))

        // Fien-installed beats PATH.
        let fien = try makeFakeExecutable(at: root.appending(path: "alpha/node_modules/.bin/alpha-ls"))
        #expect(await m.status(of: "alpha") == .installed(path: fien, source: .fien))

        // Custom beats everything.
        let custom = try makeFakeExecutable(at: tmp.appending(path: "custom/my-alpha"))
        m = manager(root: root, path: [bin], custom: ["alpha": custom.path])
        #expect(await m.status(of: "alpha") == .installed(path: custom, source: .custom))

        // Non-executable custom path is ignored.
        let plain = tmp.appending(path: "plain")
        try Data("x".utf8).write(to: plain)
        await m.setCustomPaths(["alpha": plain.path])
        #expect(await m.status(of: "alpha") == .installed(path: fien, source: .fien))
    }

    @Test func secondaryExecutableNameAndFallbackLanguage() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        let beta = try makeFakeExecutable(at: bin.appending(path: "beta"))
        let m = manager(root: tmp.appending(path: "servers"), path: [bin])
        #expect(await m.status(of: "beta") == .installed(path: beta, source: .path))
        // alang: alpha (preferred) missing, beta is a fallback.
        let r = await m.resolve(languageId: "alang")
        #expect(r?.definition.id == "beta")
        #expect(r?.environment["PATH"]?.hasPrefix(bin.path) == true)

        try makeFakeExecutable(at: bin.appending(path: "alpha-ls"))
        // Resolutions are cached; a new install outside Fien is picked up after invalidation (or TTL).
        #expect(await m.resolve(languageId: "alang")?.definition.id == "beta")
        await m.invalidateResolutions()
        let r2 = await m.resolve(languageId: "alang")
        #expect(r2?.definition.id == "alpha")
        #expect(r2?.arguments == ["--stdio"])
    }

    @Test func installErrorsWithoutNetwork() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let m = manager(root: tmp.appending(path: "servers"), path: [tmp.appending(path: "emptybin")])
        await #expect(throws: ServerManagerError.manualInstallRequired("Comes with Gamma.app")) {
            try await m.install(id: "gamma")
        }
        do {
            try await m.install(id: "alpha")
            Issue.record("expected missing npm")
        } catch let ServerManagerError.missingTool(tool, _) {
            #expect(tool == "npm")
        }
        if case .failed = await m.status(of: "alpha") {} else { Issue.record("expected failed status") }
        await #expect(throws: ServerManagerError.unknownServer("nope")) { try await m.install(id: "nope") }
    }

    @Test func npmInstallWithFakeNpm() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        // A fake npm that creates node_modules/.bin/<pkg> under --prefix.
        try makeFakeExecutable(at: bin.appending(path: "npm"), script: """
        #!/bin/sh
        prefix=""
        while [ $# -gt 0 ]; do
          case "$1" in --prefix) prefix="$2"; shift;; esac
          last="$1"; shift
        done
        mkdir -p "$prefix/node_modules/.bin"
        printf '#!/bin/sh\\necho hi\\n' > "$prefix/node_modules/.bin/$last"
        chmod +x "$prefix/node_modules/.bin/$last"
        echo "added 1 package"
        """)
        let root = tmp.appending(path: "servers")
        let m = manager(root: root, path: [bin])
        let updates = await m.statusUpdates()
        let lines = LockedLines()
        try await m.install(id: "alpha") { lines.append($0) }
        #expect(lines.all.contains("added 1 package"))
        let expected = root.appending(path: "alpha/node_modules/.bin/alpha-ls")
        #expect(await m.status(of: "alpha") == .installed(path: expected, source: .fien))
        var it = updates.makeAsyncIterator()
        #expect(await it.next() != nil)
        // No staging leftovers.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".staging") }
        #expect(leftovers.isEmpty)
        try await m.uninstall(id: "alpha")
        #expect(await m.status(of: "alpha") == .notInstalled)
    }

    @Test func extractGzAndPlain() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appending(path: "tool")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: src)
        let gz = tmp.appending(path: "asset-aarch64.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "/usr/bin/gzip -c '\(src.path)' > '\(gz.path)'"]
        try p.run()
        p.waitUntilExit()
        let out = tmp.appending(path: "out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let target = out.appending(path: "delta-ls")
        try await ServerManager.extract(gz, archive: .gz, into: out, target: target, report: { _ in })
        #expect(try String(contentsOf: target, encoding: .utf8) == "#!/bin/sh\necho ok\n")

        let target2 = out.appending(path: "plain-ls")
        try await ServerManager.extract(src, archive: .none, into: out, target: target2, report: { _ in })
        #expect(FileManager.default.fileExists(atPath: target2.path))
    }

    @Test func assetPatterns() {
        #expect(ServerRegistry.expandAssetPattern("rust-analyzer-{arch}-apple-darwin.gz", arch: "aarch64")
            == "rust-analyzer-aarch64-apple-darwin.gz")
        #expect(ServerRegistry.expandAssetPattern("taplo-{os}-{arch}.gz", arch: "x86_64") == "taplo-darwin-x86_64.gz")
        #expect(ServerRegistry.assetMatches("marksman-macos", pattern: "marksman-macos"))
        #expect(!ServerRegistry.assetMatches("marksman-linux", pattern: "marksman-macos"))
        #expect(ServerRegistry.assetMatches("tool-1.2.3-darwin.tar.gz", pattern: "tool-*-darwin.tar.gz"))
        #expect(!ServerRegistry.assetMatches("tool-1.2.3-linux.tar.gz", pattern: "tool-*-darwin.tar.gz"))
    }

    @Test func builtInRegistryIsConsistent() throws {
        let reg = ServerRegistry.builtIn
        #expect(Set(reg.map(\.id)).count == reg.count)
        for lang in ["swift", "typescript", "typescriptreact", "javascript", "javascriptreact", "python", "go", "rust",
                     "html", "css", "json", "yaml", "bash", "c", "cpp", "markdown", "toml"] {
            #expect(reg.contains { $0.languages.contains(lang) || $0.fallbackLanguages.contains(lang) }, "\(lang)")
        }
        let html = try #require(ServerRegistry.definition(id: "vscode-html-language-server"))
        let css = try #require(ServerRegistry.definition(id: "vscode-css-language-server"))
        #expect(html.installDirectoryName == css.installDirectoryName)
        // Codable round trip.
        let data = try JSONEncoder().encode(reg)
        #expect(try JSONDecoder().decode([ServerDefinition].self, from: data) == reg)
    }

    @Test func clangdPreferredForC() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        try makeFakeExecutable(at: bin.appending(path: "sourcekit-lsp"))
        let m = ServerManager(installRoot: tmp, searchPath: [bin.path], useLoginShellPath: false, useXcrun: false)
        #expect(await m.resolve(languageId: "c")?.definition.id == "sourcekit-lsp")
        try makeFakeExecutable(at: bin.appending(path: "clangd"))
        await m.invalidateResolutions()
        #expect(await m.resolve(languageId: "c")?.definition.id == "clangd")
        #expect(await m.resolve(languageId: "swift")?.definition.id == "sourcekit-lsp")
    }
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
