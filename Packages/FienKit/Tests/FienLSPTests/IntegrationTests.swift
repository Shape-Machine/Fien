import Foundation
import Testing
@testable import FienLSP

let sourceKitLSP: URL? = {
    let fixed = URL(fileURLWithPath: "/usr/bin/sourcekit-lsp")
    return FileManager.default.isExecutableFile(atPath: fixed.path) ? fixed : nil
}()

let typescriptLS: URL? = {
    let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/typescript-language-server")
    return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
}()

/// A TypeScript package (with `lib/tsserver.js`, i.e. TS < 7) to link into the test workspace.
let typescriptPackage: URL? = {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let candidates = [
        "\(home)/.local/lib/node_modules/typescript",
        "\(home)/.local/lib/node_modules/typescript-language-server/node_modules/typescript",
        "\(home)/.local/lib/node_modules/vscode-langservers-extracted/node_modules/typescript",
        "/opt/homebrew/lib/node_modules/typescript",
        "/usr/local/lib/node_modules/typescript",
    ]
    return candidates.map { URL(fileURLWithPath: $0) }
        .first { FileManager.default.fileExists(atPath: $0.appending(path: "lib/tsserver.js").path) }
}()

/// Retries a request until it yields a non-empty result (servers may still be indexing).
func poll<T: Sendable>(attempts: Int = 20, delay: Duration = .milliseconds(500),
                       _ body: () async throws -> T?, until ok: (T) -> Bool) async -> T? {
    var last: T?
    for _ in 0..<attempts {
        if let v = try? await body() {
            last = v
            if ok(v) { return v }
        }
        try? await Task.sleep(for: delay)
    }
    return last
}

@Suite(.serialized, .timeLimit(.minutes(3)))
struct IntegrationTests {
    @Test(.enabled(if: sourceKitLSP != nil, "sourcekit-lsp not available"))
    func sourceKitLSPEndToEnd() async throws {
        let root = try makeTempDir("fien-sk")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = """
        struct Greeter {
            var name: String
            func greet() -> String { "Hello, \\(name)" }
        }

        let g = Greeter(name: "Fien")
        let s = g.greet()
        g.
        """
        let file = root.appending(path: "main.swift")
        try Data(source.utf8).write(to: file)

        let client = LanguageServerClient(executable: sourceKitLSP!, rootURL: root, languageIds: ["swift"])
        let logs = Box<[String]>([])
        await client.setHandlers(onLog: { l in logs.mutate { $0.append(l) } })
        try await client.start(timeout: .seconds(60))
        let caps = await client.serverCapabilities
        #expect(caps.supportsCompletion)
        #expect(caps.supportsHover)
        #expect(caps.supportsDocumentSymbols)
        let enc = await client.positionEncoding
        #expect(enc == .utf8 || enc == .utf16)

        try await client.didOpen(uri: file, languageId: "swift", version: 1, text: source)

        let symbols = await poll({ try await client.documentSymbols(uri: file) }, until: { !$0.isEmpty }) ?? []
        let greeter = symbols.first { $0.name == "Greeter" }
        #expect(greeter != nil, "symbols: \(symbols.map(\.name))")
        #expect(greeter?.kind == .struct)
        #expect(greeter?.children.contains { $0.name.hasPrefix("greet") } == true)

        // Hover over `greet` in `g.greet()` (line 6, after "let s = g.").
        let hover = await poll({ try await client.hover(uri: file, position: Position(line: 6, character: 11)) },
                               until: { $0.markdown.contains("greet") })
        #expect(hover?.markdown.contains("greet") == true, "hover: \(String(describing: hover?.markdown))")

        // Completion after `g.` on the last line.
        let completion = await poll({
            try await client.completion(uri: file, position: Position(line: 7, character: 2),
                                        triggerKind: .triggerCharacter, triggerCharacter: ".")
        }, until: { r in r.items.contains { $0.label.hasPrefix("greet") || $0.filterText?.hasPrefix("greet") == true } })
        #expect(completion?.items.contains { $0.label.hasPrefix("name") || $0.filterText == "name" } == true,
                "completion: \(completion?.items.prefix(10).map(\.label) ?? [])")

        let defs = try await client.definition(uri: file, position: Position(line: 5, character: 9))
        #expect(defs.first?.range.start.line == 0)

        await client.shutdown()
        #expect(await client.isRunning == false)
    }

    @Test(.enabled(if: typescriptLS != nil && typescriptPackage != nil,
                   "typescript-language-server or a tsserver-based TypeScript not installed"))
    func typeScriptEndToEnd() async throws {
        let root = try makeTempDir("fien-ts")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = """
        interface Point { x: number; y: number }
        function len(p: Point): number { return Math.hypot(p.x, p.y) }
        const p: Point = { x: 3, y: 4 }
        const n: string = len(p)
        p.
        """
        try Data(#"{"compilerOptions":{"strict":true,"target":"ES2020"}}"#.utf8).write(to: root.appending(path: "tsconfig.json"))
        let file = root.appending(path: "index.ts")
        try Data(source.utf8).write(to: file)
        // Workspace-local TypeScript, as in a real project.
        try FileManager.default.createDirectory(at: root.appending(path: "node_modules"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "node_modules/typescript"),
                                                   withDestinationURL: typescriptPackage!)

        // Resolve through the ServerManager so PATH (for `node`) is augmented.
        let manager = ServerManager(installRoot: root.appending(path: "servers"))
        guard let server = await manager.resolve(languageId: "typescript") else {
            Issue.record("typescript-language-server not resolvable")
            return
        }
        let client = LanguageServerClient(server: server, rootURL: root)
        let diags = Box<[Diagnostic]>([])
        await client.setHandlers(onDiagnostics: { url, d in
            if url.lastPathComponent == "index.ts" { diags.value = d }
        })
        try await client.start(timeout: .seconds(60))
        try await client.didOpen(uri: file, languageId: "typescript", version: 1, text: source)

        // Syntax diagnostics may arrive before semantic ones; wait for the type error.
        let gotTypeError = await eventually(timeout: .seconds(30)) {
            diags.value.contains { $0.severity == .error && $0.range.start.line == 3 }
        }
        #expect(gotTypeError, "diagnostics: \(diags.value.map(\.message))")

        let hover = try await client.hover(uri: file, position: Position(line: 1, character: 10))
        #expect(hover?.markdown.contains("len") == true)

        let completion = try await client.completion(uri: file, position: Position(line: 4, character: 2),
                                                     triggerKind: .triggerCharacter, triggerCharacter: ".")
        #expect(Set(completion.items.map(\.label)).isSuperset(of: ["x", "y"]))
        if let first = completion.items.first(where: { $0.label == "x" }) {
            _ = try await client.resolveCompletion(first)
        }

        let symbols = try await client.documentSymbols(uri: file)
        #expect(symbols.contains { $0.name == "Point" })

        let refs = try await client.references(uri: file, position: Position(line: 0, character: 11))
        #expect(refs.count >= 3)

        let edit = try await client.rename(uri: file, position: Position(line: 0, character: 11), newName: "Vec")
        #expect((edit?.textEditsByURI.flatMap(\.edits).count ?? 0) >= 3)

        // Incremental change: fix the type error.
        try await client.didChange(uri: file, version: 2, changes: [
            .incremental(LSPRange(startLine: 3, startCharacter: 9, endLine: 3, endCharacter: 15), "number"),
        ])
        #expect(await eventually(timeout: .seconds(30)) { !diags.value.contains { $0.range.start.line == 3 } })

        await client.shutdown()
    }
}
