import Foundation

public enum TextEncoding: String, Sendable, CaseIterable, Codable {
    case utf8
    case utf8BOM
    case utf16LE
    case utf16BE
    case windowsLatin1

    public var displayName: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf8BOM: "UTF-8 with BOM"
        case .utf16LE: "UTF-16 LE"
        case .utf16BE: "UTF-16 BE"
        case .windowsLatin1: "Western (Windows 1252)"
        }
    }
}

public enum LineEnding: String, Sendable, CaseIterable, Codable {
    case lf, crlf, cr
    public var displayName: String {
        switch self {
        case .lf: "LF"
        case .crlf: "CRLF"
        case .cr: "CR"
        }
    }
    var bytes: [UInt8] {
        switch self {
        case .lf: [10]
        case .crlf: [13, 10]
        case .cr: [13]
        }
    }
}

public struct LoadedText: Sendable {
    public var buffer: TextBuffer
    public var encoding: TextEncoding
    public var lineEnding: LineEnding
    /// True when the file is memory-mapped (huge-file mode): line endings are kept raw.
    public var isMapped: Bool
    public var fileSize: Int
    /// True when the content looks binary (NUL bytes near the start).
    public var looksBinary: Bool

    public init(buffer: TextBuffer, encoding: TextEncoding, lineEnding: LineEnding, isMapped: Bool, fileSize: Int, looksBinary: Bool) {
        self.buffer = buffer
        self.encoding = encoding
        self.lineEnding = lineEnding
        self.isMapped = isMapped
        self.fileSize = fileSize
        self.looksBinary = looksBinary
    }
}

public struct LoadOptions: Sendable {
    /// Files at or above this size are memory-mapped instead of read into memory.
    public var mapThreshold: Int
    public var forcedEncoding: TextEncoding?
    public init(mapThreshold: Int = 50 << 20, forcedEncoding: TextEncoding? = nil) {
        self.mapThreshold = mapThreshold
        self.forcedEncoding = forcedEncoding
    }
}

extension TextBuffer {
    /// Loads a file, detecting encoding and line endings.
    public static func load(contentsOf url: URL, options: LoadOptions = LoadOptions()) throws -> LoadedText {
        // Resolve symlinks first: `attributesOfItem` doesn't follow a final symlink, so it would
        // report the link's own tiny size and a huge file behind it would be read fully into memory.
        let resolved = url.resolvingSymlinksInPath()
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved.path)
        var size = (attrs[.size] as? NSNumber)?.intValue ?? 0

        if size >= options.mapThreshold && (options.forcedEncoding == nil || options.forcedEncoding == .utf8) {
            let storage = try ByteStorage.map(fileAt: resolved)
            size = storage?.capacity ?? 0   // the file may have changed since `stat`
            let headLen = min(size, 64 * 1024)
            let head = storage.map { Array(UnsafeRawBufferPointer(start: $0.pointer(at: 0), count: headLen)) } ?? []
            let enc = options.forcedEncoding ?? detectEncoding(head, isPrefix: true)
            if enc == .utf8 || enc == .utf8BOM {
                let skip = enc == .utf8BOM ? 3 : 0
                var buffer = TextBuffer(storage: storage, length: size)
                if skip > 0 { buffer.delete(0..<skip) }
                return LoadedText(buffer: buffer, encoding: enc, lineEnding: detectLineEnding(head),
                                  isMapped: true, fileSize: size, looksBinary: looksBinary(head))
            }
            // Non-UTF-8 huge file: fall through and transcode in memory.
        }

        let data = try Data(contentsOf: resolved, options: size > (8 << 20) ? .alwaysMapped : [])
        return decode(data: data, forcedEncoding: options.forcedEncoding, fileSize: size)
    }

    /// For a memory-mapped buffer (`LoadedText.isMapped`): call when the file changed on disk,
    /// before reading the buffer again. If the file was truncated below the mapping, the pages
    /// past its new end are replaced with zeros so reading them can't crash (SIGBUS); returns true
    /// and the document should be treated as changed on disk (reload). Mapped storages also do
    /// this by themselves as soon as their file changes; this closes the remaining window.
    @discardableResult
    public func guardMappedStorageAgainstTruncation() -> Bool {
        var seen = Set<ObjectIdentifier>()
        var truncated = false
        var stack: [Node] = root.map { [$0] } ?? []
        while let n = stack.popLast() {
            let storage = n.piece.storage
            if storage.isMemoryMapped, seen.insert(ObjectIdentifier(storage)).inserted {
                if storage.guardAgainstTruncation() { truncated = true }
            }
            if let l = n.left { stack.append(l) }
            if let r = n.right { stack.append(r) }
        }
        return truncated
    }

    public static func decode(data: Data, forcedEncoding: TextEncoding? = nil, fileSize: Int? = nil) -> LoadedText {
        let bytes = [UInt8](data)
        let enc = forcedEncoding ?? detectEncoding(bytes, isPrefix: false)
        var utf8: [UInt8]
        switch enc {
        case .utf8:
            utf8 = bytes
        case .utf8BOM:
            utf8 = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? Array(bytes.dropFirst(3)) : bytes
        case .utf16LE, .utf16BE:
            let body = (bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])) ? Array(bytes.dropFirst(2)) : bytes
            utf8 = decodeUTF16Leniently(body, littleEndian: enc == .utf16LE)
        case .windowsLatin1:
            utf8 = decodeCP1252(bytes)
        }
        let probe = Array(utf8.prefix(64 * 1024))
        let ending = detectLineEnding(probe)
        if ending != .lf {
            utf8 = normalizeLineEndings(utf8)
        }
        return LoadedText(buffer: TextBuffer(bytes: utf8), encoding: enc, lineEnding: ending,
                          isMapped: false, fileSize: fileSize ?? bytes.count, looksBinary: looksBinary(probe))
    }

    /// Decodes UTF-16 without ever failing: unpaired surrogates become U+FFFD, and a trailing
    /// odd byte (truncated code unit) is kept as U+FFFD instead of being dropped.
    static func decodeUTF16Leniently(_ body: [UInt8], littleEndian: Bool) -> [UInt8] {
        let pairs = body.count / 2
        var units = [UInt16]()
        units.reserveCapacity(pairs)
        for i in 0..<pairs {
            let a = UInt16(body[2 * i]), b = UInt16(body[2 * i + 1])
            units.append(littleEndian ? (a | b << 8) : (a << 8 | b))
        }
        var s = String(decoding: units, as: UTF16.self)
        if body.count % 2 == 1 { s.append("\u{FFFD}") }
        return Array(s.utf8)
    }

    /// Windows-1252 code points for bytes 0x80...0x9F. Bytes undefined in CP1252 (0x81, 0x8D,
    /// 0x8F, 0x90, 0x9D) map to the identical C1 code point, as Latin-1 does, so they round-trip.
    static let cp1252High: [UInt32] = [
        0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
        0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
        0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
        0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
    ]

    static let cp1252Reverse: [UInt32: UInt8] = {
        var m: [UInt32: UInt8] = [:]
        for (i, cp) in cp1252High.enumerated() { m[cp] = UInt8(0x80 + i) }
        return m
    }()

    /// Decodes Windows-1252 byte-wise; never fails.
    static func decodeCP1252(_ bytes: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(bytes.count + bytes.count / 8)
        for c in bytes {
            if c < 0x80 { out.append(c); continue }
            let cp = (0x80...0x9F).contains(c) ? cp1252High[Int(c) - 0x80] : UInt32(c)
            out.append(contentsOf: Character(Unicode.Scalar(cp)!).utf8)
        }
        return out
    }

    /// Encodes to Windows-1252 (inverse of `decodeCP1252`); nil if a scalar has no CP1252 byte.
    static func encodeCP1252(_ s: String) -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(s.utf8.count)
        for u in s.unicodeScalars {
            let v = u.value
            if v < 0x80 || (0xA0...0xFF).contains(v) { out.append(UInt8(v)); continue }
            guard let b = cp1252Reverse[v] else { return nil }
            out.append(b)
        }
        return out
    }

    static func detectEncoding(_ b: [UInt8], isPrefix: Bool) -> TextEncoding {
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8BOM }
        if b.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if b.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        // Heuristic for BOM-less UTF-16: many NULs at alternating positions.
        if b.count >= 4 {
            let sample = b.prefix(512)
            var evenNul = 0, oddNul = 0
            for (i, c) in sample.enumerated() where c == 0 { if i % 2 == 0 { evenNul += 1 } else { oddNul += 1 } }
            let half = sample.count / 2
            if oddNul > half * 6 / 10 && evenNul < half / 10 { return .utf16LE }
            if evenNul > half * 6 / 10 && oddNul < half / 10 { return .utf16BE }
        }
        if isValidUTF8(b, allowTruncatedTail: isPrefix) { return .utf8 }
        return .windowsLatin1
    }

    static func isValidUTF8(_ b: [UInt8], allowTruncatedTail: Bool) -> Bool {
        var i = 0
        let n = b.count
        while i < n {
            let c = b[i]
            if c < 0x80 { i += 1; continue }
            let len: Int
            if c & 0xE0 == 0xC0 { len = 2; if c < 0xC2 { return false } }
            else if c & 0xF0 == 0xE0 { len = 3 }
            else if c & 0xF8 == 0xF0 { len = 4; if c > 0xF4 { return false } }
            else { return false }
            if i + len > n { return allowTruncatedTail }
            for k in 1..<len where b[i + k] & 0xC0 != 0x80 { return false }
            i += len
        }
        return true
    }

    static func detectLineEnding(_ b: [UInt8]) -> LineEnding {
        var crlf = 0, lf = 0, cr = 0
        var i = 0
        while i < b.count {
            if b[i] == 13 {
                if i + 1 < b.count && b[i + 1] == 10 { crlf += 1; i += 2; continue }
                cr += 1
            } else if b[i] == 10 {
                lf += 1
            }
            i += 1
        }
        if crlf > lf && crlf >= cr { return .crlf }
        if cr > lf && cr > crlf { return .cr }
        return .lf
    }

    static func normalizeLineEndings(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            if c == 13 {
                out.append(10)
                if i + 1 < b.count && b[i + 1] == 10 { i += 1 }
            } else {
                out.append(c)
            }
            i += 1
        }
        return out
    }

    static func looksBinary(_ b: [UInt8]) -> Bool {
        b.prefix(8192).contains(0)
    }

    // MARK: - Saving

    /// Writes the buffer, converting line endings and encoding.
    ///
    /// Normally writes a temporary file next to the target and renames it over the target, so a
    /// failed save never leaves a half-written file; the original's permissions, group, extended
    /// attributes (tags, Finder info, quarantine) and ACL are copied across. When replacing the
    /// file would change what it is — it has other hard links, belongs to another user, or sits in
    /// a folder we cannot create files in — the content is prepared in a temporary file first and
    /// then written into the existing file in place (not for memory-mapped buffers).
    /// `rawLineEndings`: write bytes exactly as stored (used for memory-mapped files).
    public func write(to url: URL, encoding: TextEncoding, lineEnding: LineEnding, rawLineEndings: Bool = false) throws {
        let fm = FileManager.default
        let target = url.resolvingSymlinksInPath()
        let dir = target.deletingLastPathComponent()
        let existingAttrs = try? fm.attributesOfItem(atPath: target.path)

        // Memory-mapped buffers (`rawLineEndings`) read from the target itself: overwriting it in
        // place would pull the pages out from under them, so they always use a new file.
        if !rawLineEndings, let attrs = existingAttrs, Self.mustWriteInPlace(attrs, directory: dir) {
            let tmp = fm.temporaryDirectory.appendingPathComponent("fien-save-\(UUID().uuidString)")
            try writeNewFile(at: tmp, encoding: encoding, lineEnding: lineEnding, rawLineEndings: rawLineEndings)
            defer { try? fm.removeItem(at: tmp) }
            try Self.copyContents(of: tmp, intoExisting: target)
            return
        }

        let tmp = dir.appendingPathComponent(".\(target.lastPathComponent).fien-\(UUID().uuidString.prefix(8))")
        try writeNewFile(at: tmp, encoding: encoding, lineEnding: lineEnding, rawLineEndings: rawLineEndings)
        if let attrs = existingAttrs {
            _ = copyfile(target.path, tmp.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
            var keep: [FileAttributeKey: Any] = [:]
            if let perms = attrs[.posixPermissions] { keep[.posixPermissions] = perms }
            if let group = attrs[.groupOwnerAccountID] { keep[.groupOwnerAccountID] = group }
            try? fm.setAttributes(keep, ofItemAtPath: tmp.path)
        }
        if rename(tmp.path, target.path) != 0 {
            let err = String(cString: strerror(errno))
            try? fm.removeItem(at: tmp)
            throw BufferError.io(err)
        }
    }

    /// Whether replacing the file with a new one would change it beyond its content.
    static func mustWriteInPlace(_ attrs: [FileAttributeKey: Any], directory: URL) -> Bool {
        if let links = attrs[.referenceCount] as? NSNumber, links.intValue > 1 { return true }
        if let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value != getuid() { return true }
        return !FileManager.default.isWritableFile(atPath: directory.path)
    }

    /// Overwrites `target`'s content with `source`'s, keeping the file itself (inode, owner, links).
    static func copyContents(of source: URL, intoExisting target: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output: FileHandle
        do { output = try FileHandle(forWritingTo: target) } catch {
            throw BufferError.io("You don't have permission to write \(target.lastPathComponent).")
        }
        defer { try? output.close() }
        try output.truncate(atOffset: 0)
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
    }

    /// Writes the converted content to a new file at `path`. Removes it on failure.
    private func writeNewFile(at tmp: URL, encoding: TextEncoding, lineEnding: LineEnding, rawLineEndings: Bool) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw BufferError.io("Cannot create temporary file in \(tmp.deletingLastPathComponent().path)")
        }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            switch encoding {
            case .utf8, .utf8BOM:
                if encoding == .utf8BOM { try handle.write(contentsOf: [0xEF, 0xBB, 0xBF] as [UInt8]) }
                var pending = [UInt8]()
                pending.reserveCapacity(1 << 20)
                var writeError: Error?
                let convert = !rawLineEndings && lineEnding != .lf
                let eol = lineEnding.bytes
                forEachChunk { chunk in
                    if convert {
                        for c in chunk {
                            if c == 10 { pending.append(contentsOf: eol) } else { pending.append(c) }
                        }
                    } else {
                        pending.append(contentsOf: chunk)
                    }
                    if pending.count >= 1 << 20 {
                        do { try handle.write(contentsOf: pending) } catch { writeError = error; return false }
                        pending.removeAll(keepingCapacity: true)
                    }
                    return true
                }
                if let writeError { throw writeError }
                if !pending.isEmpty { try handle.write(contentsOf: pending) }
            case .utf16LE, .utf16BE, .windowsLatin1:
                var s = string
                if !rawLineEndings && lineEnding != .lf {
                    s = s.replacingOccurrences(of: "\n", with: String(decoding: lineEnding.bytes, as: UTF8.self))
                }
                let data: Data?
                switch encoding {
                case .utf16LE: data = s.data(using: .utf16LittleEndian).map { Data([0xFF, 0xFE]) + $0 }
                case .utf16BE: data = s.data(using: .utf16BigEndian).map { Data([0xFE, 0xFF]) + $0 }
                default: data = Self.encodeCP1252(s).map { Data($0) }
                }
                guard let data else { throw BufferError.encoding("The text cannot be represented in \(encoding.displayName).") }
                try handle.write(contentsOf: data)
            }
            try handle.synchronize()
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }
}
