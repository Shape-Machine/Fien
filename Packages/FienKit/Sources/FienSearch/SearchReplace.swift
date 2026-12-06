import Foundation

public enum SearchReplace {
    /// One replacement: a UTF-8 byte range of the searched text and the text to put there.
    public struct Edit: Sendable, Hashable {
        public let range: Range<Int>
        public let text: String
    }

    /// The replacements for every match in `text`, found with the same matcher project search
    /// uses (`CompiledMatcher`: same engine, case folding, whole-word and anchor semantics), so a
    /// replace changes exactly the matches search reports. Zero-length matches are skipped, as
    /// they are in search and in the editor. In regex mode the replacement is an
    /// NSRegularExpression template (`$0`, `$1`, ...; `\$` for a literal dollar), expanded against
    /// the match in its context (lookaround works); in literal mode it is inserted verbatim.
    /// Ranges are sorted, non-overlapping UTF-8 byte offsets into `text`.
    public static func edits(in text: String, options: SearchOptions, with replacement: String) throws -> [Edit] {
        guard !options.pattern.isEmpty else { return [] }
        let matcher = try CompiledMatcher(options)
        var t = text
        return t.withUTF8 { edits(in: $0, matcher: matcher, options: options, replacement: replacement) }
    }

    static func edits(in bytes: UnsafeBufferPointer<UInt8>, matcher: CompiledMatcher, options: SearchOptions, replacement: String) -> [Edit] {
        guard bytes.count > 0 else { return [] }
        if let re = matcher.regex {
            // A literal pattern that needed ICU (non-ASCII, case-insensitive) takes the
            // replacement verbatim.
            let template = options.isRegex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
            var texts: [String] = []
            let ranges = matcher.matchRanges(bytes) { m, str in
                texts.append(re.replacementString(for: m, in: str, offset: 0, template: template))
            }
            return zip(ranges, texts).map { Edit(range: $0, text: $1) }
        }
        let ranges = matcher.matchRanges(bytes)
        // Byte-level literal match. A regex-mode pattern without metacharacters still gets its
        // template expanded (`$0`, `\$`); there are no groups or lookaround to worry about.
        if options.isRegex, replacement.contains(where: { $0 == "$" || $0 == "\\" }),
           let expander = try? NSRegularExpression(pattern: "(?s).+") {
            return ranges.map { r in
                let matched = decodeText(UnsafeBufferPointer(rebasing: bytes[r]))
                let len = (matched as NSString).length
                var whole = NSRange(location: 0, length: len)
                let m = NSTextCheckingResult.regularExpressionCheckingResult(
                    ranges: &whole, count: 1, regularExpression: expander)
                return Edit(range: r, text: expander.replacementString(for: m, in: matched, offset: 0, template: replacement))
            }
        }
        return ranges.map { Edit(range: $0, text: replacement) }
    }

    /// Replaces every match in `text` (see `edits(in:options:with:)`). Returns the new text and
    /// the replacement count. An invalid regex or empty pattern returns the text unchanged with count 0.
    public static func replace(in text: String, options: SearchOptions, with replacement: String) -> (text: String, count: Int) {
        guard let edits = try? edits(in: text, options: options, with: replacement), !edits.isEmpty else { return (text, 0) }
        return (apply(edits, to: Array(text.utf8)), edits.count)
    }

    static func apply(_ edits: [Edit], to bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var last = 0
        for e in edits {
            out.append(contentsOf: bytes[last..<e.range.lowerBound])
            out.append(contentsOf: e.text.utf8)
            last = e.range.upperBound
        }
        out.append(contentsOf: bytes[last...])
        return String(decoding: out, as: UTF8.self)
    }

    /// A file a bulk replace did not change, and why.
    public struct Failure: Sendable, Hashable {
        public let url: URL
        public let reason: String
    }

    /// The outcome of `replaceInFiles`.
    public struct Summary: Sendable {
        /// Files that were rewritten, with the number of replacements in each.
        public var replacedFiles: [(url: URL, count: Int)] = []
        /// Files that matched (or were meant to be replaced) but could not be changed.
        public var failures: [Failure] = []
        public var replacements: Int { replacedFiles.reduce(0) { $0 + $1.count } }
        public init() {}
    }

    /// Rewrites files on disk. Never stops part-way: a file that can't be read, decoded or
    /// written is recorded in `failures` and the rest are still processed. Only an invalid
    /// pattern throws (before anything is touched).
    ///
    /// - Matching is the same as project search (`edits(in:...)`), on the text the editor would
    ///   show: a UTF-8 BOM is not part of the searched text and is written back unchanged.
    /// - Symlinks are written through: the resolved target is rewritten (atomically, in its own
    ///   directory), so the link stays a link. When `roots` is non-empty, a file whose resolved
    ///   path lies outside every root is not touched and is reported as a failure, so a bulk
    ///   replace can't silently edit files outside the project through a link.
    /// - The target's POSIX permissions are preserved; read-only files are reported, not replaced.
    /// - Files in `skip` (e.g. open in the editor), files that are not valid UTF-8 and files with
    ///   NUL bytes (UTF-16, binary) are left untouched without a failure. Duplicate URLs
    ///   (including two links to the same target) are replaced once.
    public static func replaceFiles(_ files: [URL], options: SearchOptions, with replacement: String,
                                    skip: Set<URL> = [], roots: [URL] = []) throws -> Summary {
        var summary = Summary()
        guard !options.pattern.isEmpty else { return summary }
        let matcher = try CompiledMatcher(options)
        let fm = FileManager.default
        let skipPaths = Set(skip.map { $0.standardizedFileURL.path(percentEncoded: false) })
        let rootPaths = roots.map { MultiRootSearch.identity(of: $0).trimmingTrailingSlashes() }
        var done = Set<String>()
        for url in files {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            if skipPaths.contains(path) { continue }
            let target = MultiRootSearch.identity(of: url)
            guard done.insert(target).inserted else { continue }
            if !rootPaths.isEmpty, !rootPaths.contains(where: { $0 == "/" || target.hasPrefix($0 + "/") }) {
                summary.failures.append(Failure(url: url, reason: "links to a file outside the project (\(target))"))
                continue
            }
            let targetURL = URL(filePath: target, directoryHint: .notDirectory)
            let data: Data
            do {
                data = try Data(contentsOf: targetURL)
            } catch {
                summary.failures.append(Failure(url: url, reason: "couldn’t be read: \(reason(error))"))
                continue
            }
            if data.count > options.maxFileSizeBytes { continue }
            // UTF-16 (BOM-less ASCII-ish UTF-16 is technically valid UTF-8 with NULs) and binary
            // files are never rewritten: writing them back as UTF-8 would change their encoding.
            if data.prefix(8192).contains(0) { continue }
            let bom = data.starts(with: [0xEF, 0xBB, 0xBF])
            let body = bom ? data.dropFirst(3) : data[...]
            let bytes = Array(body)
            guard String(validating: bytes, as: UTF8.self) != nil else { continue }
            let found = bytes.withUnsafeBufferPointer { edits(in: $0, matcher: matcher, options: options, replacement: replacement) }
            guard !found.isEmpty else { continue }
            if !fm.isWritableFile(atPath: target) {
                summary.failures.append(Failure(url: url, reason: "is read-only"))
                continue
            }
            var out = Data()
            if bom { out.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
            out.append(Data(apply(found, to: bytes).utf8))
            let attrs = try? fm.attributesOfItem(atPath: target)
            do {
                try out.write(to: targetURL, options: .atomic)
            } catch {
                summary.failures.append(Failure(url: url, reason: "couldn’t be written: \(reason(error))"))
                continue
            }
            if let perms = attrs?[.posixPermissions] {
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: target)
            }
            summary.replacedFiles.append((url, found.count))
        }
        return summary
    }

    /// Convenience wrapper around `replaceFiles` returning only the replacement count (failures
    /// are dropped; use `replaceFiles` to report them).
    public static func replaceInFiles(_ files: [URL], options: SearchOptions, with replacement: String, skip: Set<URL>) throws -> Int {
        try replaceFiles(files, options: options, with: replacement, skip: skip).replacements
    }

    private static func reason(_ error: Error) -> String {
        let ns = error as NSError
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain,
           let code = POSIXErrorCode(rawValue: Int32(underlying.code)) {
            return String(cString: strerror(code.rawValue))
        }
        return ns.localizedDescription
    }
}

/// Wraps a regex so it only matches when not preceded/followed by a word character. For
/// literal searches, a side is only constrained if the literal's edge character is a word char.
func wholeWordPattern(_ pattern: String, literal: String?) -> String {
    func isWord(_ c: Character?) -> Bool {
        guard let c else { return false }
        return c.isLetter || c.isNumber || c == "_"
    }
    let pre = literal == nil || isWord(literal!.first) ? "(?<!\\w)" : ""
    let post = literal == nil || isWord(literal!.last) ? "(?!\\w)" : ""
    return pre + "(?:" + pattern + ")" + post
}

/// Regex template expansion for matches that were already found (e.g. by the editor's find
/// bar), evaluated in their context. Re-matching the matched text in isolation breaks any
/// pattern that depends on its surroundings (lookbehind, lookahead, `\b`, `^`/`$`) and leaves the
/// template unexpanded (a literal `$1` in the output); this re-runs the regex over the whole text
/// the matches were found in, restricted to each match's range with transparent, non-anchoring
/// bounds, so lookaround and anchors see exactly what they saw during the search.
public enum RegexTemplate {
    /// `matches` are sorted UTF-8 byte ranges into `text` (the same text, as a whole, that the
    /// search ran on). Returns one expansion per match, or nil where the regex doesn't match
    /// exactly that range.
    public static func expansions(regex: NSRegularExpression, text: [UInt8], matches: [Range<Int>], template: String) -> [String?] {
        guard !matches.isEmpty else { return [] }
        let str = String(decoding: text, as: UTF8.self)
        let ns = str as NSString
        var byte = 0, unit = 0
        func utf16(at target: Int) -> Int {
            if target < byte { byte = 0; unit = 0 }
            while byte < target, byte < text.count {
                let b = text[byte]
                let len = b < 0x80 ? 1 : b & 0xE0 == 0xC0 ? 2 : b & 0xF0 == 0xE0 ? 3 : 4
                unit += len == 4 ? 2 : 1
                byte += len
            }
            return unit
        }
        return matches.map { r in
            let lo = utf16(at: r.lowerBound)
            let hi = utf16(at: r.upperBound)
            guard hi <= ns.length else { return nil }
            let range = NSRange(location: lo, length: hi - lo)
            guard let m = regex.firstMatch(in: str, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range),
                  m.range == range else { return nil }
            return regex.replacementString(for: m, in: str, offset: 0, template: template)
        }
    }
}
