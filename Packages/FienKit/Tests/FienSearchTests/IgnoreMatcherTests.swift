import Foundation
import Testing
@testable import FienSearch

@Suite struct IgnoreMatcherTests {
    @Test func basenamePatternsMatchAtAnyDepth() throws {
        let (_, m) = try matcher("*.log\nbuild\n")
        #expect(m.isIgnored(relativePath: "a.log", isDirectory: false))
        #expect(m.isIgnored(relativePath: "x/y/z.log", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "a.log.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "build", isDirectory: true))
        #expect(m.isIgnored(relativePath: "src/build", isDirectory: false))
        #expect(m.isIgnored(relativePath: "src/build/out.o", isDirectory: false))  // ancestor ignored
        #expect(!m.isIgnored(relativePath: "builder", isDirectory: true))
    }

    @Test func commentsAndBlankLines() throws {
        let (_, m) = try matcher("# comment\n\n   \n\\#hash\nfoo # not a comment\n")
        #expect(!m.isIgnored(relativePath: "# comment", isDirectory: false))
        #expect(m.isIgnored(relativePath: "#hash", isDirectory: false))
        #expect(m.isIgnored(relativePath: "foo # not a comment", isDirectory: false))
    }

    @Test func trailingSpacesStrippedUnlessEscaped() throws {
        let (_, m) = try matcher("trail   \nkeep\\ \n")
        #expect(m.isIgnored(relativePath: "trail", isDirectory: false))
        #expect(m.isIgnored(relativePath: "keep ", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "keep", isDirectory: false))
    }

    @Test func negation() throws {
        let (_, m) = try matcher("*.log\n!important.log\n")
        #expect(m.isIgnored(relativePath: "a.log", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "important.log", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "deep/important.log", isDirectory: false))
    }

    @Test func lastMatchWins() throws {
        let (_, m) = try matcher("!a.txt\n*.txt\n")
        #expect(m.isIgnored(relativePath: "a.txt", isDirectory: false))
    }

    @Test func cannotReincludeInsideIgnoredDirectory() throws {
        let (_, m) = try matcher("logs/\n!logs/keep.txt\n")
        #expect(m.isIgnored(relativePath: "logs/keep.txt", isDirectory: false))
    }

    @Test func reincludeWithTrailingDoubleStar() throws {
        // `dir/**` ignores the contents, not the dir itself, so negation works.
        let (_, m) = try matcher("logs/**\n!logs/keep.txt\n")
        #expect(m.isIgnored(relativePath: "logs/a.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "logs/keep.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "logs", isDirectory: true))
    }

    @Test func whitelistPattern() throws {
        let (_, m) = try matcher("/*\n!/src\n!/README.md\n")
        #expect(m.isIgnored(relativePath: "other.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "lib", isDirectory: true))
        #expect(!m.isIgnored(relativePath: "src", isDirectory: true))
        #expect(!m.isIgnored(relativePath: "src/main.swift", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "README.md", isDirectory: false))
    }

    @Test func directoryOnly() throws {
        let (_, m) = try matcher("cache/\n")
        #expect(m.isIgnored(relativePath: "cache", isDirectory: true))
        #expect(!m.isIgnored(relativePath: "cache", isDirectory: false))
        #expect(m.isIgnored(relativePath: "a/cache", isDirectory: true))
        #expect(m.isIgnored(relativePath: "a/cache/file", isDirectory: false))
    }

    @Test func leadingSlashAnchors() throws {
        let (_, m) = try matcher("/root.txt\n")
        #expect(m.isIgnored(relativePath: "root.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "sub/root.txt", isDirectory: false))
    }

    @Test func middleSlashAnchors() throws {
        let (_, m) = try matcher("doc/frotz\n")
        #expect(m.isIgnored(relativePath: "doc/frotz", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "a/doc/frotz", isDirectory: false))
    }

    @Test func starDoesNotCrossSlash() throws {
        let (_, m) = try matcher("foo/*.c\n")
        #expect(m.isIgnored(relativePath: "foo/a.c", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "foo/bar/a.c", isDirectory: false))
    }

    @Test func questionMarkAndClasses() throws {
        let (_, m) = try matcher("file?.txt\n[abc]x\n[!0-9]y\n[a-c][0-9]z\n")
        #expect(m.isIgnored(relativePath: "file1.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "file12.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "file.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "bx", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "dx", isDirectory: false))
        #expect(m.isIgnored(relativePath: "qy", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "5y", isDirectory: false))
        #expect(m.isIgnored(relativePath: "b7z", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "d7z", isDirectory: false))
    }

    @Test func questionMarkMatchesOneUnicodeCharacter() throws {
        let (_, m) = try matcher("caf?.txt\n")
        #expect(m.isIgnored(relativePath: "café.txt", isDirectory: false))
    }

    @Test func leadingDoubleStar() throws {
        let (_, m) = try matcher("**/foo\n**/bar/baz\n")
        #expect(m.isIgnored(relativePath: "foo", isDirectory: false))
        #expect(m.isIgnored(relativePath: "a/b/foo", isDirectory: true))
        #expect(m.isIgnored(relativePath: "bar/baz", isDirectory: false))
        #expect(m.isIgnored(relativePath: "x/bar/baz", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "x/bar/qux", isDirectory: false))
    }

    @Test func middleDoubleStar() throws {
        let (_, m) = try matcher("a/**/b\n")
        #expect(m.isIgnored(relativePath: "a/b", isDirectory: false))
        #expect(m.isIgnored(relativePath: "a/x/b", isDirectory: false))
        #expect(m.isIgnored(relativePath: "a/x/y/b", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "z/a/x/b", isDirectory: false))
    }

    @Test func trailingDoubleStar() throws {
        let (_, m) = try matcher("abc/**\n")
        #expect(m.isIgnored(relativePath: "abc/x", isDirectory: false))
        #expect(m.isIgnored(relativePath: "abc/x/y", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "abc", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "q/abc/x", isDirectory: false))
    }

    @Test func escapedCharacters() throws {
        let (_, m) = try matcher("\\!bang\n\\*star\nq\\?\n")
        #expect(m.isIgnored(relativePath: "!bang", isDirectory: false))
        #expect(m.isIgnored(relativePath: "*star", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "xstar", isDirectory: false))
        #expect(m.isIgnored(relativePath: "q?", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "qx", isDirectory: false))
    }

    @Test func dotGitAlwaysIgnored() throws {
        let (_, m) = try matcher("")
        #expect(m.isIgnored(relativePath: ".git", isDirectory: true))
        #expect(m.isIgnored(relativePath: ".git/config", isDirectory: false))
        #expect(m.isIgnored(relativePath: "sub/.git", isDirectory: false))
        #expect(!m.isIgnored(relativePath: ".github/workflows/x.yml", isDirectory: false))
    }

    @Test func nestedGitignoreAppliesToSubtreeAndOverridesParent() throws {
        let t = try TempTree([
            ".gitignore": "*.tmp\n",
            "sub/.gitignore": "!keep.tmp\nlocal.txt\n/anchored.txt\n",
        ])
        let m = IgnoreMatcher(root: t.url)
        #expect(m.isIgnored(relativePath: "a.tmp", isDirectory: false))
        #expect(m.isIgnored(relativePath: "keep.tmp", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "sub/keep.tmp", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "sub/deeper/keep.tmp", isDirectory: false))
        #expect(m.isIgnored(relativePath: "sub/other.tmp", isDirectory: false))
        #expect(m.isIgnored(relativePath: "sub/local.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "sub/x/local.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "local.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "sub/anchored.txt", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "sub/x/anchored.txt", isDirectory: false))
    }

    @Test func gitInfoExcludeAndParentRepoGitignore() throws {
        let t = try TempTree([
            ".git/info/exclude": "secret.txt\n",
            ".gitignore": "packages/app/dist/\n*.bak\n",
            "packages/app/src/a.swift": "",
        ])
        // Walk root is a subdirectory of the repo.
        let m = IgnoreMatcher(root: t.url.appending(path: "packages/app"))
        #expect(m.isIgnored(relativePath: "secret.txt", isDirectory: false))
        #expect(m.isIgnored(relativePath: "dist", isDirectory: true))
        #expect(m.isIgnored(relativePath: "src/old.bak", isDirectory: false))
        #expect(!m.isIgnored(relativePath: "src/a.swift", isDirectory: false))
    }

    @Test func extraPatternsTakePrecedence() throws {
        let (_, m) = try matcher("*.env\n", extra: ["node_modules", "!.env"])
        #expect(m.isIgnored(relativePath: "node_modules", isDirectory: true))
        #expect(m.isIgnored(relativePath: "a/node_modules/x.js", isDirectory: false))
        #expect(m.isIgnored(relativePath: "prod.env", isDirectory: false))
        #expect(!m.isIgnored(relativePath: ".env", isDirectory: false))
    }

    @Test func crlfGitignore() throws {
        let (_, m) = try matcher("*.o\r\nbin/\r\n")
        #expect(m.isIgnored(relativePath: "x.o", isDirectory: false))
        #expect(m.isIgnored(relativePath: "bin", isDirectory: true))
    }

    @Test func globPatternHelpers() {
        let g = GlobPattern("*.swift")!
        #expect(g.matches(relativePath: "a/b/c.swift", isDirectory: false))
        #expect(!g.matches(relativePath: "a/b/c.swiftx", isDirectory: false))
        let s = GlobPattern("src/**")!
        #expect(s.matchesPathOrAncestor(relativePath: "src/a/b.txt", isDirectory: false))
        #expect(!s.matchesPathOrAncestor(relativePath: "lib/a/b.txt", isDirectory: false))
        #expect(GlobPattern("# comment") == nil)
        #expect(GlobPattern("") == nil)
    }
}
