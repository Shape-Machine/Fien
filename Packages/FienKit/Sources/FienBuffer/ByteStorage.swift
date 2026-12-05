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

    init(mmapBase: UnsafeMutableRawPointer, length: Int) {
        base = mmapBase
        capacity = length
        count = length
        backing = .mmap(length: length)
    }

    deinit {
        switch backing {
        case .heap: base?.deallocate()
        case .mmap(let length): if let base { munmap(base, length) }
        case .none: break
        }
    }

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
        return ByteStorage(mmapBase: p, length: length)
    }
}

public enum BufferError: Error, Sendable, CustomStringConvertible {
    case io(String)
    case encoding(String)
    public var description: String {
        switch self {
        case .io(let s): return "I/O error: \(s)"
        case .encoding(let s): return "Encoding error: \(s)"
        }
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
