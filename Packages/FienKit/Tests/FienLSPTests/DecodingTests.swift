import Foundation
import Testing
@testable import FienLSP

func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(json.utf8))
}

@Suite struct DecodingTests {
    @Test func jsonValueRoundTrip() throws {
        let v = try decode(JSONValue.self, #"{"a":[1,2.5,true,null,"s"],"b":{"c":false},"n":0,"one":1}"#)
        #expect(v["a"]?[0] == .number(1))
        #expect(v["a"]?[2] == .bool(true))
        #expect(v["a"]?[3] == .null)
        #expect(v["b"]?["c"] == .bool(false))
        #expect(v["n"] == .number(0)) // not decoded as Bool
        #expect(v["one"] == .number(1))
        let data = try JSONEncoder().encode(v)
        #expect(try JSONDecoder().decode(JSONValue.self, from: data) == v)
        #expect(String(decoding: try JSONEncoder().encode(JSONValue.number(3)), as: UTF8.self) == "3")
    }

    @Test func hoverVariants() throws {
        #expect(try decode(Hover.self, #"{"contents":"plain **md**"}"#).markdown == "plain **md**")
        #expect(try decode(Hover.self, #"{"contents":{"language":"swift","value":"let x: Int"}}"#).markdown
            == "```swift\nlet x: Int\n```")
        let arr = try decode(Hover.self, #"{"contents":[{"language":"ts","value":"x"},"doc"],"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":3}}}"#)
        #expect(arr.markdown == "```ts\nx\n```\n\n---\n\ndoc")
        #expect(arr.range?.start == Position(line: 1, character: 2))
        #expect(try decode(Hover.self, #"{"contents":{"kind":"markdown","value":"_T_"}}"#).markdown == "_T_")
        #expect(try decode(Hover.self, #"{"contents":{"kind":"plaintext","value":"a*b"}}"#).markdown == #"a\*b"#)
        #expect(try decode(Hover?.self, "null") == nil)
    }

    @Test func completionVariants() throws {
        let list = try decode(CompletionList.self, """
        {"isIncomplete":true,"items":[
          {"label":"a","kind":3,"textEdit":{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"newText":"a()"},"documentation":"doc","insertTextFormat":2,"data":{"id":7}},
          {"label":"b","textEdit":{"insert":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"replace":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"newText":"bb"},"documentation":{"kind":"markdown","value":"**b**"}},
          {"label":"c","kind":999,"unknownField":[1,2]},
          {"nolabel":true}
        ]}
        """)
        #expect(list.isIncomplete)
        #expect(list.items.count == 3)
        let a = list.items[0]
        #expect(a.kind == .function)
        #expect(a.isSnippet)
        #expect(a.effectiveInsertText == "a()")
        #expect(a.documentation?.value == "doc")
        #expect(a.documentation?.isMarkdown == false)
        #expect(a.data == ["id": 7])
        guard case .edit(let e)? = a.textEdit else { Issue.record("expected TextEdit"); return }
        #expect(e.range.end.character == 1)
        let b = list.items[1]
        guard case .insertReplace(let ir)? = b.textEdit else { Issue.record("expected InsertReplaceEdit"); return }
        #expect(ir.replace.end.character == 3)
        #expect(b.textEdit?.range(preferReplace: false).end.character == 1)
        #expect(b.documentationMarkdown == "**b**")
        #expect(list.items[2].kind?.rawValue == 999)

        let bare = try decode(CompletionList.self, #"[{"label":"x"}]"#)
        #expect(bare.items.map(\.label) == ["x"])
        #expect(!bare.isIncomplete)
        #expect(try decode(CompletionList.self, "null").items.isEmpty)
    }

    @Test func completionItemDefaults() throws {
        let list = try decode(CompletionList.self, """
        {"isIncomplete":false,"itemDefaults":{"editRange":{"start":{"line":2,"character":4},"end":{"line":2,"character":6}},"insertTextFormat":2,"data":{"d":1}},
         "items":[{"label":"foo","textEditText":"foo($1)"},{"label":"bar","insertText":"bar","insertTextFormat":1,"data":5}]}
        """)
        #expect(list.items[0].textEdit?.newText == "foo($1)")
        #expect(list.items[0].textEdit?.range().start == Position(line: 2, character: 4))
        #expect(list.items[0].insertTextFormat == .snippet)
        #expect(list.items[0].data == ["d": 1])
        #expect(list.items[1].insertTextFormat == .plainText)
        #expect(list.items[1].data == 5)
        #expect(list.items[1].textEdit?.newText == "bar")
    }

    @Test func completionItemReencodesForResolve() throws {
        let item = try decode(CompletionItem.self, #"{"label":"x","data":{"k":[1,"a"]},"documentation":"d"}"#)
        let back = try JSONValue(encoding: item)
        #expect(back["data"] == ["k": [1, "a"]])
        #expect(back["label"] == "x")
        #expect(back["detail"] == nil)
    }

    @Test func documentSymbolVsSymbolInformation() throws {
        let hier = try decode(SymbolsResult.self, """
        [{"name":"A","kind":5,"range":{"start":{"line":0,"character":0},"end":{"line":5,"character":1}},
          "selectionRange":{"start":{"line":0,"character":6},"end":{"line":0,"character":7}},
          "children":[{"name":"m","kind":6,"range":{"start":{"line":1,"character":2},"end":{"line":2,"character":3}},"selectionRange":{"start":{"line":1,"character":7},"end":{"line":1,"character":8}}}]}]
        """)
        #expect(hier.isHierarchical)
        #expect(hier.symbols.count == 1)
        #expect(hier.symbols[0].kind == .class)
        #expect(hier.symbols[0].children.map(\.name) == ["m"])
        #expect(hier.symbols[0].selectionRange.start.character == 6)

        let flat = try decode(SymbolsResult.self, """
        [{"name":"A","kind":5,"location":{"uri":"file:///a.ts","range":{"start":{"line":0,"character":0},"end":{"line":5,"character":1}}}},
         {"name":"m","kind":6,"containerName":"A","location":{"uri":"file:///a.ts","range":{"start":{"line":1,"character":2},"end":{"line":2,"character":3}}}},
         {"name":"g","kind":12,"location":{"uri":"file:///a.ts","range":{"start":{"line":7,"character":0},"end":{"line":8,"character":1}}}},
         {"name":"ws","kind":12,"location":{"uri":"file:///b.ts"}}]
        """)
        #expect(!flat.isHierarchical)
        #expect(flat.symbols.count == 4)
        #expect(flat.symbols[1].containerName == "A")
        #expect(flat.symbols[3].uri == "file:///b.ts")
        let nested = SymbolsResult.nest(Array(flat.symbols.prefix(3)))
        #expect(nested.map(\.name) == ["A", "g"])
        #expect(nested[0].children.map(\.name) == ["m"])
        #expect(nested[0].flattened.count == 2)
    }

    @Test func codeActionVsCommand() throws {
        let items = try decode([CodeActionOrCommand].self, """
        [{"title":"Run","command":"do.it","arguments":[1]},
         {"title":"Fix","kind":"quickfix","isPreferred":true,"edit":{"changes":{"file:///a":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"x"}]}}},
         {"title":"Cmd action","command":{"title":"t","command":"c"}},
         {"title":"Disabled","disabled":{"reason":"nope"},"data":{"x":1}}]
        """)
        guard case .command(let c) = items[0] else { Issue.record("expected command"); return }
        #expect(c.command == "do.it")
        #expect(c.arguments == [1])
        guard case .action(let fix) = items[1] else { Issue.record("expected action"); return }
        #expect(fix.isPreferred == true)
        #expect(fix.edit?.changes?["file:///a"]?.first?.newText == "x")
        guard case .action(let ca) = items[2] else { Issue.record("expected action"); return }
        #expect(ca.command?.command == "c")
        guard case .action(let dis) = items[3] else { Issue.record("expected action"); return }
        #expect(dis.disabled?.reason == "nope")
        #expect(items.map(\.title) == ["Run", "Fix", "Cmd action", "Disabled"])
    }

    @Test func workspaceEditDocumentChanges() throws {
        let we = try decode(WorkspaceEdit.self, """
        {"documentChanges":[
          {"kind":"create","uri":"file:///new.txt","options":{"overwrite":true}},
          {"textDocument":{"uri":"file:///a.swift","version":3},"edits":[
            {"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"newText":"y"},
            {"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}},"newText":"z","annotationId":"ann"}]},
          {"kind":"rename","oldUri":"file:///old","newUri":"file:///new"},
          {"kind":"delete","uri":"file:///gone","options":{"recursive":true}}]}
        """)
        #expect(we.documentChanges?.count == 4)
        #expect(we.fileOperations.count == 3)
        let edits = we.textEditsByURI
        #expect(edits.count == 1)
        #expect(edits[0].uri == "file:///a.swift")
        #expect(edits[0].version == 3)
        #expect(edits[0].edits[1].annotationId == "ann")
        guard case .rename(let r) = we.documentChanges?[2] else { Issue.record("expected rename"); return }
        #expect(r.newUri == "file:///new")
        guard case .create(let c) = we.documentChanges?[0] else { Issue.record("expected create"); return }
        #expect(c.options?.overwrite == true)
        // Round-trip.
        let again = try JSONDecoder().decode(WorkspaceEdit.self, from: JSONEncoder().encode(we))
        #expect(again == we)
    }

    @Test func diagnostics() throws {
        let p = try decode(PublishDiagnosticsParams.self, """
        {"uri":"file:///x.py","version":2,"diagnostics":[
          {"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":4}},"severity":1,"code":"E501","source":"pyright","message":"bad",
           "relatedInformation":[{"location":{"uri":"file:///y.py","range":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}}},"message":"here"}]},
          {"range":{"start":{"line":2,"character":0},"end":{"line":2,"character":4}},"code":42,"message":"num","data":{"fix":true}},
          {"range":{"start":{"line":3,"character":0},"end":{"line":3,"character":4}},"severity":9,"message":"weird severity"}]}
        """)
        #expect(p.diagnostics.count == 3)
        #expect(p.diagnostics[0].severity == .error)
        #expect(p.diagnostics[0].code == .string("E501"))
        #expect(p.diagnostics[0].relatedInformation?.first?.message == "here")
        #expect(p.diagnostics[1].code == .int(42))
        #expect(p.diagnostics[1].data == ["fix": true])
        #expect(p.diagnostics[2].severity == nil)
    }

    @Test func signatureHelp() throws {
        let s = try decode(SignatureHelp.self, """
        {"signatures":[{"label":"f(a: Int, b: String)","documentation":{"kind":"markdown","value":"F"},
          "parameters":[{"label":[2,8]},{"label":"b: String","documentation":"the b"}]}],"activeSignature":0,"activeParameter":1}
        """)
        let sig = s.signatures[0]
        #expect(sig.parameters?[0].label.text(in: sig.label) == "a: Int")
        #expect(sig.parameters?[0].label.utf16Range(in: sig.label) == 2..<8)
        #expect(sig.parameters?[1].label.utf16Range(in: sig.label) == 10..<19)
        #expect(sig.parameters?[1].documentation?.value == "the b")
        #expect(s.resolvedActiveParameter == 1)
    }

    @Test func locationsAndPrepareRename() throws {
        let r = #"{"start":{"line":1,"character":2},"end":{"line":1,"character":5}}"#
        #expect(try decode(LocationsResult.self, #"{"uri":"file:///a","range":\#(r)}"#).locations.count == 1)
        #expect(try decode(LocationsResult.self, "null").locations.isEmpty)
        let links = try decode(LocationsResult.self, #"[{"targetUri":"file:///b","targetRange":\#(r),"targetSelectionRange":\#(r)}]"#)
        #expect(links.locations.first?.uri == "file:///b")
        #expect(try decode(PrepareRenameResponse.self, r).result?.range?.start.character == 2)
        #expect(try decode(PrepareRenameResponse.self, #"{"range":\#(r),"placeholder":"foo"}"#).result?.placeholder == "foo")
        let def = try decode(PrepareRenameResponse.self, #"{"defaultBehavior":true}"#)
        #expect(def.result != nil && def.result?.range == nil)
        #expect(try decode(PrepareRenameResponse.self, "null").result == nil)
    }

    @Test func serverCapabilitiesConvenience() throws {
        let caps = ServerCapabilities(raw: try decode(JSONValue.self, """
        {"textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":true}},
         "completionProvider":{"triggerCharacters":[".",":"],"resolveProvider":true},
         "hoverProvider":true,"definitionProvider":{"workDoneProgress":true},"renameProvider":{"prepareProvider":true},
         "referencesProvider":false,"positionEncoding":"utf-8"}
        """))
        #expect(caps.textDocumentSync == .incremental)
        #expect(caps.save.send && caps.save.includeText)
        #expect(caps.supportsCompletion && caps.supportsCompletionResolve)
        #expect(caps.completionTriggerCharacters == [".", ":"])
        #expect(caps.supportsHover && caps.supportsDefinition && caps.supportsRename && caps.supportsPrepareRename)
        #expect(!caps.supportsReferences && !caps.supportsFormatting)
        #expect(ServerCapabilities(raw: ["textDocumentSync": 1]).textDocumentSync == .full)
    }

    @Test func configurationLookup() {
        let settings: JSONValue = ["python": ["analysis": ["typeCheckingMode": "strict"]], "flat.key": 3]
        #expect(LanguageServerClient.lookup(section: "python.analysis", in: settings) == ["typeCheckingMode": "strict"])
        #expect(LanguageServerClient.lookup(section: "flat.key", in: settings) == 3)
        #expect(LanguageServerClient.lookup(section: "missing.x", in: settings) == .null)
        #expect(LanguageServerClient.lookup(section: nil, in: settings) == settings)
    }
}

@Suite struct WorkspaceEditOrderTests {
    @Test func operationsKeepDocumentChangesOrder() throws {
        // create -> edit the new file -> rename it -> edit under the new name -> delete another.
        let we = try decode(WorkspaceEdit.self, """
        {"documentChanges":[
          {"kind":"create","uri":"file:///n.txt"},
          {"textDocument":{"uri":"file:///n.txt","version":null},"edits":[
            {"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"a"}]},
          {"kind":"rename","oldUri":"file:///n.txt","newUri":"file:///m.txt"},
          {"textDocument":{"uri":"file:///m.txt","version":null},"edits":[
            {"range":{"start":{"line":0,"character":1},"end":{"line":0,"character":1}},"newText":"b"}]},
          {"kind":"delete","uri":"file:///gone"}]}
        """)
        let kinds: [String] = we.operations.map {
            switch $0 {
            case .create(let c): "create \(c.uri)"
            case .edit(let e): "edit \(e.textDocument.uri)"
            case .rename(let r): "rename \(r.oldUri)->\(r.newUri)"
            case .delete(let d): "delete \(d.uri)"
            }
        }
        #expect(kinds == ["create file:///n.txt", "edit file:///n.txt", "rename file:///n.txt->file:///m.txt",
                          "edit file:///m.txt", "delete file:///gone"])
    }

    @Test func operationsFromChangesMap() throws {
        let we = try decode(WorkspaceEdit.self, """
        {"changes":{"file:///b":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"x"}],
                    "file:///a":[]}}
        """)
        let uris: [String] = we.operations.compactMap { if case .edit(let e) = $0 { e.textDocument.uri } else { nil } }
        #expect(uris == ["file:///a", "file:///b"])
    }
}
