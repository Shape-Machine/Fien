import Foundation

/// A contiguous run of bytes inside a ByteStorage.
struct Piece: Sendable {
    let storage: ByteStorage
    let start: Int
    let length: Int
    let newlines: Int

    @inline(__always) var pointer: UnsafeRawPointer { storage.pointer(at: start) }

    func split(at offset: Int) -> (Piece, Piece) {
        precondition(offset > 0 && offset < length)
        let leftNL: Int
        if offset <= length / 2 {
            leftNL = countNewlines(pointer, offset)
        } else {
            leftNL = newlines - countNewlines(pointer.advanced(by: offset), length - offset)
        }
        return (
            Piece(storage: storage, start: start, length: offset, newlines: leftNL),
            Piece(storage: storage, start: start + offset, length: length - offset, newlines: newlines - leftNL)
        )
    }
}

/// Immutable treap node. Subtrees are shared between snapshots (path copying on edit).
final class Node: @unchecked Sendable {
    let piece: Piece
    let left: Node?
    let right: Node?
    let priority: UInt32
    let bytes: Int
    let newlines: Int

    init(piece: Piece, left: Node?, right: Node?, priority: UInt32) {
        self.piece = piece
        self.left = left
        self.right = right
        self.priority = priority
        self.bytes = (left?.bytes ?? 0) + piece.length + (right?.bytes ?? 0)
        self.newlines = (left?.newlines ?? 0) + piece.newlines + (right?.newlines ?? 0)
    }

    @inline(__always) func with(left: Node?) -> Node {
        Node(piece: piece, left: left, right: right, priority: priority)
    }
    @inline(__always) func with(right: Node?) -> Node {
        Node(piece: piece, left: left, right: right, priority: priority)
    }
    @inline(__always) func with(piece: Piece) -> Node {
        Node(piece: piece, left: left, right: right, priority: priority)
    }
}

enum Treap {
    static func randomPriority() -> UInt32 { UInt32.random(in: 0...UInt32.max) }

    /// Builds a balanced tree from pieces in order.
    static func build(_ pieces: [Piece]) -> Node? {
        func go(_ lo: Int, _ hi: Int, _ depth: Int) -> Node? {
            guard lo < hi else { return nil }
            let mid = (lo + hi) / 2
            // Depth-based priorities keep the heap property; random nodes inserted later still balance.
            let pr = depth >= 31 ? 0 : (UInt32.max >> UInt32(depth))
            return Node(piece: pieces[mid], left: go(lo, mid, depth + 1), right: go(mid + 1, hi, depth + 1), priority: pr)
        }
        return go(0, pieces.count, 0)
    }

    static func split(_ node: Node?, _ k: Int) -> (Node?, Node?) {
        guard let n = node else { return (nil, nil) }
        let lb = n.left?.bytes ?? 0
        if k <= lb {
            let (a, b) = split(n.left, k)
            return (a, n.with(left: b))
        }
        let pe = lb + n.piece.length
        if k >= pe {
            let (a, b) = split(n.right, k - pe)
            return (n.with(right: a), b)
        }
        let (p1, p2) = n.piece.split(at: k - lb)
        // The second fragment gets a fresh priority (capped at the node's, keeping the heap
        // property). Reusing the node's priority for both halves made every fragment of a
        // repeatedly split piece share one priority, degenerating the treap into a list: an
        // edit per line over a large file became O(n²).
        let fragment = Node(piece: p2, left: nil, right: nil, priority: UInt32.random(in: 0...n.priority))
        return (
            Node(piece: p1, left: n.left, right: nil, priority: n.priority),
            merge(fragment, n.right)
        )
    }

    static func merge(_ a: Node?, _ b: Node?) -> Node? {
        guard let a else { return b }
        guard let b else { return a }
        if a.priority >= b.priority {
            return a.with(right: merge(a.right, b))
        } else {
            return b.with(left: merge(a, b.left))
        }
    }

    /// Returns the piece whose end is exactly at byte offset `k` (k > 0), if any.
    static func pieceEnding(at k: Int, in node: Node?) -> Piece? {
        var node = node
        var k = k
        while let n = node {
            let lb = n.left?.bytes ?? 0
            if k <= lb { node = n.left; continue }
            let pe = lb + n.piece.length
            if k == pe { return n.piece }
            if k < pe { return nil }
            k -= pe
            node = n.right
        }
        return nil
    }

    /// Replaces the piece ending at `k` with `newPiece` (path copy). Assumes it exists.
    static func replacePiece(endingAt k: Int, in node: Node?, with newPiece: Piece) -> Node? {
        guard let n = node else { return nil }
        let lb = n.left?.bytes ?? 0
        if k <= lb { return n.with(left: replacePiece(endingAt: k, in: n.left, with: newPiece)) }
        let pe = lb + n.piece.length
        if k == pe { return n.with(piece: newPiece) }
        return n.with(right: replacePiece(endingAt: k - pe, in: n.right, with: newPiece))
    }
}
