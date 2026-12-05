import Foundation
import Synchronization

/// The rules of one ignore file, applying to paths below `base`.
struct RuleGroup: Sendable {
    /// Repo-relative directory of the ignore file, with a trailing `/` (empty for the repo root).
    var base: [UInt8]
    var rules: [IgnoreRule]

    init(base: [UInt8], rules: [IgnoreRule]) {
        self.base = base
        self.rules = rules
    }

    init(base: [UInt8], text: String) {
        self.base = base
        var rules: [IgnoreRule] = []
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            if let r = IgnoreRule(line: line) { rules.append(r) }
        }
        self.rules = rules
    }

    static func load(file: String, base: [UInt8]) -> RuleGroup? {
        guard let data = FileManager.default.contents(atPath: file), !data.isEmpty else { return nil }
        let g = RuleGroup(base: base, text: String(decoding: data, as: UTF8.self))
        return g.rules.isEmpty ? nil : g
    }
}

/// Evaluates `groups` (ordered lowest to highest precedence) against a repo-relative path.
/// Returns true/false when some rule decided, nil when no rule matched.
@inline(__always)
func evaluateIgnore(
    _ groups: [RuleGroup], path: UnsafeBufferPointer<UInt8>, basenameStart: Int, isDirectory: Bool
) -> Bool? {
    var gi = groups.count - 1
    while gi >= 0 {
        let g = groups[gi]
        gi -= 1
        let bc = g.base.count
        if bc > 0 {
            // The walker guarantees the base is a prefix; verify for the public API path.
            if path.count <= bc { continue }
            let ok = g.base.withUnsafeBufferPointer { memcmp($0.baseAddress!, path.baseAddress!, bc) == 0 }
            if !ok { continue }
        }
        let sub = bc == 0 ? path : UnsafeBufferPointer(rebasing: path[bc...])
        let bs = basenameStart - bc
        var ri = g.rules.count - 1
        while ri >= 0 {
            let r = g.rules[ri]
            if r.matches(path: sub, basenameStart: bs, isDirectory: isDirectory) {
                return !r.negated
            }
            ri -= 1
        }
    }
    return nil
}

/// Gitignore semantics: hierarchical `.gitignore` files (nested ones apply to their subtree and
/// take precedence), `.git/info/exclude`, and extra patterns that take precedence over all of
/// them. If `root` is inside a git repository, `.gitignore` files between the repository root
/// and `root` also apply. The `.git` directory is always ignored.
///
/// Nested `.gitignore` files are loaded lazily and cached; the matcher is cheap to copy and
/// safe to share across threads.
public struct IgnoreMatcher: Sendable {
    public let root: URL
    /// Root path relative to the repository root, with trailing `/` (empty if root is the repo root
    /// or not in a repo).
    let rootPrefix: [UInt8]
    /// Groups that apply to everything under root: info/exclude, ancestors' and root's .gitignore.
    let baseGroups: [RuleGroup]
    let extras: RuleGroup?
    let respectGitignore: Bool
    private let cache: GroupCache

    public init(root: URL, extraPatterns: [String] = []) {
        self.init(root: root, extraPatterns: extraPatterns, respectGitignore: true)
    }

    init(root: URL, extraPatterns: [String], respectGitignore: Bool) {
        let root = root.standardizedFileURL
        self.root = root
        self.respectGitignore = respectGitignore
        self.cache = GroupCache()
        let rootPath = root.path(percentEncoded: false).trimmingTrailingSlashes()

        var groups: [RuleGroup] = []
        var prefix: [UInt8] = []
        if respectGitignore {
            // Find the enclosing repository.
            var repo: String? = nil
            var dir = rootPath
            while true {
                if FileManager.default.fileExists(atPath: dir + "/.git") { repo = dir; break }
                let parent = (dir as NSString).deletingLastPathComponent
                if parent == dir || parent.isEmpty { break }
                dir = parent
            }
            let repoRoot = repo ?? rootPath
            var isDir: ObjCBool = false
            if repo != nil, FileManager.default.fileExists(atPath: repoRoot + "/.git", isDirectory: &isDir), isDir.boolValue,
               let g = RuleGroup.load(file: repoRoot + "/.git/info/exclude", base: []) {
                groups.append(g)
            }
            // .gitignore files from the repo root down to the walk root.
            if repoRoot != rootPath, rootPath.hasPrefix(repoRoot + "/") || repoRoot == "/" {
                let relStart = repoRoot == "/" ? rootPath.dropFirst() : rootPath.dropFirst(repoRoot.count + 1)
                let comps = relStart.split(separator: "/")
                var cur = repoRoot
                var base = ""
                if let g = RuleGroup.load(file: cur + "/.gitignore", base: []) { groups.append(g) }
                for c in comps {
                    cur = cur == "/" ? "/" + c : cur + "/" + c
                    base += c + "/"
                    if let g = RuleGroup.load(file: cur + "/.gitignore", base: Array(base.utf8)) { groups.append(g) }
                }
                prefix = Array(base.utf8)
            } else if let g = RuleGroup.load(file: rootPath + "/.gitignore", base: []) {
                groups.append(g)
            }
        }
        self.rootPrefix = prefix
        self.baseGroups = groups
        let extraRules = extraPatterns.compactMap { IgnoreRule(line: Substring($0)) }
        self.extras = extraRules.isEmpty ? nil : RuleGroup(base: prefix, rules: extraRules)
    }

    /// Whether `relativePath` (relative to `root`, `/`-separated) is ignored, taking ignored
    /// ancestor directories into account.
    public func isIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        let comps = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        if comps.isEmpty { return false }
        if comps.contains(".git") { return true }
        var groups = baseGroups
        var rel = ""
        let rootPath = root.path(percentEncoded: false).trimmingTrailingSlashes()
        for (i, c) in comps.enumerated() {
            let isLast = i == comps.count - 1
            rel = rel.isEmpty ? String(c) : rel + "/" + c
            if decide(groups, rootRelative: rel, isDirectory: isLast ? isDirectory : true) { return true }
            if !isLast, respectGitignore {
                if let g = cache.group(forRootRelativeDir: rel, rootPath: rootPath, rootPrefix: rootPrefix) {
                    groups.append(g)
                }
            }
        }
        return false
    }

    /// Decision for a single path given the applicable gitignore groups (extras added here).
    func decide(_ groups: [RuleGroup], rootRelative: String, isDirectory: Bool) -> Bool {
        var full = rootPrefix
        full.append(contentsOf: rootRelative.utf8)
        return full.withUnsafeBufferPointer { buf in
            decide(groups, repoRelative: buf, basenameStart: basenameStart(buf), isDirectory: isDirectory)
        }
    }

    @inline(__always)
    func decide(
        _ groups: [RuleGroup], repoRelative path: UnsafeBufferPointer<UInt8>, basenameStart: Int, isDirectory: Bool
    ) -> Bool {
        if let extras, let d = evaluateIgnore([extras], path: path, basenameStart: basenameStart, isDirectory: isDirectory) {
            return d
        }
        if groups.isEmpty { return false }
        return evaluateIgnore(groups, path: path, basenameStart: basenameStart, isDirectory: isDirectory) ?? false
    }
}

/// Thread-safe cache of nested `.gitignore` groups keyed by root-relative directory.
final class GroupCache: Sendable {
    private let storage = Mutex<[String: RuleGroup?]>([:])

    func group(forRootRelativeDir rel: String, rootPath: String, rootPrefix: [UInt8]) -> RuleGroup? {
        if let hit = storage.withLock({ $0[rel] }) { return hit }
        var base = rootPrefix
        base.append(contentsOf: rel.utf8)
        base.append(UInt8(ascii: "/"))
        let g = RuleGroup.load(file: rootPath + "/" + rel + "/.gitignore", base: base)
        storage.withLock { $0[rel] = .some(g) }
        return g
    }
}

extension String {
    func trimmingTrailingSlashes() -> String {
        var s = self
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s
    }
}
