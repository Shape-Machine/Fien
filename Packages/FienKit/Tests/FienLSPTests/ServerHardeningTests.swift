import CryptoKit
import Foundation
import Testing
@testable import FienLSP

/// Serves canned responses for exact URLs (no real network). Each test uses unique URLs.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        var status: Int = 200
        var body: Data
        /// Reported response URL (simulates where redirects ended up).
        var finalURL: URL?
    }
    nonisolated(unsafe) private static var stubs: [String: Stub] = [:]
    private static let lock = NSLock()

    static func set(_ url: String, _ stub: Stub) { lock.lock(); stubs[url] = stub; lock.unlock() }
    static func stub(for url: URL?) -> Stub? {
        lock.lock(); defer { lock.unlock() }
        return url.flatMap { stubs[$0.absoluteString] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let stub = Self.stub(for: request.url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let resp = HTTPURLResponse(url: stub.finalURL ?? request.url!, statusCode: stub.status, httpVersion: nil,
                                   headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func session() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }
}

func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

@Suite(.timeLimit(.minutes(1)))
struct GitHubReleaseVerificationTests {
    let binary = Data("#!/bin/sh\necho verified-tool\n".utf8)

    /// A registry with one GitHub-release server under a unique repo, plus stubbed API/asset URLs.
    func setUp(digest: String?, extraAssets: [(name: String, body: Data)] = [],
               downloadHost: String = "github.com", finalURL: URL? = nil, assetBody: Data? = nil)
        throws -> (ServerManager, URL, String) {
        let repo = "o/tool-\(UUID().uuidString.prefix(8))"
        let assetName = "tool-darwin"
        let base = "https://\(downloadHost)/\(repo)/releases/download/v1"
        var assets: [[String: Any]] = [["name": assetName, "browser_download_url": "\(base)/\(assetName)"]]
        if let digest { assets[0]["digest"] = digest }
        StubURLProtocol.set("\(base)/\(assetName)", .init(body: assetBody ?? binary, finalURL: finalURL))
        for extra in extraAssets {
            assets.append(["name": extra.name, "browser_download_url": "\(base)/\(extra.name)"])
            StubURLProtocol.set("\(base)/\(extra.name)", .init(body: extra.body))
        }
        let release = try JSONSerialization.data(withJSONObject: ["tag_name": "v1", "assets": assets])
        StubURLProtocol.set("https://api.github.com/repos/\(repo)/releases/latest", .init(body: release))
        let def = ServerDefinition(id: "tool", name: "Tool", languages: ["tl"], executableNames: ["tool-ls"],
                                   install: .githubRelease(repo: repo, assetPattern: assetName, archive: .none,
                                                           binaryPathInArchive: nil))
        let root = try makeTempDir("fien-gh")
        let m = ServerManager(installRoot: root, registry: [def], searchPath: [root.appending(path: "nobin").path],
                              useLoginShellPath: false, useXcrun: false, urlSession: StubURLProtocol.session())
        return (m, root, assetName)
    }

    func noStaging(_ root: URL) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".staging") }
    }

    @Test func installsWhenAssetDigestMatches() async throws {
        let (m, root, _) = try setUp(digest: "sha256:\(sha256Hex(binary))")
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = LockedLines()
        try await m.install(id: "tool") { lines.append($0) }
        let exe = root.appending(path: "tool/tool-ls")
        #expect(await m.status(of: "tool") == .installed(path: exe, source: .fien))
        #expect(try Data(contentsOf: exe) == binary)
        #expect(lines.all.contains { $0.contains("Verified SHA-256") })
    }

    @Test func mismatchedDigestAbortsAndDeletesDownload() async throws {
        let (m, root, _) = try setUp(digest: "sha256:\(String(repeating: "0", count: 64))")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try await m.install(id: "tool")
            Issue.record("expected checksum mismatch")
        } catch let ServerManagerError.checksumMismatch(asset, _, actual) {
            #expect(asset == "tool-darwin")
            #expect(actual == sha256Hex(binary))
        }
        #expect(await m.status(of: "tool") != .installed(path: root.appending(path: "tool/tool-ls"), source: .fien))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "tool").path))
        #expect(try noStaging(root))
    }

    @Test func fallsBackToChecksumsAsset() async throws {
        let good = "\(sha256Hex(binary))  tool-darwin\n\(String(repeating: "a", count: 64))  other\n"
        let (m, root, _) = try setUp(digest: nil, extraAssets: [("checksums.txt", Data(good.utf8))])
        defer { try? FileManager.default.removeItem(at: root) }
        try await m.install(id: "tool")
        #expect(await m.status(of: "tool").isInstalled)

        let bad = "\(String(repeating: "b", count: 64)) *tool-darwin\n"
        let (m2, root2, _) = try setUp(digest: nil, extraAssets: [("tool-darwin.sha256", Data(bad.utf8))])
        defer { try? FileManager.default.removeItem(at: root2) }
        await #expect(throws: ServerManagerError.self) { try await m2.install(id: "tool") }
        #expect(!FileManager.default.fileExists(atPath: root2.appending(path: "tool").path))
    }

    @Test func unverifiedInstallIsAllowedFromGitHubAndLogged() async throws {
        let (m, root, _) = try setUp(digest: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = LockedLines()
        try await m.install(id: "tool") { lines.append($0) }
        #expect(await m.status(of: "tool").isInstalled)
        #expect(lines.all.contains { $0.contains("unverified") })
    }

    @Test func rejectsNonGitHubOrInsecureDownloads() async throws {
        let (m, root, _) = try setUp(digest: nil, downloadHost: "evil.example.com")
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: ServerManagerError.self) { try await m.install(id: "tool") }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "tool").path))

        // Redirected off GitHub's CDN.
        let (m2, root2, _) = try setUp(digest: nil, finalURL: URL(string: "https://evil.example.com/x"))
        defer { try? FileManager.default.removeItem(at: root2) }
        await #expect(throws: ServerManagerError.self) { try await m2.install(id: "tool") }
        #expect(!FileManager.default.fileExists(atPath: root2.appending(path: "tool").path))

        #expect(ServerManager.isTrustedDownloadURL(URL(string: "https://objects.githubusercontent.com/a")))
        #expect(!ServerManager.isTrustedDownloadURL(URL(string: "http://github.com/a")))
        #expect(!ServerManager.isTrustedDownloadURL(URL(string: "https://github.com.evil.io/a")))
    }

    @Test func checksumParsing() {
        let h = String(repeating: "c", count: 64)
        #expect(ServerManager.sha256(fromDigest: "sha256:\(h.uppercased())") == h)
        #expect(ServerManager.sha256(fromDigest: "md5:abc") == nil)
        #expect(ServerManager.sha256(fromDigest: nil) == nil)
        #expect(ServerManager.sha256(forAsset: "a.gz", inChecksumFile: "\(h)  ./a.gz\n", perAsset: false) == h)
        #expect(ServerManager.sha256(forAsset: "a.gz", inChecksumFile: "SHA256 (a.gz) = \(h)\n", perAsset: false) == h)
        #expect(ServerManager.sha256(forAsset: "a.gz", inChecksumFile: "\(h)\n", perAsset: true) == h)
        #expect(ServerManager.sha256(forAsset: "a.gz", inChecksumFile: "\(h)\n", perAsset: false) == nil)
        #expect(ServerManager.sha256(forAsset: "a.gz", inChecksumFile: "\(h)  b.gz\n\(h)  c.gz", perAsset: false) == nil)
        #expect(ServerManager.checksumAssetCandidates(for: "a.gz", in: ["a.gz", "SHA256SUMS", "x_checksums.txt", "a.gz.sha256"])
            == ["a.gz.sha256", "SHA256SUMS", "x_checksums.txt"])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ServerPathHardeningTests {
    @Test func relativeAndEmptyPathEntriesAreDropped() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        try makeFakeExecutable(at: bin.appending(path: "good-ls"))
        // A "cloned repo" with its own binary, reachable only via relative entries from cwd.
        let m = ServerManager(installRoot: tmp, registry: [],
                              searchPath: [".", "", "./node_modules/.bin", "node_modules/.bin", "~/bin", bin.path, bin.path],
                              useLoginShellPath: false, useXcrun: false)
        #expect(await m.searchPath() == [bin.path])
        #expect(await m.environment()["PATH"]?.split(separator: ":", omittingEmptySubsequences: false)
            .allSatisfy { $0.hasPrefix("/") } == true)
        #expect(ServerManager.sanitizedSearchPath(["", ".", "/a", "a/b", "/a", "/b"]) == ["/a", "/b"])
    }

    @Test func loginShellPathIsSanitizedAndLookedUpOnce() async throws {
        let calls = Box<Int>(0)
        let m = ServerManager(installRoot: try makeTempDir(), registry: [], useLoginShellPath: true, useXcrun: false,
                              loginShellPath: {
                                  calls.mutate { $0 += 1 }
                                  try? await Task.sleep(for: .milliseconds(100))
                                  return ["./node_modules/.bin", "", ".", "/fien/test/shellbin"]
                              })
        async let a = m.searchPath()
        async let b = m.searchPath()
        async let c = m.environment()
        let (pa, pb, env) = await (a, b, c)
        #expect(calls.value == 1)
        #expect(pa == pb)
        #expect(pa.first == "/fien/test/shellbin")
        #expect(pa.allSatisfy { $0.hasPrefix("/") })
        #expect(env["PATH"]?.split(separator: ":", omittingEmptySubsequences: false).allSatisfy { $0.hasPrefix("/") } == true)
        _ = await m.searchPath()
        #expect(calls.value == 1)
    }
}

@Suite struct SharedInstallUninstallTests {
    @Test func uninstallingOneMemberKeepsTheOthers() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let defs = ["html", "css", "json"].map { n in
            ServerDefinition(id: "\(n)-ls", name: n, languages: [n], executableNames: ["\(n)-ls"],
                             install: .npm(packages: ["extracted"], binName: "\(n)-ls"), installGroup: "extracted")
        }
        let root = tmp.appending(path: "servers")
        for d in defs { try makeFakeExecutable(at: root.appending(path: "extracted/node_modules/.bin/\(d.id)")) }
        let m = ServerManager(installRoot: root, registry: defs, searchPath: [tmp.appending(path: "nobin").path],
                              useLoginShellPath: false, useXcrun: false)
        try await m.uninstall(id: "html-ls")
        #expect(await m.status(of: "html-ls") == .notInstalled)
        #expect(await m.status(of: "css-ls").isInstalled)
        #expect(await m.status(of: "json-ls").isInstalled)
        try await m.uninstall(id: "css-ls")
        #expect(await m.status(of: "json-ls").isInstalled)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "extracted").path))
        try await m.uninstall(id: "json-ls")
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "extracted").path))
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ProcessRunnerGroupTests {
    func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func readPid(_ url: URL) async -> pid_t? {
        for _ in 0..<200 {
            if let s = try? String(contentsOf: url, encoding: .utf8),
               let p = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return p }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    @Test func timeoutKillsChildProcessesToo() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let pidFile = tmp.appending(path: "child.pid")
        let start = ContinuousClock.now
        let out = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
                                              ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"],
                                              timeout: .milliseconds(300))
        #expect(out.timedOut)
        #expect(ContinuousClock.now - start < .seconds(5))
        let child = try #require(await readPid(pidFile))
        #expect(await eventually(timeout: .seconds(3)) { !isAlive(child) })
    }

    @Test func cancellationTerminatesTheProcessTree() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let pidFile = tmp.appending(path: "child.pid")
        let task = Task {
            try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
                                        ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"])
        }
        let child = try #require(await readPid(pidFile))
        let start = ContinuousClock.now
        task.cancel()
        _ = try await task.value
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await eventually(timeout: .seconds(3)) { !isAlive(child) })
    }

    @Test func basicRunStillWorks() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"), ["-c", "pwd; echo err >&2; exit 3"],
                                              environment: ["PATH": "/usr/bin:/bin"], currentDirectory: tmp)
        #expect(out.status == 3)
        #expect(out.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/" + tmp.lastPathComponent))
        #expect(out.stderr == "err\n")
        await #expect(throws: (any Error).self) {
            try await ProcessRunner.run(URL(fileURLWithPath: "/nonexistent/tool"), [])
        }
    }
}
