import Foundation

/// Identifies a shareable language server: one process per (server id, workspace root).
public struct ServerPoolKey: Hashable, Sendable, CustomStringConvertible {
    public var serverID: String
    public var root: String

    public init(serverID: String, root: URL) {
        self.serverID = serverID
        self.root = root.standardizedFileURL.path
    }

    public var description: String { "\(serverID)@\(root)" }
}

public enum ServerPoolStopReason: Sendable, Equatable {
    /// No documents were open for the grace period.
    case idle
    /// The process exited on its own.
    case exited(Int32)
    /// `restart(_:)` was called; holders should reopen their documents.
    case restarted
}

/// Something that uses pooled servers (an `LSPCoordinator`, one per window).
@MainActor
public protocol ServerPoolHolder: AnyObject {
    associatedtype Payload: Sendable
    /// The server stopped; drop any reference to its client.
    func serverPool(_ key: ServerPoolKey, didStop reason: ServerPoolStopReason)
    /// The previous owner of `uri` closed it while this holder's `doc` still has it open:
    /// this holder now owns the document and must send `didOpen` with its own text.
    func serverPool(_ key: ServerPoolKey, didTransfer uri: URL, to doc: UUID)
    /// A per-document payload (diagnostics) was published by the server.
    func serverPool(_ key: ServerPoolKey, didPublish payload: Payload, for uri: URL)
}

/// Pure bookkeeping of which documents (across holders) have a URI open on one server.
/// The first opener of a URI is its owner: only the owner sends sync traffic for it.
public struct ServerDocumentBook<HolderID: Hashable & Sendable>: Sendable {
    public struct Token: Hashable, Sendable {
        public var holder: HolderID
        public var doc: UUID
        public init(holder: HolderID, doc: UUID) {
            self.holder = holder
            self.doc = doc
        }
    }

    public enum OpenOutcome: Equatable, Sendable {
        /// First opener: send `didOpen`.
        case sendDidOpen
        /// Already open by another document; don't send anything.
        case alreadyOpen
        /// This exact token was already registered.
        case duplicate
    }

    public enum CloseOutcome: Equatable, Sendable {
        /// Last closer: send `didClose`.
        case sendDidClose
        /// Another non-owner closed; nothing to send.
        case stillOpen
        /// The owner closed while others remain: send `didClose`, then the new owner sends `didOpen`.
        case transfer(to: Token)
        /// Not registered.
        case notOpen
    }

    private(set) var openers: [URL: [Token]] = [:]

    public init() {}

    public var documentCount: Int { openers.values.reduce(0) { $0 + $1.count } }
    public var isEmpty: Bool { openers.isEmpty }
    public var openURIs: Set<URL> { Set(openers.keys) }

    public func owner(of uri: URL) -> Token? { openers[uri]?.first }
    public func isOwner(_ token: Token, of uri: URL) -> Bool { openers[uri]?.first == token }
    public func holders() -> Set<HolderID> { Set(openers.values.flatMap { $0.map(\.holder) }) }

    public mutating func open(_ uri: URL, by token: Token) -> OpenOutcome {
        var list = openers[uri] ?? []
        if list.contains(token) { return .duplicate }
        list.append(token)
        openers[uri] = list
        return list.count == 1 ? .sendDidOpen : .alreadyOpen
    }

    public mutating func close(_ uri: URL, by token: Token) -> CloseOutcome {
        guard var list = openers[uri], let i = list.firstIndex(of: token) else { return .notOpen }
        list.remove(at: i)
        if list.isEmpty {
            openers[uri] = nil
            return .sendDidClose
        }
        openers[uri] = list
        return i == 0 ? .transfer(to: list[0]) : .stillOpen
    }

    /// Closes every document of a holder. Returns the outcome per URI.
    public mutating func removeAll(holder: HolderID) -> [(uri: URL, outcome: CloseOutcome)] {
        var out: [(URL, CloseOutcome)] = []
        for (uri, list) in openers {
            for t in list where t.holder == holder { out.append((uri, close(uri, by: t))) }
        }
        return out.map { (uri: $0.0, outcome: $0.1) }
    }
}

/// App-wide registry of running language servers, shared by every window on the same root.
///
/// - Clients are started once per key (concurrent requests share one start) and refcounted by
///   open documents across holders; each URI is opened/closed on the server exactly once.
/// - When no documents remain open, the server is stopped after `idleGrace` (cancelled if a
///   document reopens). When the last holder releases a server with no documents, it stops at once.
/// - All sync traffic for a server goes through one ordered queue (`enqueue`), whichever window sends it.
@MainActor
public final class ServerPool<Client: AnyObject & Sendable, Holder: ServerPoolHolder> {
    public typealias Book = ServerDocumentBook<ObjectIdentifier>

    public var idleGrace: Duration
    private let stopClient: @Sendable (Client) async -> Void

    private final class WeakHolder {
        weak var value: Holder?
        init(_ v: Holder) { value = v }
    }

    private final class Entry {
        var client: Client?
        var starting: Task<Client?, Never>?
        var holders: [ObjectIdentifier: WeakHolder] = [:]
        var book = Book()
        var idleTask: Task<Void, Never>?
        var lastUse = ContinuousClock.now
        var chain: Task<Void, Never>?
        var payloads: [URL: Holder.Payload] = [:]
    }

    private var entries: [ServerPoolKey: Entry] = [:]
    /// Number of clients started (for tests/diagnostics).
    public private(set) var startCount = 0
    /// Number of clients stopped by the pool (idle, release, restart).
    public private(set) var stopCount = 0

    public init(idleGrace: Duration = .seconds(60), stopClient: @escaping @Sendable (Client) async -> Void) {
        self.idleGrace = idleGrace
        self.stopClient = stopClient
    }

    // MARK: Queries

    public func existingClient(for key: ServerPoolKey) -> Client? { entries[key]?.client }
    public var runningKeys: Set<ServerPoolKey> { Set(entries.compactMap { $0.value.client == nil ? nil : $0.key }) }
    public func documentCount(_ key: ServerPoolKey) -> Int { entries[key]?.book.documentCount ?? 0 }
    public func isIdleTimerArmed(_ key: ServerPoolKey) -> Bool { entries[key]?.idleTask != nil }

    public func holders(of key: ServerPoolKey) -> [Holder] {
        guard let e = entries[key] else { return [] }
        e.holders = e.holders.filter { $0.value.value != nil }
        return e.holders.values.compactMap(\.value)
    }

    public func isOwner(_ uri: URL, doc: UUID, key: ServerPoolKey, holder: Holder) -> Bool {
        entries[key]?.book.isOwner(.init(holder: ObjectIdentifier(holder), doc: doc), of: uri) ?? false
    }

    public func cachedPayload(for uri: URL, key: ServerPoolKey) -> Holder.Payload? { entries[key]?.payloads[uri] }

    // MARK: Acquisition

    /// Returns the running client for `key`, starting it with `start` if needed. `holder` is
    /// registered to receive events for this server.
    public func client(for key: ServerPoolKey, holder: Holder,
                       start: @escaping @MainActor () async -> Client?) async -> Client? {
        let entry: Entry
        if let e = entries[key] {
            entry = e
        } else {
            entry = Entry()
            entries[key] = entry
        }
        entry.holders[ObjectIdentifier(holder)] = WeakHolder(holder)
        entry.lastUse = .now
        if let c = entry.client { return c }
        let task: Task<Client?, Never>
        if let t = entry.starting {
            task = t
        } else {
            startCount += 1
            // Registration happens inside the shared task, so every waiter (not just the caller that
            // started it) observes the same outcome once it resumes, regardless of resumption order.
            task = Task { @MainActor [weak self] in
                let c = await start()
                guard let self else { return nil }
                return self.finishStart(key, entry: entry, client: c)
            }
            entry.starting = task
        }
        let c = await task.value
        // The server may have been stopped (restart, release, idle shutdown, exit) between the start
        // completing and this waiter resuming: never hand out a client the pool no longer owns.
        guard let c, entries[key] === entry, entry.client === c else { return nil }
        entry.lastUse = .now
        return c
    }

    /// Bookkeeping once a start finishes. Returns the registered client, or nil if the start failed
    /// or the entry was retired meanwhile (in which case the new process is stopped, not leaked).
    private func finishStart(_ key: ServerPoolKey, entry: Entry, client c: Client?) -> Client? {
        entry.starting = nil
        guard entries[key] === entry else {
            // Restarted/stopped while starting: don't leak the process.
            if let c { let stop = stopClient; Task { await stop(c) } }
            return nil
        }
        guard let c else {
            entries[key] = nil
            return nil
        }
        entry.client = c
        entry.lastUse = .now
        if entry.book.isEmpty { armIdleTimer(key) }
        return c
    }

    // MARK: Documents

    /// Registers `doc` as having `uri` open. If this is the first opener, `didOpen` is enqueued.
    /// Returns true if this holder's document owns the URI (should send changes).
    @discardableResult
    public func open(_ uri: URL, doc: UUID, key: ServerPoolKey, holder: Holder,
                     didOpen: @escaping @Sendable (Client) async -> Void) -> Bool {
        guard let e = entries[key], let c = e.client else { return false }
        let token = Book.Token(holder: ObjectIdentifier(holder), doc: doc)
        e.idleTask?.cancel()
        e.idleTask = nil
        e.lastUse = .now
        if e.book.open(uri, by: token) == .sendDidOpen {
            enqueue(key) { await didOpen(c) }
        }
        return e.book.isOwner(token, of: uri)
    }

    /// Unregisters `doc`. Enqueues `didClose` when the server should see a close, and hands
    /// ownership to a remaining opener if needed. Arms the idle timer when no documents remain.
    public func close(_ uri: URL, doc: UUID, key: ServerPoolKey, holder: Holder,
                      didClose: @escaping @Sendable (Client) async -> Void) {
        guard let e = entries[key] else { return }
        let outcome = e.book.close(uri, by: .init(holder: ObjectIdentifier(holder), doc: doc))
        apply(outcome, uri: uri, key: key, didClose: didClose)
        if e.book.isEmpty { armIdleTimer(key) }
    }

    private func apply(_ outcome: Book.CloseOutcome, uri: URL, key: ServerPoolKey,
                       didClose: @escaping @Sendable (Client) async -> Void) {
        guard let e = entries[key], let c = e.client else { return }
        e.lastUse = .now
        switch outcome {
        case .sendDidClose:
            enqueue(key) { await didClose(c) }
        case .transfer(let to):
            enqueue(key) { await didClose(c) }
            e.holders[to.holder]?.value?.serverPool(key, didTransfer: uri, to: to.doc)
        case .stillOpen, .notOpen:
            break
        }
    }

    /// Releases everything `holder` has on `key` (window closing). If no documents remain and no
    /// other holder uses the server, it is stopped immediately and this call waits for it.
    public func release(holder: Holder, key: ServerPoolKey, didClose: @escaping @Sendable (Client, URL) async -> Void) async {
        guard let e = entries[key] else { return }
        let id = ObjectIdentifier(holder)
        for (uri, outcome) in e.book.removeAll(holder: id) {
            apply(outcome, uri: uri, key: key, didClose: { c in await didClose(c, uri) })
        }
        e.holders[id] = nil
        guard e.book.isEmpty else { return }
        if holders(of: key).isEmpty {
            await stop(key, reason: nil)
        } else {
            armIdleTimer(key)
        }
    }

    // MARK: Ordered sends

    /// Runs `op` after every previously enqueued op for this server.
    public func enqueue(_ key: ServerPoolKey, _ op: @escaping @Sendable () async -> Void) {
        guard let e = entries[key] else { return }
        let prev = e.chain
        e.chain = Task {
            await prev?.value
            await op()
        }
    }

    /// Waits until every enqueued op for this server has run.
    public func drain(_ key: ServerPoolKey) async {
        await entries[key]?.chain?.value
    }

    // MARK: Events from clients

    /// Records and fans out a per-URI payload (diagnostics) to every holder.
    public func publish(_ payload: Holder.Payload, for uri: URL, key: ServerPoolKey) {
        guard let e = entries[key] else { return }
        e.payloads[uri] = payload
        for h in holders(of: key) { h.serverPool(key, didPublish: payload, for: uri) }
    }

    /// Call from the client's exit handler. Ignored if the pool already retired that client.
    public func clientExited(_ key: ServerPoolKey, client: ObjectIdentifier, status: Int32) {
        guard let e = entries[key], let c = e.client, ObjectIdentifier(c) == client else { return }
        retire(key)
        notify(e, key, .exited(status))
    }

    // MARK: Stopping

    /// Stops the server now and tells every holder to reopen its documents.
    public func restart(_ key: ServerPoolKey) async {
        await stop(key, reason: .restarted)
    }

    /// Stops every server (tests / app termination).
    public func stopAll() async {
        for key in entries.keys { await stop(key, reason: nil) }
    }

    private func armIdleTimer(_ key: ServerPoolKey) {
        guard let e = entries[key] else { return }
        e.idleTask?.cancel()
        let grace = idleGrace
        e.idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.idleTimerFired(key, entry: e)
        }
    }

    private func idleTimerFired(_ key: ServerPoolKey, entry e: Entry) {
        guard entries[key] === e, e.book.isEmpty, e.client != nil else { return }
        e.idleTask = nil
        let idleFor = ContinuousClock.now - e.lastUse
        if idleFor < idleGrace {
            // Used (e.g. client handed out) since the timer was armed: wait out the remainder.
            armIdleTimer(key)
            return
        }
        if let finish = beginStop(key, reason: .idle) { Task { @MainActor in await finish() } }
    }

    private func retire(_ key: ServerPoolKey) {
        guard let e = entries.removeValue(forKey: key) else { return }
        e.idleTask?.cancel()
        e.idleTask = nil
        e.starting?.cancel()
    }

    private func notify(_ e: Entry, _ key: ServerPoolKey, _ reason: ServerPoolStopReason) {
        for h in e.holders.values.compactMap(\.value) { h.serverPool(key, didStop: reason) }
    }

    /// Removes the entry and notifies holders synchronously; returns the async part
    /// (drain queued sends, then stop the process). `reason == nil`: silent stop.
    private func beginStop(_ key: ServerPoolKey, reason: ServerPoolStopReason?) -> (@MainActor () async -> Void)? {
        guard let e = entries[key] else { return nil }
        retire(key)
        let chain = e.chain
        let client = e.client
        if client != nil { stopCount += 1 }
        if let reason, reason != .restarted, client != nil { notify(e, key, reason) }
        let stop = stopClient
        return { @MainActor [weak self] in
            await chain?.value
            if let client { await stop(client) }
            if reason == .restarted { self?.notify(e, key, .restarted) }
        }
    }

    private func stop(_ key: ServerPoolKey, reason: ServerPoolStopReason?) async {
        await beginStop(key, reason: reason)?()
    }
}
