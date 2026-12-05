import Foundation

public enum SearchReplace {
    /// Replaces every match in `text`. In regex mode the replacement is an NSRegularExpression
    /// template (`$0`, `$1`, ...; `\$` for a literal dollar); in literal mode it is inserted
    /// verbatim. `^`/`$` match at line boundaries. Returns the new text and the replacement count.
    /// An invalid regex or empty pattern returns the text unchanged with count 0.
    public static func replace(in text: String, options: SearchOptions, with replacement: String) -> (text: String, count: Int) {
        guard !options.pattern.isEmpty, let re = try? regex(for: options) else { return (text, 0) }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let template = options.isRegex ? replacement : NSRegularExpression.escapedTemplate(for: replacement)
        let matches = re.matches(in: text, options: [], range: full)
        if matches.isEmpty { return (text, 0) }
        let out = NSMutableString(capacity: ns.length)
        var last = 0
        for m in matches {
            out.append(ns.substring(with: NSRange(location: last, length: m.range.location - last)))
            out.append(re.replacementString(for: m, in: text, offset: 0, template: template))
            last = m.range.location + m.range.length
        }
        out.append(ns.substring(from: last))
        return (out as String, matches.count)
    }

    /// Rewrites files on disk atomically, as UTF-8, preserving POSIX permissions. Files in `skip`
    /// (e.g. open in the editor with unsaved changes) and files that are not valid UTF-8 are left
    /// untouched. Returns the total number of replacements.
    public static func replaceInFiles(_ files: [URL], options: SearchOptions, with replacement: String, skip: Set<URL>) throws -> Int {
        guard !options.pattern.isEmpty else { return 0 }
        _ = try regex(for: options)  // surface invalid patterns as errors
        let skipPaths = Set(skip.map { $0.standardizedFileURL.path(percentEncoded: false) })
        var total = 0
        for url in files {
            let path = url.standardizedFileURL.path(percentEncoded: false)
            if skipPaths.contains(path) { continue }
            let data = try Data(contentsOf: url)
            if data.count > options.maxFileSizeBytes { continue }
            guard let text = String(data: data, encoding: .utf8) else { continue }
            let (newText, count) = replace(in: text, options: options, with: replacement)
            guard count > 0 else { continue }
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            try Data(newText.utf8).write(to: url, options: .atomic)
            if let perms = attrs?[.posixPermissions] {
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: path)
            }
            total += count
        }
        return total
    }

    static func regex(for o: SearchOptions) throws -> NSRegularExpression {
        var pattern = o.isRegex ? o.pattern : NSRegularExpression.escapedPattern(for: o.pattern)
        if o.wholeWord { pattern = wholeWordPattern(pattern, literal: o.isRegex ? nil : o.pattern) }
        var opts: NSRegularExpression.Options = [.anchorsMatchLines]
        if !o.caseSensitive { opts.insert(.caseInsensitive) }
        do {
            return try NSRegularExpression(pattern: pattern, options: opts)
        } catch {
            throw SearchError.invalidRegex(pattern: o.pattern, message: error.localizedDescription)
        }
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
