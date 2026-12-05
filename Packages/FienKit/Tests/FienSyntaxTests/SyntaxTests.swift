import Testing
import FienBuffer
@testable import FienSyntax

let samples: [String: String] = [
    "swift": "import Foundation\n// comment\nstruct A { let x: Int = 1; func f() -> String { \"hi\" } }\n",
    "javascript": "const x = 1; // c\nfunction f(a) { return `s${a}`; }\nclass K {}\n",
    "typescript": "interface I { a: number }\nconst f = (x: string): void => {}\n",
    "tsx": "const A = () => <div className=\"x\">hi</div>;\n",
    "python": "import os\n# c\ndef f(x):\n    return 'a'\nclass K: pass\n",
    "go": "package main\nimport \"fmt\"\nfunc main() { fmt.Println(1) }\n",
    "rust": "use std::io;\nfn main() { let x: i32 = 5; println!(\"{}\", x); }\nstruct S;\n",
    "json": "{\"a\": [1, true, null, \"s\"]}\n",
    "html": "<html><body class=\"a\"><script>let x = 1;</script></body></html>\n",
    "css": "body { color: red; } .a > b { margin: 0 }\n",
    "bash": "#!/bin/bash\nif [ -f x ]; then echo \"hi\"; fi\n",
    "markdown": "# Title\n\nSome *em* and `code`.\n\n```swift\nlet x = 1\n```\n",
    "yaml": "a: 1\nb: [x, y]\n# c\n",
    "toml": "[pkg]\nname = \"x\"\nv = 1\n",
    "c": "#include <stdio.h>\nint main(void) { return 0; }\n",
]

@MainActor @Test(arguments: Array(samples.keys).sorted())
func grammarLoadsAndHighlights(_ name: String) throws {
    let g = try #require(GrammarRegistry.grammar(named: name))
    #expect(g.highlights != nil, "highlights query failed to compile for \(name)")
    let buf = TextBuffer(samples[name]!)
    let h = try #require(SyntaxHighlighter(grammarName: name, buffer: buf))
    let spans = h.highlights(in: 0..<buf.length)
    #expect(!spans.isEmpty, "no highlights for \(name)")
}

@MainActor @Test func incrementalEdit() throws {
    var buf = TextBuffer("let a = 1\n")
    let h = try #require(SyntaxHighlighter(grammarName: "swift", buffer: buf))
    let old = buf
    buf.insert("// hi\n", at: 0)
    h.apply(edits: [SyntaxEdit(startByte: 0, oldEndByte: 0, newEndByte: 6, start: .init(line: 0, column: 0), oldEnd: .init(line: 0, column: 0), newEnd: .init(line: 1, column: 0))], newBuffer: buf)
    _ = old
    let spans = h.highlights(in: 0..<buf.length)
    #expect(spans.contains { $0.capture.hasPrefix("comment") && $0.range == 0..<5 })
    #expect(spans.contains { $0.capture.hasPrefix("keyword") && $0.range == 6..<9 })
}

@MainActor @Test func markdownInjection() throws {
    let buf = TextBuffer(samples["markdown"]!)
    let h = try #require(SyntaxHighlighter(grammarName: "markdown", buffer: buf))
    let spans = h.highlights(in: 0..<buf.length)
    let letOffset = buf.string.range(of: "let x")!.lowerBound.utf16Offset(in: buf.string)
    #expect(spans.contains { $0.range.lowerBound == letOffset && $0.capture.hasPrefix("keyword") })
    #expect(spans.contains { $0.capture.contains("emphasis") || $0.capture.contains("italic") })
}

@MainActor @Test func symbols() throws {
    let buf = TextBuffer("struct A {\n  func f() {}\n}\nfunc g() {}\n")
    let h = try #require(SyntaxHighlighter(grammarName: "swift", buffer: buf))
    let names = h.symbols().map(\.name)
    #expect(names.contains("A") && names.contains("g"))
    let py = TextBuffer("def foo():\n  pass\nclass Bar:\n  def baz(self): pass\n")
    let hp = try #require(SyntaxHighlighter(grammarName: "python", buffer: py))
    #expect(Set(hp.symbols().map(\.name)) == ["foo", "Bar", "baz"])
}
