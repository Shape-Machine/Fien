import Foundation

/// An immutable-snapshot text buffer: a persistent piece tree over byte storages.
///
/// Offsets are UTF-8 byte offsets. Lines are separated by `\n`. Copying a `TextBuffer`
/// is O(1) and the copy is an independent snapshot that is safe to read from any thread.
public struct TextBuffer: Sendable {
    var root: Node?
    let addBuffer: AddBuffer

    public init() {
        root = nil
        addBuffer = AddBuffer()
    }

    public init(_ string: String) {
        self.init(bytes: Array(string.utf8))
    }

    public init(bytes: [UInt8]) {
        addBuffer = AddBuffer()
        root = nil
        if !bytes.isEmpty {
            root = TextBuffer.buildTree(storage: ByteStorage(bytes: bytes), length: bytes.count)
        }
    }

    init(storage: ByteStorage?, length: Int) {
        addBuffer = AddBuffer()
        if let storage, length > 0 {
            root = TextBuffer.buildTree(storage: storage, length: length)
        } else {
            root = nil
        }
    }

    static let originalPieceLength = 32 * 1024

    /// Splits a storage into fixed pieces and counts newlines in parallel.
    static func buildTree(storage: ByteStorage, length: Int) -> Node? {
        let pieceLen = originalPieceLength
        let n = (length + pieceLen - 1) / pieceLen
        var counts = [Int](repeating: 0, count: n)
        counts.withUnsafeMutableBufferPointer { buf in
            nonisolated(unsafe) let out = buf
            if n > 64 {
                let stride = 256
                let groups = (n + stride - 1) / stride
                DispatchQueue.concurrentPerform(iterations: groups) { g in
                    let lo = g * stride, hi = min(n, lo + stride)
                    for i in lo..<hi {
                        let s = i * pieceLen
                        out[i] = countNewlines(storage.pointer(at: s), min(pieceLen, length - s))
                    }
                }
            } else {
                for i in 0..<n {
                    let s = i * pieceLen
                    out[i] = countNewlines(storage.pointer(at: s), min(pieceLen, length - s))
                }
            }
        }
        var pieces: [Piece] = []
        pieces.reserveCapacity(n)
        for i in 0..<n {
            let s = i * pieceLen
            pieces.append(Piece(storage: storage, start: s, length: min(pieceLen, length - s), newlines: counts[i]))
        }
        return Treap.build(pieces)
    }

    // MARK: - Metrics

    /// Total length in bytes.
    public var length: Int { root?.bytes ?? 0 }
    public var isEmpty: Bool { length == 0 }
    /// Number of lines (always ≥ 1; a trailing newline starts an empty last line).
    public var lineCount: Int { (root?.newlines ?? 0) + 1 }
    /// Identity of this snapshot's tree; equal identities imply equal contents.
    public var identity: ObjectIdentifier? { root.map { ObjectIdentifier($0) } }

    // MARK: - Editing

    /// Replaces `range` (byte offsets) with `bytes`.
    public mutating func replace(_ range: Range<Int>, with bytes: some Collection<UInt8>) {
        let lo = max(0, min(range.lowerBound, length))
        let hi = max(lo, min(range.upperBound, length))
        let arr = bytes as? [UInt8] ?? Array(bytes)
        if lo == hi && arr.isEmpty { return }

        // Fast path: typing at the end of the most recent insertion extends that piece in place.
        if lo == hi, lo > 0, !arr.isEmpty, let prev = Treap.pieceEnding(at: lo, in: root) {
            let extended = arr.withUnsafeBytes { addBuffer.tryExtend(prev, with: $0) }
            if let extended {
                root = Treap.replacePiece(endingAt: lo, in: root, with: extended)
                return
            }
        }

        let (left, rest) = Treap.split(root, lo)
        let (_, right) = Treap.split(rest, hi - lo)
        var middle: Node? = nil
        if !arr.isEmpty {
            let pieces = arr.withUnsafeBytes { addBuffer.append($0) }
            for p in pieces {
                middle = Treap.merge(middle, Node(piece: p, left: nil, right: nil, priority: Treap.randomPriority()))
            }
        }
        root = Treap.merge(Treap.merge(left, middle), right)
    }

    public mutating func replace(_ range: Range<Int>, with string: String) {
        replace(range, with: Array(string.utf8))
    }

    public mutating func insert(_ string: String, at offset: Int) {
        replace(offset..<offset, with: Array(string.utf8))
    }

    public mutating func delete(_ range: Range<Int>) {
        replace(range, with: [UInt8]())
    }

    // MARK: - Reading

    /// Calls `body` with consecutive raw chunks covering `range`. Return false to stop.
    public func forEachChunk(in range: Range<Int>? = nil, _ body: (UnsafeRawBufferPointer) -> Bool) {
        let total = length
        let r = range ?? 0..<total
        var lo = max(0, r.lowerBound)
        let hi = min(total, r.upperBound)
        guard lo < hi, let root else { return }

        // Find the node containing `lo`, recording the path for in-order traversal.
        var stack: [(Node, Int)] = []  // node, absolute start offset of node's piece
        var node: Node? = root
        var base = 0
        while let n = node {
            let lb = n.left?.bytes ?? 0
            if lo < base + lb {
                stack.append((n, base + lb))
                node = n.left
            } else if lo < base + lb + n.piece.length {
                stack.append((n, base + lb))
                node = nil
            } else {
                base += lb + n.piece.length
                node = n.right
            }
        }
        while let (n, start) = stack.popLast() {
            let p = n.piece
            let s = max(lo, start) - start
            let e = min(hi, start + p.length) - start
            if e > s {
                if !body(UnsafeRawBufferPointer(start: p.pointer.advanced(by: s), count: e - s)) { return }
                lo = start + e
                if lo >= hi { return }
            }
            // Push the leftmost path of the right subtree.
            var r = n.right
            let rbase = start + p.length
            while let rn = r {
                stack.append((rn, rbase + (rn.left?.bytes ?? 0)))
                r = rn.left
            }
        }
    }

    public func bytes(in range: Range<Int>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(max(0, min(range.upperBound, length) - max(0, range.lowerBound)))
        forEachChunk(in: range) { out.append(contentsOf: $0); return true }
        return out
    }

    public func string(in range: Range<Int>) -> String {
        String(decoding: bytes(in: range), as: UTF8.self)
    }

    public var string: String { string(in: 0..<length) }

    public func byte(at offset: Int) -> UInt8? {
        guard offset >= 0, offset < length else { return nil }
        var node = root
        var k = offset
        while let n = node {
            let lb = n.left?.bytes ?? 0
            if k < lb { node = n.left; continue }
            k -= lb
            if k < n.piece.length { return n.piece.pointer.load(fromByteOffset: k, as: UInt8.self) }
            k -= n.piece.length
            node = n.right
        }
        return nil
    }

    // MARK: - Lines

    /// Byte offset where `line` starts (clamped).
    public func lineStart(_ line: Int) -> Int {
        if line <= 0 { return 0 }
        if line >= lineCount { return length }
        var node = root
        var t = line
        var base = 0
        while let n = node {
            let ln = n.left?.newlines ?? 0
            if t <= ln { node = n.left; continue }
            t -= ln
            base += n.left?.bytes ?? 0
            if t <= n.piece.newlines {
                return base + (offsetAfterNthNewline(n.piece.pointer, n.piece.length, t) ?? n.piece.length)
            }
            t -= n.piece.newlines
            base += n.piece.length
            node = n.right
        }
        return length
    }

    /// Byte offset of the end of `line`, excluding the newline.
    public func lineEnd(_ line: Int) -> Int {
        if line >= lineCount - 1 { return length }
        return lineStart(line + 1) - 1
    }

    /// Byte range of `line`, excluding its newline.
    public func lineRange(_ line: Int) -> Range<Int> {
        let s = lineStart(line)
        return s..<max(s, lineEnd(line))
    }

    /// Line containing byte `offset`.
    public func line(at offset: Int) -> Int {
        let k0 = max(0, min(offset, length))
        var node = root
        var k = k0
        var lines = 0
        while let n = node {
            let lb = n.left?.bytes ?? 0
            if k < lb { node = n.left; continue }
            k -= lb
            lines += n.left?.newlines ?? 0
            if k < n.piece.length {
                // Count from whichever end of the piece is nearer.
                if k <= n.piece.length / 2 { return lines + countNewlines(n.piece.pointer, k) }
                return lines + n.piece.newlines - countNewlines(n.piece.pointer.advanced(by: k), n.piece.length - k)
            }
            k -= n.piece.length
            lines += n.piece.newlines
            node = n.right
        }
        return lines
    }

    /// (line, byte column) for an offset.
    public func position(of offset: Int) -> TextPosition {
        let l = line(at: offset)
        return TextPosition(line: l, column: max(0, min(offset, length)) - lineStart(l))
    }

    /// Offset for a (line, byte column), clamped to the line.
    public func offset(of position: TextPosition) -> Int {
        let r = lineRange(max(0, min(position.line, lineCount - 1)))
        return min(r.lowerBound + max(0, position.column), r.upperBound)
    }

    /// Bytes of a line, without newline (and without a trailing `\r`).
    public func lineBytes(_ line: Int) -> [UInt8] {
        var b = bytes(in: lineRange(line))
        if b.last == 13 { b.removeLast() }
        return b
    }

    public func lineString(_ line: Int) -> String {
        String(decoding: lineBytes(line), as: UTF8.self)
    }

    /// Iterates lines in `lines`, yielding (lineIndex, startOffset, bytes without newline).
    public func forEachLine(_ lines: Range<Int>, _ body: (Int, Int, [UInt8]) -> Bool) {
        let lo = max(0, lines.lowerBound)
        let hi = min(lineCount, lines.upperBound)
        guard lo < hi else { return }
        var current: [UInt8] = []
        var lineIndex = lo
        var lineStartOffset = lineStart(lo)
        var offset = lineStartOffset
        let end = hi >= lineCount ? length : lineStart(hi)
        var stopped = false
        forEachChunk(in: lineStartOffset..<end) { chunk in
            var i = 0
            let n = chunk.count
            let p = chunk.baseAddress!
            while i < n {
                if let hit = memchr(p.advanced(by: i), 10, n - i) {
                    let idx = p.distance(to: UnsafeRawPointer(hit))
                    current.append(contentsOf: UnsafeRawBufferPointer(start: p.advanced(by: i), count: idx - i))
                    if current.last == 13 { current.removeLast() }
                    if !body(lineIndex, lineStartOffset, current) { stopped = true; return false }
                    offset += idx - i + 1
                    current.removeAll(keepingCapacity: true)
                    lineIndex += 1
                    lineStartOffset = offset
                    i = idx + 1
                } else {
                    current.append(contentsOf: UnsafeRawBufferPointer(start: p.advanced(by: i), count: n - i))
                    offset += n - i
                    i = n
                }
            }
            return true
        }
        if !stopped && lineIndex < hi {
            if current.last == 13 { current.removeLast() }
            _ = body(lineIndex, lineStartOffset, current)
        }
    }
}

public struct TextPosition: Hashable, Sendable, Comparable, CustomStringConvertible {
    public var line: Int
    /// UTF-8 byte column.
    public var column: Int
    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }
    public static func < (a: TextPosition, b: TextPosition) -> Bool {
        a.line != b.line ? a.line < b.line : a.column < b.column
    }
    public var description: String { "\(line):\(column)" }
}

// MARK: - Test hooks

extension TextBuffer {
    /// Calls `body` with the storage of every piece (test hook).
    func forEachStorageForTesting(_ body: (ByteStorage) -> Void) {
        var stack: [Node] = root.map { [$0] } ?? []
        while let n = stack.popLast() {
            body(n.piece.storage)
            if let l = n.left { stack.append(l) }
            if let r = n.right { stack.append(r) }
        }
    }

    /// Height of the piece tree (test hook).
    var treeDepthForTesting: Int {
        var best = 0
        var stack: [(Node, Int)] = root.map { [($0, 1)] } ?? []
        while let (n, d) = stack.popLast() {
            best = max(best, d)
            if let l = n.left { stack.append((l, d + 1)) }
            if let r = n.right { stack.append((r, d + 1)) }
        }
        return best
    }
}
