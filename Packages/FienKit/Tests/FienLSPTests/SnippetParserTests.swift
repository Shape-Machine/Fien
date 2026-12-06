import Testing
@testable import FienLSP

@Suite struct SnippetParserTests {
    func stops(_ r: (text: String, tabStops: [SnippetParser.TabStop])) -> [Int: [Range<Int>]] {
        Dictionary(uniqueKeysWithValues: r.tabStops.map { ($0.index, $0.ranges) })
    }

    @Test func plainText() {
        let r = SnippetParser.parse("hello")
        #expect(r.text == "hello")
        #expect(r.tabStops.count == 1)
        #expect(r.tabStops[0].index == 0)
        #expect(r.tabStops[0].ranges == [5..<5])
    }

    @Test func simpleTabStops() {
        let r = SnippetParser.parse("for $1 in $2 {\n\t$0\n}")
        #expect(r.text == "for  in  {\n\t\n}")
        #expect(r.tabStops.map(\.index) == [1, 2, 0])
        let s = stops(r)
        #expect(s[1] == [4..<4])
        #expect(s[2] == [8..<8])
        #expect(s[0] == [12..<12])
    }

    @Test func placeholdersAndMirrors() {
        let r = SnippetParser.parse("func ${1:name}(${2:args}) { $1 }")
        #expect(r.text == "func name(args) { name }")
        let s = stops(r)
        #expect(s[1] == [5..<9, 18..<22])
        #expect(s[2] == [10..<14])
        #expect(s[0] == [24..<24])
    }

    @Test func nested() {
        let r = SnippetParser.parse("${1:outer ${2:inner} end}$0")
        #expect(r.text == "outer inner end")
        let s = stops(r)
        #expect(s[1] == [0..<15])
        #expect(s[2] == [6..<11])
        #expect(s[0] == [15..<15])
        #expect(r.tabStops.map(\.index) == [1, 2, 0])
    }

    @Test func choice() {
        let r = SnippetParser.parse("${1|public,private,internal|} var")
        #expect(r.text == "public var")
        #expect(stops(r)[1] == [0..<6])
    }

    @Test func variables() {
        let r = SnippetParser.parse("// $TM_FILENAME ${TM_LINE_NUMBER} ${UNKNOWN:fallback} ${CLIPBOARD}",
                                    variables: ["TM_FILENAME": "a.swift", "TM_LINE_NUMBER": "7"])
        #expect(r.text == "// a.swift 7 fallback ")
    }

    @Test func escapes() {
        let r = SnippetParser.parse(#"cost \$5 \} \\ ${1:a\}b}"#)
        #expect(r.text == #"cost $5 } \ a}b"#)
        #expect(stops(r)[1] == [12..<15])
    }

    @Test func invalidDollarIsLiteral() {
        let r = SnippetParser.parse("price: $ and ${ and $")
        #expect(r.text == "price: $ and ${ and $")
    }

    @Test func utf8Offsets() {
        let r = SnippetParser.parse("é${1:🌍}x")
        #expect(r.text == "é🌍x")
        #expect(stops(r)[1] == [2..<6])
        #expect(stops(r)[0] == [7..<7])
    }

    @Test func transformIgnored() {
        let r = SnippetParser.parse("${1:foo} ${1/(.*)/${1:/upcase}/}")
        #expect(r.text == "foo foo")
    }

    @Test func bracedTabStop() {
        let r = SnippetParser.parse("a${1}b${0}")
        #expect(r.text == "ab")
        #expect(stops(r)[1] == [1..<1])
        #expect(stops(r)[0] == [2..<2])
    }
}

@Suite struct SnippetParserPerformanceTests {
    @Test func deeplyNestedUnterminatedPlaceholdersParseQuickly() {
        let depth = 30
        let snippet = (1...depth).map { "${\($0):" }.joined() + "x"
        let clock = ContinuousClock()
        var result: (text: String, tabStops: [SnippetParser.TabStop])?
        let elapsed = clock.measure { result = SnippetParser.parse(snippet) }
        #expect(elapsed < .seconds(1))
        // Unterminated placeholders are literal text.
        #expect(result?.text == snippet)
    }

    @Test func unterminatedOuterWithValidInnerPlaceholders() {
        let r = SnippetParser.parse("${1:a ${2:b} c")
        #expect(r.text == "${1:a b c")
        #expect(r.tabStops.map(\.index) == [2, 0])
    }
}
