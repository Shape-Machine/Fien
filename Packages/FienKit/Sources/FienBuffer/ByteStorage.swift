import Foundation
import Synchronization

/// A stable region of bytes that pieces point into. Bytes inside `[0, count)` never change
/// and the base address never moves, so snapshots can read them from any thread without locks.
public final class ByteStorage: @unchecked Sendable {
    enum Backing {
        case heap
        case mmap(length: Int)
        case none
    }

    public let base: UnsafeMutableRawPointer?
    public let capacity: Int
    /// Number of bytes written. Only grows; only mutated by the owning AddBuffer under its lock.
    fileprivate(set) var count: Int
    private let backing: Backing

    init(capacity: Int) {
        self.capacity = capacity
        self.count = 0
        if capacity > 0 {
            base = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
            backing = .heap
        } else {
            base = nil
            backing = .none
        }
    }

    /// Takes ownership of a heap buffer of `count` bytes.
    init(bytes: [UInt8]) {
        capacity = bytes.count
        count = bytes.count
        if bytes.isEmpty {
            base = nil
            backing = .none
        } else {
            let p = UnsafeMutableRawPointer.allocate(byteCount: bytes.count, alignment: 16)
            bytes.withUnsafeBytes { p.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
            base = p
            backing = .heap
        }
    }

    /// For memory-mapped storage: the open file and a watcher that guards against truncation.
    private var mappedFD: Int32 = -1
    private var watcher: DispatchSourceFileSystemObject?
    /// Bytes of the mapping still backed by the file (`capacity` until it's truncated).
    private let validLength = Atomic<Int>(0)
    private let guardLock = Mutex<Void>(())

    init(mmapBase: UnsafeMutableRawPointer, length: Int) {
        base = mmapBase
        capacity = length
        count = length
        backing = .mmap(length: length)
        validLength.store(length, ordering: .relaxed)
    }

    deinit {
        watcher?.cancel()   // its cancel handler closes `mappedFD`
        if watcher == nil && mappedFD >= 0 { close(mappedFD) }
        switch backing {
        case .heap: base?.deallocate()
        case .mmap(let length): if let base { munmap(base, length) }
        case .none: break
        }
    }

    var isMemoryMapped: Bool {
        if case .mmap = backing { return true }
        return false
    }

    /// True once the mapped file was found shorter than the mapping: the bytes past its new end
    /// read as zeros (they're gone from disk) and the document should be treated as changed on disk.
    public var isTruncated: Bool { validLength.load(ordering: .relaxed) < capacity }

    /// For memory-mapped storage: checks the file's current size and, if it was truncated below
    /// the mapping, replaces the pages past its end with zero-filled anonymous memory, so reading
    /// them no longer raises SIGBUS. Returns whether the storage is (now or already) truncated.
    @discardableResult
    func guardAgainstTruncation() -> Bool {
        guard case .mmap(let length) = backing, let base, mappedFD >= 0 else { return false }
        return guardLock.withLock { _ in
            var st = stat()
            guard fstat(mappedFD, &st) == 0 else { return isTruncated }
            let size = max(0, Int(st.st_size))
            guard size < validLength.load(ordering: .relaxed) else { return isTruncated }
            // Pages wholly past EOF fault with SIGBUS; the page holding EOF reads zeros past it.
            let page = Int(getpagesize())
            let keep = min(length, (size + page - 1) / page * page)
            if keep < length {
                _ = mmap(base.advanced(by: keep), length - keep, PROT_READ, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0)
            }
            validLength.store(size, ordering: .relaxed)
            return true
        }
    }

    /// Keeps `fd` (a descriptor of the mapped file) and watches it, guarding against truncation
    /// as soon as the file changes. Per-storage; nothing global is installed.
    private func watch(fd: Int32) {
        mappedFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
                                                            queue: ByteStorage.watchQueue)
        src.setEventHandler { [weak self] in self?.guardAgainstTruncation() }
        src.setCancelHandler { close(fd) }
        watcher = src
        src.resume()
    }

    private static let watchQueue = DispatchQueue(label: "fien.mmap-guard", qos: .userInitiated)

    @inline(__always)
    func pointer(at offset: Int) -> UnsafeRawPointer {
        UnsafeRawPointer(base!).advanced(by: offset)
    }

    /// Memory-maps a file read-only. Returns nil for empty files.
    static func map(fileAt url: URL) throws -> ByteStorage? {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw BufferError.io(String(cString: strerror(errno))) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw BufferError.io(String(cString: strerror(errno))) }
        let length = Int(st.st_size)
        if length == 0 { return nil }
        guard let p = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), p != MAP_FAILED else {
            throw BufferError.io(String(cString: strerror(errno)))
        }
        madvise(p, length, MADV_SEQUENTIAL)
        let storage = ByteStorage(mmapBase: p, length: length)
        let watchFD = dup(fd)
        if watchFD >= 0 { storage.watch(fd: watchFD) }
        return storage
    }
}

/// A file read or write failure. The text is the reason part of an error message
/// (`Can't save app.swift: <reason>.`): it starts lowercase and has no trailing period, so callers
/// can compose it.
public enum BufferError: Error, Sendable, CustomStringConvertible, LocalizedError {
    case io(String)
    case encoding(String)
    public var description: String {
        switch self {
        case .io(let s), .encoding(let s): return Self.reason(s)
        }
    }
    public var errorDescription: String? { description }

    /// `strerror` text ("Permission denied") as a reason: lowercase start, no trailing period.
    static func reason(_ s: String) -> String {
        var s = s
        while s.hasSuffix(".") { s.removeLast() }
        if let f = s.first, f.isUppercase, s.dropFirst().first?.isLowercase ?? true { s = f.lowercased() + s.dropFirst() }
        return s
    }
}

/// Append-only storage for inserted text. Shared by all snapshots of one document.
public final class AddBuffer: @unchecked Sendable {
    static let chunkCapacity = 1 << 20  // 1 MiB
    static let maxPieceLength = 32 * 1024

    private let lock = Mutex<Void>(())
    private var current: ByteStorage

    public init() {
        current = ByteStorage(capacity: AddBuffer.chunkCapacity)
    }

    /// Appends bytes and returns pieces describing them (each ≤ maxPieceLength).
    func append(_ bytes: UnsafeRawBufferPointer) -> [Piece] {
        lock.withLock { _ in
            var pieces: [Piece] = []
            var remaining = bytes.count
            var src = bytes.baseAddress
            while remaining > 0 {
                if current.count == current.capacity {
                    current = ByteStorage(capacity: max(AddBuffer.chunkCapacity, 0))
                }
                let space = current.capacity - current.count
                let n = min(remaining, space, AddBuffer.maxPieceLength)
                let start = current.count
                current.base!.advanced(by: start).copyMemory(from: src!, byteCount: n)
                current.count += n
                let nl = countNewlines(UnsafeRawPointer(current.base!).advanced(by: start), n)
                pieces.append(Piece(storage: current, start: start, length: n, newlines: nl))
                src = src!.advanced(by: n)
                remaining -= n
            }
            return pieces
        }
    }

    /// If `piece` ends exactly at the end of the current chunk and there is room, appends
    /// `bytes` contiguously and returns the extended piece. Used to coalesce typing.
    func tryExtend(_ piece: Piece, with bytes: UnsafeRawBufferPointer) -> Piece? {
        lock.withLock { _ in
            guard piece.storage === current,
                  piece.start + piece.length == current.count,
                  piece.length + bytes.count <= AddBuffer.maxPieceLength,
                  current.capacity - current.count >= bytes.count,
                  let src = bytes.baseAddress
            else { return nil }
            let start = current.count
            current.base!.advanced(by: start).copyMemory(from: src, byteCount: bytes.count)
            current.count += bytes.count
            let nl = countNewlines(UnsafeRawPointer(current.base!).advanced(by: start), bytes.count)
            return Piece(storage: current, start: piece.start, length: piece.length + bytes.count,
                         newlines: piece.newlines + nl)
        }
    }
}

// MARK: - Newline scanning

/// Counts `\n` bytes using SIMD.
@inline(__always)
func countNewlines(_ p: UnsafeRawPointer, _ count: Int) -> Int {
    var i = 0
    var total = 0
    let nl = SIMD32<UInt8>(repeating: 10)
    let one = SIMD32<UInt8>(repeating: 1)
    let zero = SIMD32<UInt8>(repeating: 0)
    while count - i >= 32 {
        var acc = zero
        var iterations = 0
        while count - i >= 32 && iterations < 255 {
            let v = p.loadUnaligned(fromByteOffset: i, as: SIMD32<UInt8>.self)
            acc &+= zero.replacing(with: one, where: v .== nl)
            i += 32
            iterations += 1
        }
        total += Int(acc.wrappedSum16())
    }
    while i < count {
        if p.load(fromByteOffset: i, as: UInt8.self) == 10 { total += 1 }
        i += 1
    }
    return total
}

extension SIMD32 where Scalar == UInt8 {
    @inline(__always)
    func wrappedSum16() -> UInt32 {
        var s: UInt32 = 0
        for k in 0..<32 { s &+= UInt32(self[k]) }
        return s
    }
}

/// Returns the offset just past the `n`-th newline (1-based) within the region, or nil.
@inline(__always)
func offsetAfterNthNewline(_ p: UnsafeRawPointer, _ count: Int, _ n: Int) -> Int? {
    var remaining = n
    var pos = 0
    while pos < count {
        guard let hit = memchr(p.advanced(by: pos), 10, count - pos) else { return nil }
        let idx = p.distance(to: UnsafeRawPointer(hit))
        remaining -= 1
        if remaining == 0 { return idx + 1 }
        pos = idx + 1
    }
    return nil
}
