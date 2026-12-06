import Foundation
import Testing
@testable import FienLSP

final class FakeServer: Sendable {
    let id = UUID()
    let log = Box<[String]>([])
    let stopped = Box<Bool>(false)
    func record(_ s: String) { log.mutate { $0.append(s) } }
}

@MainActor
final class FakeHolder: ServerPoolHolder {
    typealias Payload = [String]
    var stops: [ServerPoolStopReason] = []
    var transfers: [(URL, UUID)] = []
    var published: [URL: [String]] = [:]
    func serverPool(_ key: ServerPoolKey, didStop reason: ServerPoolStopReason) { stops.append(reason) }
    func serverPool(_ key: ServerPoolKey, didTransfer uri: URL, to doc: UUID) { transfers.append((uri, doc)) }
    func serverPool(_ key: ServerPoolKey, didPublish payload: [String], for uri: URL) { published[uri] = payload }
}

@Suite struct ServerDocumentBookTests {
    typealias Book = ServerDocumentBook<Int>
    let u = URL(fileURLWithPath: "/p/a.swift")
    let v = URL(fileURLWithPath: "/p/b.swift")

    @Test func refcountsPerURIWithOwnership() {
        var b = Book()
        let a1 = Book.Token(holder: 1, doc: UUID()), b1 = Book.Token(holder: 2, doc: UUID())
        #expect(b.open(u, by: a1) == .sendDidOpen)
        #expect(b.open(u, by: a1) == .duplicate)
        #expect(b.open(u, by: b1) == .alreadyOpen)          // same URI in a second window: no double didOpen
        #expect(b.isOwner(a1, of: u) && !b.isOwner(b1, of: u))
        #expect(b.documentCount == 2)
        #expect(b.close(u, by: a1) == .transfer(to: b1))   // owner leaves: second window takes over
        #expect(b.isOwner(b1, of: u))
        #expect(b.close(u, by: a1) == .notOpen)
        #expect(b.close(u, by: b1) == .sendDidClose)       // last one out sends didClose
        #expect(b.isEmpty)
    }

    @Test func nonOwnerCloseSendsNothingAndRemoveAll() {
        var b = Book()
        let a1 = Book.Token(holder: 1, doc: UUID()), b1 = Book.Token(holder: 2, doc: UUID())
        _ = b.open(u, by: a1); _ = b.open(u, by: b1); _ = b.open(v, by: b1)
        #expect(b.close(u, by: b1) == .stillOpen)
        _ = b.open(u, by: b1)
        let out = b.removeAll(holder: 2)
        #expect(out.count == 2)
        #expect(out.first { $0.uri == v }?.outcome == .sendDidClose)
        #expect(out.first { $0.uri == u }?.outcome == .stillOpen)
        #expect(b.holders() == [1])
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ServerPoolTests {
    let root = URL(fileURLWithPath: "/tmp/proj")
    let uri = URL(fileURLWithPath: "/tmp/proj/a.swift")

    func makePool(grace: Duration = .milliseconds(80)) -> ServerPool<FakeServer, FakeHolder> {
        ServerPool(idleGrace: grace, stopClient: { s in s.record("stop"); s.stopped.value = true })
    }

    func waitUntil(_ timeout: Duration = .seconds(5), _ cond: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return cond()
    }

    @Test func twoHoldersSameRootShareOneStartThenIdleShutdown() async throws {
        let pool = makePool()
        let key = ServerPoolKey(serverID: "s", root: root)
        let w1 = FakeHolder(), w2 = FakeHolder()
        let starts = Box<Int>(0)
        let start: @MainActor () async -> FakeServer? = {
            starts.mutate { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(30))
            return FakeServer()
        }
        async let a = pool.client(for: key, holder: w1, start: start)
        async let b = pool.client(for: key, holder: w2, start: start)
        let (c1, c2) = await (a, b)
        let s = try #require(c1)
        #expect(c1 === c2)
        #expect(starts.value == 1)
        #expect(pool.startCount == 1)

        // Same URI open in both windows: one didOpen, didClose only when both have closed.
        let d1 = UUID(), d2 = UUID()
        #expect(pool.open(uri, doc: d1, key: key, holder: w1) { $0.record("open") })
        #expect(!pool.open(uri, doc: d2, key: key, holder: w2) { $0.record("open") })
        #expect(!pool.isIdleTimerArmed(key))
        pool.close(uri, doc: d1, key: key, holder: w1) { $0.record("close") }
        #expect(w2.transfers.count == 1 && w2.transfers.first?.1 == d2)
        #expect(pool.isOwner(uri, doc: d2, key: key, holder: w2))
        pool.close(uri, doc: d2, key: key, holder: w2) { $0.record("close") }
        await pool.drain(key)
        #expect(s.log.value == ["open", "close", "close"])

        // No documents: stopped after the grace period, both windows told.
        #expect(pool.isIdleTimerArmed(key))
        #expect(!s.stopped.value)
        #expect(await waitUntil { s.stopped.value })
        #expect(w1.stops == [.idle] && w2.stops == [.idle])
        #expect(pool.existingClient(for: key) == nil)
        #expect(pool.stopCount == 1)
    }

    /// Regression: a second caller waiting on an in-flight start must not get a client that was
    /// stopped before it resumed (restart/stop during start).
    @Test func waiterOnInFlightStartDoesNotGetStoppedClient() async throws {
        let pool = makePool(grace: .seconds(30))
        let key = ServerPoolKey(serverID: "s", root: root)
        let w1 = FakeHolder(), w2 = FakeHolder()
        let made = Box<[FakeServer]>([])
        let start: @MainActor () async -> FakeServer? = {
            try? await Task.sleep(for: .milliseconds(60))
            let s = FakeServer()
            made.mutate { $0.append(s) }
            return s
        }
        let a = Task { @MainActor in await pool.client(for: key, holder: w1, start: start) }
        try await Task.sleep(for: .milliseconds(10))
        let b = Task { @MainActor in await pool.client(for: key, holder: w2, start: start) }
        try await Task.sleep(for: .milliseconds(10))
        await pool.restart(key)              // stop while the start is in flight
        let (c1, c2) = await (a.value, b.value)
        #expect(c1 == nil)
        #expect(c2 == nil)
        #expect(pool.startCount == 1)
        #expect(await waitUntil { made.value.first?.stopped.value == true })  // not leaked
        #expect(pool.existingClient(for: key) == nil)

        // A later request starts a fresh, live server.
        let c3 = try #require(await pool.client(for: key, holder: w2, start: start))
        #expect(!c3.stopped.value)
        #expect(pool.existingClient(for: key) === c3)
        await pool.stopAll()
    }

    @Test func reopenWithinGraceCancelsIdleShutdown() async throws {
        let pool = makePool(grace: .milliseconds(100))
        let key = ServerPoolKey(serverID: "s", root: root)
        let w = FakeHolder()
        let s = try #require(await pool.client(for: key, holder: w) { FakeServer() })
        let d = UUID()
        pool.open(uri, doc: d, key: key, holder: w) { _ in }
        pool.close(uri, doc: d, key: key, holder: w) { _ in }
        #expect(pool.isIdleTimerArmed(key))
        try await Task.sleep(for: .milliseconds(40))
        pool.open(uri, doc: d, key: key, holder: w) { _ in }
        #expect(!pool.isIdleTimerArmed(key))
        try await Task.sleep(for: .milliseconds(250))
        #expect(!s.stopped.value)
        #expect(pool.existingClient(for: key) === s)
        #expect(w.stops.isEmpty)
    }

    @Test func freshClientWithoutDocumentsIdlesOut() async throws {
        let pool = makePool()
        let key = ServerPoolKey(serverID: "s", root: root)
        let w = FakeHolder()
        let s = try #require(await pool.client(for: key, holder: w) { FakeServer() })
        #expect(await waitUntil { s.stopped.value })
        #expect(w.stops == [.idle])
    }

    @Test func differentRootsGetDifferentServers() async throws {
        let pool = makePool(grace: .seconds(60))
        let w = FakeHolder()
        let a = await pool.client(for: ServerPoolKey(serverID: "s", root: root), holder: w) { FakeServer() }
        let b = await pool.client(for: ServerPoolKey(serverID: "s", root: URL(fileURLWithPath: "/tmp/other")), holder: w) { FakeServer() }
        let c = await pool.client(for: ServerPoolKey(serverID: "s", root: URL(fileURLWithPath: "/tmp/proj/")), holder: w) { FakeServer() }
        #expect(a !== b)
        #expect(a === c)   // same root, trailing slash normalized
        #expect(pool.startCount == 2)
        await pool.stopAll()
    }

    @Test func releaseByLastHolderStopsImmediately() async throws {
        let pool = makePool(grace: .seconds(60))
        let key = ServerPoolKey(serverID: "s", root: root)
        let w1 = FakeHolder(), w2 = FakeHolder()
        let s = try #require(await pool.client(for: key, holder: w1) { FakeServer() })
        _ = await pool.client(for: key, holder: w2) { FakeServer() }
        let d1 = UUID(), d2 = UUID()
        pool.open(uri, doc: d1, key: key, holder: w1) { $0.record("open") }
        pool.open(uri, doc: d2, key: key, holder: w2) { $0.record("open") }
        // Window 1 closes: its doc is released, window 2 takes ownership, server keeps running.
        await pool.release(holder: w1, key: key) { s, _ in s.record("close") }
        #expect(!s.stopped.value)
        #expect(w2.transfers.count == 1)
        #expect(pool.holders(of: key).count == 1)
        // Window 2 closes: nothing left, stop now (no grace).
        await pool.release(holder: w2, key: key) { s, _ in s.record("close") }
        #expect(s.stopped.value)
        #expect(s.log.value == ["open", "close", "close", "stop"])
        #expect(pool.existingClient(for: key) == nil)
    }

    @Test func exitAndRestartNotifyHolders() async throws {
        let pool = makePool(grace: .seconds(60))
        let key = ServerPoolKey(serverID: "s", root: root)
        let w1 = FakeHolder(), w2 = FakeHolder()
        let s = try #require(await pool.client(for: key, holder: w1) { FakeServer() })
        _ = await pool.client(for: key, holder: w2) { FakeServer() }
        pool.publish(["e1"], for: uri, key: key)
        #expect(w1.published[uri] == ["e1"] && w2.published[uri] == ["e1"])
        #expect(pool.cachedPayload(for: uri, key: key) == ["e1"])

        pool.clientExited(key, client: ObjectIdentifier(FakeServer()), status: 1) // stale client: ignored
        #expect(w1.stops.isEmpty)
        pool.clientExited(key, client: ObjectIdentifier(s), status: 3)
        #expect(w1.stops == [.exited(3)] && w2.stops == [.exited(3)])
        #expect(pool.existingClient(for: key) == nil)

        let s2 = try #require(await pool.client(for: key, holder: w1) { FakeServer() })
        #expect(s2 !== s)
        await pool.restart(key)
        #expect(s2.stopped.value)
        #expect(w1.stops.last == .restarted)
        #expect(pool.startCount == 2)
    }

    @Test func failedStartIsNotCached() async {
        let pool = makePool()
        let key = ServerPoolKey(serverID: "s", root: root)
        let w = FakeHolder()
        #expect(await pool.client(for: key, holder: w) { nil } == nil)
        let s = await pool.client(for: key, holder: w) { FakeServer() }
        #expect(s != nil)
        #expect(pool.startCount == 2)
        await pool.stopAll()
    }
}

@Suite struct ResolutionCacheTests {
    @Test func resolveIsCachedAndInvalidatedOnSettingsChange() async throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bin = tmp.appending(path: "bin")
        try makeFakeExecutable(at: bin.appending(path: "a-ls"))
        let registry = [ServerDefinition(id: "a", name: "A", languages: ["alang"], executableNames: ["a-ls"],
                                         install: .npm(packages: ["a-ls"], binName: "a-ls"))]
        let m = ServerManager(installRoot: tmp.appending(path: "servers"), registry: registry, searchPath: [bin.path],
                              useLoginShellPath: false, useXcrun: false)
        #expect(await m.resolve(languageId: "alang")?.definition.id == "a")
        #expect(await m.resolve(languageId: "alang")?.definition.id == "a")
        #expect(await m.resolutionScans == 1)
        // Negative results are cached too (briefly).
        #expect(await m.resolve(languageId: "zlang") == nil)
        #expect(await m.resolve(languageId: "zlang") == nil)
        #expect(await m.resolutionScans == 2)
        // Re-applying identical settings does not invalidate; a real change does.
        await m.setCustomPaths([:])
        _ = await m.resolve(languageId: "alang")
        #expect(await m.resolutionScans == 2)
        let custom = try makeFakeExecutable(at: tmp.appending(path: "custom/a-custom"))
        await m.setCustomPaths(["a": custom.path])
        #expect(await m.resolve(languageId: "alang")?.executableURL == custom)
        #expect(await m.resolutionScans == 3)
        // A cached executable that disappeared is re-resolved.
        try FileManager.default.removeItem(at: custom)
        #expect(await m.resolve(languageId: "alang")?.executableURL.lastPathComponent == "a-ls")
    }
}
