import Foundation
import Testing
@testable import FienLSP

/// Pre-optimization decoding paths (JSONValue materialization + encode/decode round trips),
/// kept here as the reference the new single-pass decoders must match.
enum Legacy {
    static func locations(_ json: String) throws -> [Location] {
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        if v.isNull { return [] }
        if let one = try? v.decode(Location.self) { return [one] }
        if let link = try? v.decode(LocationLink.self) { return [link.location] }
        return (v.arrayValue ?? []).compactMap { e in
            if let l = try? e.decode(Location.self) { return l }
            if let l = try? e.decode(LocationLink.self) { return l.location }
            return nil
        }
    }

    static func symbols(_ json: String) throws -> (symbols: [Symbol], hierarchical: Bool) {
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let raw = v.arrayValue ?? []
        if raw.contains(where: { $0["location"] != nil }) {
            return (raw.compactMap { try? $0.decode(SymbolInformation.self) }.map(Symbol.init), false)
        }
        return (raw.compactMap { try? $0.decode(DocumentSymbol.self) }.map(Symbol.init), true)
    }

    /// Old notification path: header decoded params as JSONValue, then re-encoded into the typed value.
    static func diagnostics(_ body: Data) throws -> PublishDiagnosticsParams? {
        let obj = try JSONDecoder().decode([String: JSONValue].self, from: body)
        return try obj["params"]?.decode(PublishDiagnosticsParams.self)
    }
}

func range(_ l: Int, _ c: Int, _ l2: Int, _ c2: Int) -> String {
    #"{"start":{"line":\#(l),"character":\#(c)},"end":{"line":\#(l2),"character":\#(c2)}}"#
}

func response(id: Int, result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }

@Suite struct JSONValueFastPathTests {
    static let samples: [String] = [
        #"true"#, #"false"#, #"0"#, #"1"#, #"-1"#, #"2.5"#, #"1e3"#, #"-0.125"#, #"null"#, #""""#,
        #""héllo \"q\" \\ \n 🌍 é""#,
        #"[]"#, #"{}"#, #"[true,1,0,false,null,"1","true"]"#,
        #"{"a":{"b":[{"c":true},{"c":1},{"c":[[],{}]}]},"n":-3.75,"s":"x","z":null}"#,
        #"[[[[1]]],{"k":{"k":{"k":false}}}]"#,
    ]

    @Test(arguments: samples)
    func codableAndParseAgree(_ json: String) throws {
        let codable = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        let parsed = try JSONValue.parse(Data(json.utf8))
        #expect(codable == parsed)
        // Encode → decode is stable.
        let re = try JSONEncoder().encode(codable)
        #expect(try JSONDecoder().decode(JSONValue.self, from: re) == codable)
        #expect(try JSONValue.parse(re) == codable)
    }

    @Test func boolsStayBoolsAndNumbersStayNumbers() throws {
        for decode in [{ try JSONDecoder().decode(JSONValue.self, from: $0) }, { try JSONValue.parse($0) }] as [(Data) throws -> JSONValue] {
            let v = try decode(Data(#"{"t":true,"f":false,"one":1,"zero":0,"arr":[true,1,0,false],"nested":{"x":[{"y":true}]}}"#.utf8))
            #expect(v["t"] == .bool(true))
            #expect(v["f"] == .bool(false))
            #expect(v["one"] == .number(1))
            #expect(v["zero"] == .number(0))
            #expect(v["arr"] == [.bool(true), .number(1), .number(0), .bool(false)])
            #expect(v["nested"]?["x"]?[0]?["y"] == .bool(true))
        }
        #expect(try JSONValue(encoding: ["b": true, "n": 1] as [String: JSONValue]) == ["b": true, "n": 1])
        #expect(try JSONValue(encoding: [1.5, 2]) == [1.5, 2])
    }

    @Test func codableInitThrowsAtMostOncePerNode() throws {
        // Decoding still works for every kind and is counted by the instrumentation hook.
        let inst = JSONValue.Instrumentation()
        let v = try JSONValue.Instrumentation.$current.withValue(inst) {
            try JSONDecoder().decode(JSONValue.self, from: Data(#"[{"a":1},[true],"s",null]"#.utf8))
        }
        #expect(v == [["a": 1], [true], "s", nil])
        #expect(inst.codableInits.load(ordering: .relaxed) == 7)
        #expect(inst.roundTrips.load(ordering: .relaxed) == 0)
    }
}

@Suite struct DecodeOnceTests {
    static let locationFixtures: [String] = [
        "null",
        #"{"uri":"file:///a.swift","range":\#(range(1, 2, 1, 5))}"#,
        #"{"targetUri":"file:///b.swift","targetRange":\#(range(0, 0, 9, 0)),"targetSelectionRange":\#(range(3, 4, 3, 8))}"#,
        #"[{"uri":"file:///a.swift","range":\#(range(1, 2, 1, 5))},{"targetUri":"file:///b.swift","targetRange":\#(range(0, 0, 9, 0))},{"bogus":1},null,{"uri":"file:///c.swift","range":\#(range(7, 0, 7, 1))}]"#,
        "[]",
    ]

    @Test(arguments: locationFixtures)
    func locationsMatchLegacy(_ json: String) throws {
        let inst = JSONValue.Instrumentation()
        let new = try JSONValue.Instrumentation.$current.withValue(inst) {
            try decode(LocationsResult.self, json).locations
        }
        #expect(new == (try Legacy.locations(json)))
        #expect(inst.roundTrips.load(ordering: .relaxed) == 0)
        #expect(inst.codableInits.load(ordering: .relaxed) == 0)
        // Through the connection's response path (decoded straight from the response bytes).
        let viaResponse: LocationsResult = try LSPConnection.decodeResult(response(id: 4, result: json), method: "m")
        #expect(viaResponse.locations == new)
    }

    static let symbolFixtures: [String] = [
        // Hierarchical DocumentSymbol[]
        #"[{"name":"A","kind":5,"range":\#(range(0, 0, 10, 0)),"selectionRange":\#(range(0, 6, 0, 7)),"children":[{"name":"f","kind":6,"detail":"()","range":\#(range(1, 2, 3, 2)),"selectionRange":\#(range(1, 7, 1, 8))}]},{"name":"broken"}]"#,
        // Flat SymbolInformation[] (one without range, one malformed)
        #"[{"name":"B","kind":5,"location":{"uri":"file:///x","range":\#(range(0, 0, 5, 0))}},{"name":"g","kind":12,"containerName":"B","location":{"uri":"file:///x","range":\#(range(1, 0, 2, 0))}},{"name":"ws","kind":13,"location":{"uri":"file:///y"}},{"name":"nolocation","kind":1,"range":\#(range(0, 0, 0, 1)),"selectionRange":\#(range(0, 0, 0, 1))}]"#,
        "null",
        "[]",
    ]

    @Test(arguments: symbolFixtures)
    func symbolsMatchLegacy(_ json: String) throws {
        let inst = JSONValue.Instrumentation()
        let new = try JSONValue.Instrumentation.$current.withValue(inst) { try decode(SymbolsResult.self, json) }
        let old = try Legacy.symbols(json)
        #expect(new.symbols == old.symbols)
        if json != "null" { #expect(new.isHierarchical == old.hierarchical) }
        #expect(inst.roundTrips.load(ordering: .relaxed) == 0)
        #expect(inst.codableInits.load(ordering: .relaxed) == 0)
    }

    @Test func completionViaResponseMatchesDirect() throws {
        let list = #"{"isIncomplete":true,"itemDefaults":{"insertTextFormat":2},"items":[{"label":"a","kind":3,"data":{"id":7,"ok":true}},{"label":"b","textEdit":{"range":\#(range(0, 0, 0, 1)),"newText":"bb"}},{"nolabel":1}]}"#
        let direct = try decode(CompletionList.self, list)
        let viaResponse: CompletionList = try LSPConnection.decodeResult(response(id: 1, result: list), method: "c")
        #expect(viaResponse.items == direct.items)
        #expect(viaResponse.isIncomplete == direct.isIncomplete)
        #expect(direct.items.count == 2)
        #expect(direct.items[0].data == ["id": 7, "ok": true])
        // Bare array and null results.
        let arr: CompletionList = try LSPConnection.decodeResult(response(id: 2, result: #"[{"label":"x"}]"#), method: "c")
        #expect(arr.items.map(\.label) == ["x"])
        let none: CompletionList = try LSPConnection.decodeResult(response(id: 3, result: "null"), method: "c")
        #expect(none.items.isEmpty)
        let missing: Hover? = try LSPConnection.decodeResult(Data(#"{"jsonrpc":"2.0","id":3}"#.utf8), method: "h")
        #expect(missing == nil)
    }

    static func diagnosticsBody(count: Int, withData: Bool = false) -> Data {
        var items: [String] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let data = withData ? #","data":{"fix":\#(i % 2 == 0),"n":\#(i)}"# : ""
            items.append(#"{"range":\#(range(i, 0, i, 4)),"severity":\#(i % 4 + 1),"code":"E\#(i)","source":"lint","message":"problem \#(i) \"quoted\"","tags":[1]\#(data)}"#)
        }
        return Data(#"{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.swift","version":3,"diagnostics":[\#(items.joined(separator: ","))]}}"#.utf8)
    }

    @Test func diagnosticsMatchLegacy() throws {
        let body = Self.diagnosticsBody(count: 50, withData: true)
        let note = IncomingNotification(method: "textDocument/publishDiagnostics", body: body)
        let new = try #require(LanguageServerClient.decodeDiagnostics(note))
        let old = try #require(try Legacy.diagnostics(body))
        #expect(new.0 == DocumentURI.url(from: old.uri))
        #expect(new.1 == old.diagnostics)
        #expect(new.1[0].data == ["fix": true, "n": 0])
        #expect(new.1[1].severity == .warning)
    }

    @Test func largeDiagnosticsDecodeWithoutJSONValueRoundTrips() throws {
        let body = Self.diagnosticsBody(count: 5_000)
        let inst = JSONValue.Instrumentation()
        let (header, decoded) = try JSONValue.Instrumentation.$current.withValue(inst) {
            // What the connection does: classify with the light header, then the client decodes typed once.
            let header = try JSONDecoder().decode(IncomingHeader.self, from: body)
            let note = IncomingNotification(method: header.method ?? "", body: body)
            return (header, LanguageServerClient.decodeDiagnostics(note))
        }
        #expect(header.method == "textDocument/publishDiagnostics")
        #expect(header.id == nil)
        #expect(decoded?.1.count == 5_000)
        #expect(decoded?.1.last?.message == #"problem 4999 "quoted""#)
        #expect(inst.roundTrips.load(ordering: .relaxed) == 0)
        #expect(inst.codableInits.load(ordering: .relaxed) == 0)
    }

    @Test func headerClassifiesWithoutMaterializingPayloads() throws {
        let inst = JSONValue.Instrumentation()
        try JSONValue.Instrumentation.$current.withValue(inst) {
            let resp = try JSONDecoder().decode(IncomingHeader.self, from: response(id: 9, result: #"{"big":[1,2,{"x":true}]}"#))
            #expect(resp.id == .int(9))
            #expect(resp.method == nil)
            let err = try JSONDecoder().decode(IncomingHeader.self, from: Data(#"{"jsonrpc":"2.0","id":"s","error":{"code":-1,"message":"m"}}"#.utf8))
            #expect(err.id == .string("s"))
            #expect(err.error?.code == -1)
            let req = try JSONDecoder().decode(IncomingHeader.self, from: Data(#"{"jsonrpc":"2.0","id":3,"method":"workspace/configuration","params":{"items":[{}]}}"#.utf8))
            #expect(req.method == "workspace/configuration")
        }
        #expect(inst.codableInits.load(ordering: .relaxed) == 0)
        // Server-request params go through the fast JSONSerialization path.
        let params = LSPConnection.paramsJSON(Data(#"{"id":1,"method":"m","params":{"items":[{"section":"a"},true,1]}}"#.utf8))
        #expect(params == ["items": [["section": "a"], true, 1]])
        #expect(LSPConnection.paramsJSON(Data(#"{"id":1,"method":"m","params":null}"#.utf8)) == nil)
    }
}
