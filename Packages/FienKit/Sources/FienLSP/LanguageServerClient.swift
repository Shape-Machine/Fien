import Foundation

/// Convenience view over the server's `ServerCapabilities` JSON.
public struct ServerCapabilities: Sendable, Hashable {
    public var raw: JSONValue

    public init(raw: JSONValue = .object([:])) { self.raw = raw }

    private func has(_ key: String) -> Bool { raw[key]?.isTruthyCapability ?? false }

    public var supportsCompletion: Bool { raw["completionProvider"]?.objectValue != nil || has("completionProvider") }
    public var supportsCompletionResolve: Bool { raw["completionProvider"]?["resolveProvider"]?.boolValue ?? false }
    public var completionTriggerCharacters: [String] {
        raw["completionProvider"]?["triggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
    public var signatureHelpTriggerCharacters: [String] {
        raw["signatureHelpProvider"]?["triggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
    public var signatureHelpRetriggerCharacters: [String] {
        raw["signatureHelpProvider"]?["retriggerCharacters"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
    public var supportsSignatureHelp: Bool { has("signatureHelpProvider") }
    public var supportsHover: Bool { has("hoverProvider") }
    public var supportsDefinition: Bool { has("definitionProvider") }
    public var supportsTypeDefinition: Bool { has("typeDefinitionProvider") }
    public var supportsImplementation: Bool { has("implementationProvider") }
    public var supportsReferences: Bool { has("referencesProvider") }
    public var supportsRename: Bool { has("renameProvider") }
    public var supportsPrepareRename: Bool { raw["renameProvider"]?["prepareProvider"]?.boolValue ?? false }
    public var supportsFormatting: Bool { has("documentFormattingProvider") }
    public var supportsRangeFormatting: Bool { has("documentRangeFormattingProvider") }
    public var supportsCodeActions: Bool { has("codeActionProvider") }
    public var supportsCodeActionResolve: Bool { raw["codeActionProvider"]?["resolveProvider"]?.boolValue ?? false }
    public var supportsDocumentSymbols: Bool { has("documentSymbolProvider") }
    public var supportsWorkspaceSymbols: Bool { has("workspaceSymbolProvider") }
    public var executeCommands: [String] {
        raw["executeCommandProvider"]?["commands"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// Document sync kind (`textDocumentSync` may be a number or an options object).
    public var textDocumentSync: TextDocumentSyncKind {
        guard let s = raw["textDocumentSync"] else { return .none }
        if let n = s.intValue { return TextDocumentSyncKind(rawValue: n) ?? .full }
        if let n = s["change"]?.intValue { return TextDocumentSyncKind(rawValue: n) ?? .full }
        return .none
    }

    /// Whether `didOpen`/`didClose` should be sent.
    public var sendsOpenClose: Bool {
        guard let s = raw["textDocumentSync"] else { return false }
        if s.intValue != nil { return true }
        return s["openClose"]?.boolValue ?? false
    }

    /// Whether `didSave` should be sent and whether it wants the text.
    public var save: (send: Bool, includeText: Bool) {
        guard let s = raw["textDocumentSync"] else { return (false, false) }
        if s.intValue != nil { return (true, false) }
        switch s["save"] {
        case .bool(let b)?: return (b, false)
        case .object(let o)?: return (true, o["includeText"]?.boolValue ?? false)
        default: return (false, false)
        }
    }
}

/// Result of a completion request.
public struct CompletionResult: Sendable, Hashable {
    public var items: [CompletionItem]
    public var isIncomplete: Bool
    public init(items: [CompletionItem], isIncomplete: Bool) {
        self.items = items
        self.isIncomplete = isIncomplete
    }
    public static let empty = CompletionResult(items: [], isIncomplete: false)
}

/// A client for one language server process.
public actor LanguageServerClient {
    public typealias DiagnosticsHandler = @Sendable (URL, [Diagnostic]) -> Void
    public typealias ApplyEditHandler = @Sendable (WorkspaceEdit) async -> Bool
    public typealias LogHandler = @Sendable (String) -> Void
    public typealias ExitHandler = @Sendable (Int32) -> Void
    public typealias ProgressHandler = @Sendable (_ text: String, _ done: Bool) -> Void
    /// Returns the value for a `workspace/configuration` item (section may be nil).
    public typealias ConfigurationProvider = @Sendable (_ section: String?, _ scopeURI: String?) -> JSONValue

    public let rootURL: URL
    /// All workspace folders sent to the server (the root first).
    public private(set) var workspaceFolders: [URL]
    public let languageIds: [String]
    public let initializationOptions: JSONValue?
    public private(set) var settings: JSONValue?
    public let connection: LSPConnection

    public private(set) var positionEncoding: PositionEncoding = .utf16
    public private(set) var serverCapabilities = ServerCapabilities()
    public private(set) var serverInfo: (name: String, version: String?)?
    public private(set) var isInitialized = false

    private var onDiagnostics: DiagnosticsHandler?
    private var onApplyEdit: ApplyEditHandler?
    private var onLog: LogHandler?
    private var onExit: ExitHandler?
    private var onProgress: ProgressHandler?
    private var configurationProvider: ConfigurationProvider?
    private var progressTitles: [String: String] = [:]
    private var notificationTask: Task<Void, Never>?

    /// Default timeout for feature requests (initialize uses its own, longer timeout).
    public var requestTimeout: Duration = .seconds(30)

    public init(executable: URL, arguments: [String] = [], environment: [String: String]? = nil, rootURL: URL,
                workspaceFolders: [URL] = [],
                languageIds: [String] = [], initializationOptions: JSONValue? = nil, settings: JSONValue? = nil) {
        self.rootURL = rootURL
        self.workspaceFolders = [rootURL] + workspaceFolders.filter { $0.standardizedFileURL != rootURL.standardizedFileURL }
        self.languageIds = languageIds
        self.initializationOptions = initializationOptions
        self.settings = settings
        self.connection = LSPConnection(executable: executable, arguments: arguments, environment: environment,
                                        currentDirectory: rootURL)
    }

    /// Convenience initializer from a resolved server.
    public init(server: ResolvedServer, rootURL: URL, workspaceFolders: [URL] = []) {
        self.init(executable: server.executableURL, arguments: server.arguments, environment: server.environment,
                  rootURL: rootURL, workspaceFolders: workspaceFolders, languageIds: server.definition.languages,
                  initializationOptions: server.initializationOptions,
                  settings: server.definition.settings)
    }

    // MARK: Handlers

    public func setHandlers(onDiagnostics: DiagnosticsHandler? = nil, onApplyEdit: ApplyEditHandler? = nil,
                            onLog: LogHandler? = nil, onExit: ExitHandler? = nil, onProgress: ProgressHandler? = nil) async {
        self.onDiagnostics = onDiagnostics
        self.onApplyEdit = onApplyEdit
        self.onLog = onLog
        self.onExit = onExit
        self.onProgress = onProgress
        await connection.setLogHandler(onLog)
    }

    /// Overrides how `workspace/configuration` items are answered (default: look up `settings` by section path).
    public func setConfigurationProvider(_ provider: ConfigurationProvider?) { configurationProvider = provider }

    /// Replaces settings and notifies the server via `workspace/didChangeConfiguration`.
    public func updateSettings(_ settings: JSONValue?) async {
        self.settings = settings
        guard isInitialized else { return }
        try? await connection.notify("workspace/didChangeConfiguration", ["settings": settings ?? .null] as JSONValue)
    }

    private func handleExit(_ status: Int32) {
        isInitialized = false
        notificationTask?.cancel()
        onExit?(status)
    }

    // MARK: Lifecycle

    public func start(timeout: Duration = .seconds(60)) async throws {
        await installRequestHandlers()
        // Funnel notifications through one ordered stream so diagnostics never arrive out of order.
        // The stream is consumed off both the connection and the client actor: heavy payloads
        // (publishDiagnostics) are decoded once, typed, straight from the message bytes there.
        let (stream, cont) = AsyncStream<IncomingNotification>.makeStream()
        await connection.setRawNotificationHandler { cont.yield($0) }
        notificationTask?.cancel()
        notificationTask = Task.detached { [weak self] in
            for await note in stream {
                guard let self else { return }
                switch note.method {
                case "textDocument/publishDiagnostics":
                    guard let p = Self.decodeDiagnostics(note) else { continue }
                    await self.deliverDiagnostics(p.0, p.1)
                default:
                    await self.handleNotification(note.method, note.paramsJSON)
                }
            }
        }
        await connection.setExitHandler { [weak self] status in Task { await self?.handleExit(status) } }
        try await connection.start()
        do {
            try await initialize(timeout: timeout)
        } catch {
            // A server that failed to initialize is dropped by the caller: don't leave it running.
            await connection.terminate()
            throw error
        }
    }

    private func initialize(timeout: Duration) async throws {
        let rootURI = DocumentURI.string(from: rootURL)
        let params: JSONValue = [
            "processId": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": ["name": "Fien", "version": "1.0"],
            "locale": .string(Locale.current.identifier),
            "rootPath": .string(rootURL.path),
            "rootUri": .string(rootURI),
            "workspaceFolders": .array(workspaceFolders.map { Self.folderJSON($0) }),
            "initializationOptions": initializationOptions ?? .null,
            "capabilities": Self.clientCapabilities,
            "trace": "off",
        ]
        let result: JSONValue = try await connection.request("initialize", params, timeout: timeout)
        let caps = result["capabilities"] ?? .object([:])
        serverCapabilities = ServerCapabilities(raw: caps)
        if let name = result["serverInfo"]?["name"]?.stringValue {
            serverInfo = (name, result["serverInfo"]?["version"]?.stringValue)
        }
        let enc = caps["positionEncoding"]?.stringValue ?? result["offsetEncoding"]?.stringValue
        positionEncoding = enc.flatMap(PositionEncoding.init(rawValue:)) ?? .utf16
        try await connection.notify("initialized", JSONValue.object([:]))
        isInitialized = true
        if let settings, settings != .null {
            try? await connection.notify("workspace/didChangeConfiguration", ["settings": settings] as JSONValue)
        }
    }

    static func folderJSON(_ url: URL) -> JSONValue {
        ["uri": .string(DocumentURI.string(from: url)), "name": .string(url.lastPathComponent)]
    }

    /// Updates the server's workspace folders (`workspace/didChangeWorkspaceFolders`).
    public func setWorkspaceFolders(_ folders: [URL]) async {
        let old = Set(workspaceFolders.map(\.standardizedFileURL))
        let new = Set(folders.map(\.standardizedFileURL))
        guard old != new else { return }
        let added = folders.filter { !old.contains($0.standardizedFileURL) }
        let removed = workspaceFolders.filter { !new.contains($0.standardizedFileURL) }
        workspaceFolders = folders
        guard isInitialized else { return }
        let event: JSONValue = ["event": ["added": .array(added.map { Self.folderJSON($0) }),
                                          "removed": .array(removed.map { Self.folderJSON($0) })]]
        try? await connection.notify("workspace/didChangeWorkspaceFolders", event)
    }

    /// Sends `shutdown` + `exit`, then terminates the process if it lingers.
    public func shutdown(timeout: Duration = .seconds(3)) async {
        if await connection.isRunning {
            let _: JSONValue? = try? await connection.request("shutdown", NullParams(), timeout: timeout)
            try? await connection.notify("exit", NullParams())
            if !(await connection.waitForExit(timeout: .seconds(2))) {
                await connection.terminate()
            }
        }
        isInitialized = false
    }

    public var isRunning: Bool { get async { await connection.isRunning } }

    // MARK: Server -> client requests

    private func installRequestHandlers() async {
        await connection.setRequestHandler("workspace/configuration") { [weak self] params in
            guard let self else { return .array([]) }
            return await self.answerConfiguration(params)
        }
        await connection.setRequestHandler("workspace/applyEdit") { [weak self] params in
            guard let self, let edit = try? params?["edit"]?.decode(WorkspaceEdit.self) else {
                return ["applied": false]
            }
            let applied = await self.applyEdit(edit)
            return ["applied": .bool(applied)]
        }
        await connection.setRequestHandler("workspace/workspaceFolders") { [weak self] _ in
            guard let self else { return .array([]) }
            return .array(await self.workspaceFolders.map { Self.folderJSON($0) })
        }
    }

    private func applyEdit(_ edit: WorkspaceEdit) async -> Bool {
        guard let h = onApplyEdit else { return false }
        return await h(edit)
    }

    private func answerConfiguration(_ params: JSONValue?) -> JSONValue {
        let items = params?["items"]?.arrayValue ?? []
        return .array(items.map { item in
            let section = item["section"]?.stringValue
            let scope = item["scopeUri"]?.stringValue
            if let configurationProvider { return configurationProvider(section, scope) }
            return Self.lookup(section: section, in: settings ?? .null)
        })
    }

    /// Looks up a dotted section path in a settings object. Falls back to a flat key match
    /// (`{"python.analysis": {...}}`) when nested lookup fails.
    static func lookup(section: String?, in settings: JSONValue) -> JSONValue {
        guard let section, !section.isEmpty else { return settings }
        if let flat = settings[section] { return flat }
        var cur: JSONValue = settings
        for part in section.split(separator: ".") {
            guard let next = cur[String(part)] else { return .null }
            cur = next
        }
        return cur
    }

    // MARK: Notifications

    /// Decodes a publishDiagnostics notification directly from its bytes (no JSONValue round trip).
    nonisolated static func decodeDiagnostics(_ note: IncomingNotification) -> (URL, [Diagnostic])? {
        guard let p = try? note.decodeParams(PublishDiagnosticsParams.self),
              let url = DocumentURI.url(from: p.uri) else { return nil }
        return (url, p.diagnostics)
    }

    private func deliverDiagnostics(_ url: URL, _ diagnostics: [Diagnostic]) {
        onDiagnostics?(url, diagnostics)
    }

    private func handleNotification(_ method: String, _ params: JSONValue?) {
        switch method {
        case "window/logMessage", "window/showMessage":
            if let msg = params?["message"]?.stringValue { onLog?(msg) }
        case "$/progress":
            guard let value = params?["value"], let kind = value["kind"]?.stringValue else { return }
            let token = params?["token"].map(Self.tokenKey) ?? ""
            switch kind {
            case "begin":
                let title = value["title"]?.stringValue ?? ""
                progressTitles[token] = title
                let msg = value["message"]?.stringValue
                onProgress?(msg.map { "\(title): \($0)" } ?? title, false)
            case "report":
                let title = progressTitles[token] ?? ""
                let msg = value["message"]?.stringValue ?? value["percentage"]?.intValue.map { "\($0)%" } ?? ""
                onProgress?(title.isEmpty ? msg : (msg.isEmpty ? title : "\(title): \(msg)"), false)
            case "end":
                let title = progressTitles.removeValue(forKey: token) ?? ""
                onProgress?(value["message"]?.stringValue ?? title, true)
            default: break
            }
        default:
            break
        }
    }

    private static func tokenKey(_ v: JSONValue) -> String {
        v.stringValue ?? v.intValue.map(String.init) ?? "\(v)"
    }

    // MARK: Document sync

    public func didOpen(uri: URL, languageId: String, version: Int, text: String) async throws {
        try await connection.notify("textDocument/didOpen", [
            "textDocument": [
                "uri": .string(DocumentURI.string(from: uri)), "languageId": .string(languageId),
                "version": .number(Double(version)), "text": .string(text),
            ],
        ] as JSONValue)
    }

    /// Sends changes as given. Use `textDocumentSyncKind` to decide whether to send
    /// incremental changes or a single full-text change. No-op if the server wants no sync.
    public func didChange(uri: URL, version: Int, changes: [TextDocumentContentChange]) async throws {
        let declared = serverCapabilities.raw["textDocumentSync"] != nil
        guard !declared || serverCapabilities.textDocumentSync != .none else { return }
        try await connection.notify("textDocument/didChange", DidChangeParams(
            textDocument: .init(uri: DocumentURI.string(from: uri), version: version), contentChanges: changes))
    }

    /// Full-text convenience.
    public func didChange(uri: URL, version: Int, fullText: String) async throws {
        try await didChange(uri: uri, version: version, changes: [.full(fullText)])
    }

    public var textDocumentSyncKind: TextDocumentSyncKind { serverCapabilities.textDocumentSync }

    public func didSave(uri: URL, text: String? = nil) async throws {
        let save = serverCapabilities.save
        guard save.send || serverCapabilities.raw["textDocumentSync"] == nil else { return }
        var params: [String: JSONValue] = ["textDocument": ["uri": .string(DocumentURI.string(from: uri))]]
        if save.includeText, let text { params["text"] = .string(text) }
        try await connection.notify("textDocument/didSave", JSONValue.object(params))
    }

    public func didClose(uri: URL) async throws {
        try await connection.notify("textDocument/didClose", [
            "textDocument": ["uri": .string(DocumentURI.string(from: uri))],
        ] as JSONValue)
    }

    // MARK: Features

    private func docPos(_ uri: URL, _ p: Position) -> [String: JSONValue] {
        ["textDocument": ["uri": .string(DocumentURI.string(from: uri))],
         "position": ["line": .number(Double(p.line)), "character": .number(Double(p.character))]]
    }

    private func send<R: Decodable & Sendable>(_ method: String, _ params: [String: JSONValue], as: R.Type = R.self) async throws -> R {
        try await connection.request(method, JSONValue.object(params), timeout: requestTimeout)
    }

    private static func json<T: Encodable>(_ v: T) -> JSONValue { (try? JSONValue(encoding: v)) ?? .null }

    public func completion(uri: URL, position: Position, triggerKind: CompletionTriggerKind = .invoked,
                           triggerCharacter: String? = nil) async throws -> CompletionResult {
        guard serverCapabilities.supportsCompletion else { return .empty }
        var params = docPos(uri, position)
        var ctx: [String: JSONValue] = ["triggerKind": .number(Double(triggerKind.rawValue))]
        if let triggerCharacter { ctx["triggerCharacter"] = .string(triggerCharacter) }
        params["context"] = .object(ctx)
        let list: CompletionList = try await send("textDocument/completion", params)
        return CompletionResult(items: list.items, isIncomplete: list.isIncomplete)
    }

    public func resolveCompletion(_ item: CompletionItem) async throws -> CompletionItem {
        guard serverCapabilities.supportsCompletionResolve else { return item }
        let resolved: CompletionItem? = try await connection.request("completionItem/resolve", item, timeout: requestTimeout)
        guard var r = resolved else { return item }
        // Keep fields the server may omit on resolve.
        if r.textEdit == nil { r.textEdit = item.textEdit }
        if r.insertTextFormat == nil { r.insertTextFormat = item.insertTextFormat }
        if r.insertText == nil { r.insertText = item.insertText }
        return r
    }

    public func hover(uri: URL, position: Position) async throws -> Hover? {
        guard serverCapabilities.supportsHover else { return nil }
        let h: Hover? = try await send("textDocument/hover", docPos(uri, position))
        guard let h, !h.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return h
    }

    public func signatureHelp(uri: URL, position: Position, triggerCharacter: String? = nil,
                              isRetrigger: Bool = false) async throws -> SignatureHelp? {
        guard serverCapabilities.supportsSignatureHelp else { return nil }
        var params = docPos(uri, position)
        var ctx: [String: JSONValue] = ["triggerKind": .number(triggerCharacter == nil ? 1 : 2),
                                        "isRetrigger": .bool(isRetrigger)]
        if let triggerCharacter { ctx["triggerCharacter"] = .string(triggerCharacter) }
        params["context"] = .object(ctx)
        let s: SignatureHelp? = try await send("textDocument/signatureHelp", params)
        guard let s, !s.signatures.isEmpty else { return nil }
        return s
    }

    public func definition(uri: URL, position: Position) async throws -> [Location] {
        guard serverCapabilities.supportsDefinition else { return [] }
        return try await send("textDocument/definition", docPos(uri, position), as: LocationsResult.self).locations
    }

    public func typeDefinition(uri: URL, position: Position) async throws -> [Location] {
        guard serverCapabilities.supportsTypeDefinition else { return [] }
        return try await send("textDocument/typeDefinition", docPos(uri, position), as: LocationsResult.self).locations
    }

    public func implementation(uri: URL, position: Position) async throws -> [Location] {
        guard serverCapabilities.supportsImplementation else { return [] }
        return try await send("textDocument/implementation", docPos(uri, position), as: LocationsResult.self).locations
    }

    public func references(uri: URL, position: Position, includeDeclaration: Bool = true) async throws -> [Location] {
        guard serverCapabilities.supportsReferences else { return [] }
        var params = docPos(uri, position)
        params["context"] = ["includeDeclaration": .bool(includeDeclaration)]
        return try await send("textDocument/references", params, as: LocationsResult.self).locations
    }

    public func prepareRename(uri: URL, position: Position) async throws -> PrepareRenameResult? {
        guard serverCapabilities.supportsPrepareRename else { return nil }
        return try await send("textDocument/prepareRename", docPos(uri, position), as: PrepareRenameResponse.self).result
    }

    public func rename(uri: URL, position: Position, newName: String) async throws -> WorkspaceEdit? {
        guard serverCapabilities.supportsRename else { return nil }
        var params = docPos(uri, position)
        params["newName"] = .string(newName)
        return try await send("textDocument/rename", params)
    }

    public func formatting(uri: URL, options: FormattingOptions) async throws -> [TextEdit] {
        guard serverCapabilities.supportsFormatting else { return [] }
        let r: [TextEdit]? = try await send("textDocument/formatting", [
            "textDocument": ["uri": .string(DocumentURI.string(from: uri))], "options": Self.json(options),
        ])
        return r ?? []
    }

    public func rangeFormatting(uri: URL, range: LSPRange, options: FormattingOptions) async throws -> [TextEdit] {
        guard serverCapabilities.supportsRangeFormatting else { return [] }
        let r: [TextEdit]? = try await send("textDocument/rangeFormatting", [
            "textDocument": ["uri": .string(DocumentURI.string(from: uri))], "range": Self.json(range),
            "options": Self.json(options),
        ])
        return r ?? []
    }

    public func codeActions(uri: URL, range: LSPRange, diagnostics: [Diagnostic] = [],
                            only: [String]? = nil) async throws -> [CodeActionOrCommand] {
        guard serverCapabilities.supportsCodeActions else { return [] }
        var context: [String: JSONValue] = ["diagnostics": Self.json(diagnostics), "triggerKind": 1]
        if let only { context["only"] = .array(only.map(JSONValue.string)) }
        let r: [LenientElement<CodeActionOrCommand>]? = try await send("textDocument/codeAction", [
            "textDocument": ["uri": .string(DocumentURI.string(from: uri))], "range": Self.json(range),
            "context": .object(context),
        ])
        return r?.compactMap(\.value) ?? []
    }

    public func resolveCodeAction(_ action: CodeAction) async throws -> CodeAction {
        guard serverCapabilities.supportsCodeActionResolve, action.edit == nil else { return action }
        let r: CodeAction? = try await connection.request("codeAction/resolve", action, timeout: requestTimeout)
        return r ?? action
    }

    @discardableResult
    public func executeCommand(_ command: Command) async throws -> JSONValue? {
        var params: [String: JSONValue] = ["command": .string(command.command)]
        if let args = command.arguments { params["arguments"] = .array(args) }
        let r: JSONValue? = try await send("workspace/executeCommand", params)
        return r
    }

    /// Document symbols as a tree (flat `SymbolInformation` results are nested by range containment).
    public func documentSymbols(uri: URL) async throws -> [Symbol] {
        guard serverCapabilities.supportsDocumentSymbols else { return [] }
        let r = try await send("textDocument/documentSymbol", [
            "textDocument": ["uri": .string(DocumentURI.string(from: uri))],
        ], as: SymbolsResult.self)
        return r.isHierarchical ? r.symbols : SymbolsResult.nest(r.symbols)
    }

    /// Workspace symbols (flat; each carries `uri`).
    public func workspaceSymbols(query: String) async throws -> [Symbol] {
        guard serverCapabilities.supportsWorkspaceSymbols else { return [] }
        return try await send("workspace/symbol", ["query": .string(query)], as: SymbolsResult.self).symbols
    }

    /// Escape hatch for custom requests.
    public func sendRequest<P: Encodable & Sendable, R: Decodable & Sendable>(_ method: String, _ params: P,
                                                                             as type: R.Type = R.self) async throws -> R {
        try await connection.request(method, params, timeout: requestTimeout)
    }

    public func sendNotification<P: Encodable & Sendable>(_ method: String, _ params: P) async throws {
        try await connection.notify(method, params)
    }

    // MARK: Capabilities

    static let clientCapabilities: JSONValue = {
        let markup: JSONValue = ["markdown", "plaintext"]
        let symbolKinds: JSONValue = .array((1...26).map { .number(Double($0)) })
        return [
            "general": [
                "positionEncodings": ["utf-8", "utf-16"],
                "staleRequestSupport": ["cancel": true, "retryOnContentModified": []],
                "markdown": ["parser": "Fien", "version": "1.0"],
            ],
            "offsetEncoding": ["utf-8", "utf-16"], // clangd extension
            "window": [
                "workDoneProgress": true,
                "showMessage": ["messageActionItem": ["additionalPropertiesSupport": false]],
                "showDocument": ["support": false],
            ],
            "workspace": [
                "applyEdit": true,
                "workspaceEdit": [
                    "documentChanges": true,
                    "resourceOperations": ["create", "rename", "delete"],
                    "failureHandling": "abort",
                    "normalizesLineEndings": false,
                ],
                "configuration": true,
                "workspaceFolders": true,
                "didChangeConfiguration": ["dynamicRegistration": false],
                "didChangeWatchedFiles": ["dynamicRegistration": false],
                "symbol": ["dynamicRegistration": false, "symbolKind": ["valueSet": symbolKinds]],
                "executeCommand": ["dynamicRegistration": false],
            ],
            "textDocument": [
                "synchronization": ["dynamicRegistration": false, "didSave": true, "willSave": false,
                                    "willSaveWaitUntil": false],
                "completion": [
                    "dynamicRegistration": false,
                    "contextSupport": true,
                    "completionItem": [
                        "snippetSupport": true,
                        "commitCharactersSupport": true,
                        "documentationFormat": markup,
                        "deprecatedSupport": true,
                        "preselectSupport": true,
                        "tagSupport": ["valueSet": [1]],
                        "insertReplaceSupport": true,
                        "resolveSupport": ["properties": ["documentation", "detail", "additionalTextEdits"]],
                        "insertTextModeSupport": ["valueSet": [1, 2]],
                        "labelDetailsSupport": true,
                    ],
                    "completionItemKind": ["valueSet": .array((1...25).map { .number(Double($0)) })],
                    "completionList": ["itemDefaults": ["commitCharacters", "editRange", "insertTextFormat",
                                                        "insertTextMode", "data"]],
                ],
                "hover": ["dynamicRegistration": false, "contentFormat": markup],
                "signatureHelp": [
                    "dynamicRegistration": false,
                    "contextSupport": true,
                    "signatureInformation": [
                        "documentationFormat": markup,
                        "parameterInformation": ["labelOffsetSupport": true],
                        "activeParameterSupport": true,
                    ],
                ],
                "declaration": ["dynamicRegistration": false, "linkSupport": true],
                "definition": ["dynamicRegistration": false, "linkSupport": true],
                "typeDefinition": ["dynamicRegistration": false, "linkSupport": true],
                "implementation": ["dynamicRegistration": false, "linkSupport": true],
                "references": ["dynamicRegistration": false],
                "documentSymbol": [
                    "dynamicRegistration": false,
                    "hierarchicalDocumentSymbolSupport": true,
                    "symbolKind": ["valueSet": symbolKinds],
                ],
                "formatting": ["dynamicRegistration": false],
                "rangeFormatting": ["dynamicRegistration": false],
                "rename": ["dynamicRegistration": false, "prepareSupport": true],
                "codeAction": [
                    "dynamicRegistration": false,
                    "isPreferredSupport": true,
                    "disabledSupport": true,
                    "dataSupport": true,
                    "resolveSupport": ["properties": ["edit"]],
                    "codeActionLiteralSupport": [
                        "codeActionKind": ["valueSet": ["", "quickfix", "refactor", "refactor.extract",
                                                        "refactor.inline", "refactor.rewrite", "source",
                                                        "source.organizeImports", "source.fixAll"]],
                    ],
                ],
                "publishDiagnostics": [
                    "relatedInformation": true,
                    "versionSupport": true,
                    "tagSupport": ["valueSet": [1, 2]],
                    "codeDescriptionSupport": true,
                    "dataSupport": true,
                ],
            ],
        ]
    }()
}

struct DidChangeParams: Encodable, Sendable {
    var textDocument: OptionalVersionedTextDocumentIdentifier
    var contentChanges: [TextDocumentContentChange]
}
