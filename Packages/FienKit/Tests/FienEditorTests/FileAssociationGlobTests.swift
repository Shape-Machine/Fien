import Testing
import Foundation
@testable import FienEditor

struct FileAssociationGlobTests {
    func detect(_ path: String, _ a: [String: String]) -> String? {
        LanguageRegistry.associated(path: path, associations: a)?.id
    }

    @Test func doubleStarMatchesZeroOrMoreFolders() {
        let a = ["emails/**/*.txt": "jinja"]
        #expect(detect("/p/emails/a.txt", a) == "jinja")
        #expect(detect("/p/emails/x/a.txt", a) == "jinja")
        #expect(detect("/p/emails/x/y/z/a.txt", a) == "jinja")
        #expect(detect("/p/other/a.txt", a) == nil)
        #expect(detect("/p/myemails/a.txt", a) == nil)   // matches at a folder boundary only
    }

    @Test func singleStarDoesNotCrossSlash() {
        let a = ["src/*.txt": "jinja"]
        #expect(detect("/p/src/a.txt", a) == "jinja")
        #expect(detect("/p/src/deep/a.txt", a) == nil)
        let q = ["src/?.txt": "jinja"]
        #expect(detect("/p/src/a.txt", q) == "jinja")
        #expect(detect("/p/src/ab.txt", q) == nil)
    }

    @Test func basenamePatterns() {
        let a = ["*.tpl": "jinja"]
        #expect(detect("/p/x/y/page.tpl", a) == "jinja")
        #expect(detect("/p/x/y/PAGE.TPL", a) == "jinja")   // case-insensitive, as before
        #expect(detect("/p/x.tpl/page.txt", a) == nil)
    }

    @Test func anchoredAndTrailingDoubleStar() {
        #expect(detect("/srv/app/templates/a/b.txt", ["/srv/app/**": "jinja"]) == "jinja")
        #expect(detect("/other/srv/app/b.txt", ["/srv/app/**": "jinja"]) == nil)
        #expect(detect("/p/templates/a/b/c.txt", ["templates/**": "jinja"]) == "jinja")
    }

    @Test func equalLengthTiesAreDeterministic() {
        // Both patterns are 5 characters and both match; the lexicographically smaller wins.
        let a = ["a.t*t": "jinja", "*.txt": "markdown"]
        for _ in 0..<20 {
            #expect(detect("/p/a.txt", a) == "markdown")   // "*.txt" < "a.t*t"
        }
        #expect(detect("/p/a.txt", ["?.txt": "jinja", "*.txt": "markdown"]) == "markdown")   // "*" < "?"
        // A longer matching pattern still wins over a shorter one.
        #expect(detect("/p/a.txt", ["*.txt": "markdown", "a.txt": "jinja"]) == "markdown")
        #expect(detect("/p/a.txt", ["*.txt": "markdown", "?.txt": "jinja", "a*.txt": "jinja"]) == "jinja")
    }
}

struct WellKnownFileNameTests {
    @Test(arguments: [(".kateproject", "json"), ("composer.lock", "json"), ("flake.lock", "json"),
                      ("Pipfile.lock", "json"), ("uv.lock", "toml"), ("poetry.lock", "toml"), ("pdm.lock", "toml")])
    func lockAndProjectFilesGetTheirLanguage(name: String, id: String) {
        #expect(LanguageRegistry.detect(fileName: name).id == id)
    }
}
