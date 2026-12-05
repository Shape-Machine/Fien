import Foundation
import FienBuffer

/// Buffer-word completion (used when no language server is available, or merged with LSP results).
public enum WordCompletion {
    /// Bytes scanned on each side of `near`.
    static let windowRadius = 1 << 20

    /// Words (identifier-like, >= 3 chars, excluding `prefix` itself) from the buffer that start with/fuzzy-match
    /// `prefix`, nearest to `near` offset first (prefix matches before fuzzy matches), capped at `limit`.
    /// Scans at most ~2 MB around `near`. The word occurrence being typed (ending at `near`) is ignored.
    public static func candidates(in buffer: TextBuffer, prefix: String, near: Int, limit: Int = 50) -> [String] {
        guard limit > 0, buffer.length > 0 else { return [] }
        let near = max(0, min(near, buffer.length))
        var lo = max(0, near - windowRadius)
        var hi = min(buffer.length, near + windowRadius)
        // Snap the window to word boundaries so we don't see partial words at the edges.
        while lo > 0, let b = buffer.byte(at: lo - 1), isWordByte(b), near - lo < windowRadius + 256 { lo -= 1 }
        while hi < buffer.length, let b = buffer.byte(at: hi), isWordByte(b), hi - near < windowRadius + 256 { hi += 1 }
        let bytes = buffer.bytes(in: lo..<hi)
        let nearLocal = near - lo

        let prefixBytes = Array(prefix.utf8)
        let foldedPrefix = prefixBytes.map(fold)

        struct Hit { var distance: Int; var isPrefix: Bool; var exactCase: Bool }
        var best: [String: Hit] = [:]

        bytes.withUnsafeBufferPointer { buf in
            let n = buf.count
            var i = 0
            while i < n {
                let b = buf[i]
                guard isWordByte(b) else { i += 1; continue }
                let start = i
                while i < n, isWordByte(buf[i]) { i += 1 }
                let end = i
                // Identifier-like: must not start with a digit.
                if b >= 48 && b <= 57 { continue }
                let len = end - start
                if len < 3 || len > 200 { continue }
                // The occurrence being typed.
                if start < nearLocal && end >= nearLocal { continue }
                if len == prefixBytes.count, prefixBytes.elementsEqual(buf[start..<end]) { continue }

                // Cheap byte-level filter before allocating a String.
                var isPrefix = false, exactCase = false
                if foldedPrefix.isEmpty {
                    isPrefix = true; exactCase = true
                } else if len >= foldedPrefix.count {
                    var ok = true, exact = true
                    for k in 0..<foldedPrefix.count {
                        let c = buf[start + k]
                        if fold(c) != foldedPrefix[k] { ok = false; break }
                        if c != prefixBytes[k] { exact = false }
                    }
                    isPrefix = ok
                    exactCase = ok && exact
                }
                if !isPrefix {
                    guard !foldedPrefix.isEmpty, fold(buf[start]) == foldedPrefix[0] else { continue }
                    // Subsequence check.
                    var k = 1, j = start + 1
                    while k < foldedPrefix.count && j < end {
                        if fold(buf[j]) == foldedPrefix[k] { k += 1 }
                        j += 1
                    }
                    guard k == foldedPrefix.count else { continue }
                }
                let word = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
                let distance = start >= nearLocal ? start - nearLocal : nearLocal - end
                if let h = best[word], h.distance <= distance { continue }
                best[word] = Hit(distance: distance, isPrefix: isPrefix, exactCase: exactCase)
            }
        }

        let sorted = best.sorted { a, b in
            if a.value.isPrefix != b.value.isPrefix { return a.value.isPrefix }
            if a.value.distance != b.value.distance { return a.value.distance < b.value.distance }
            return a.key < b.key
        }
        return Array(sorted.prefix(limit).map(\.key))
    }

    @inline(__always)
    static func isWordByte(_ b: UInt8) -> Bool {
        (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 95 || b >= 0x80
    }

    @inline(__always)
    static func fold(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }
}
