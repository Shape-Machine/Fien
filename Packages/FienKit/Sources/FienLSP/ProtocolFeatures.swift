import Foundation

// MARK: - Diagnostics

public enum DiagnosticSeverity: Int, Sendable, Hashable, Codable, Comparable {
    case error = 1, warning = 2, information = 3, hint = 4
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// `integer | string` diagnostic code.
public enum DiagnosticCode: Sendable, Hashable, Codable, CustomStringConvertible {
    case int(Int)
    case string(String)
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .int(Int(d)) }
        else { self = .string(try c.decode(String.self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .int(let i): try c.encode(i)
        case .string(let s): try c.encode(s)
        }
    }
    public var description: String {
        switch self {
        case .int(let i): String(i)
        case .string(let s): s
        }
    }
}

public struct DiagnosticRelatedInformation: Sendable, Hashable, Codable {
    public var location: Location
    public var message: String
    public init(location: Location, message: String) {
        self.location = location
        self.message = message
    }
}

public struct CodeDescription: Sendable, Hashable, Codable {
    public var href: String
}

public struct Diagnostic: Sendable, Hashable, Codable {
    public var range: LSPRange
    public var severity: DiagnosticSeverity?
    public var code: DiagnosticCode?
    public var codeDescription: CodeDescription?
    public var source: String?
    public var message: String
    /// 1 = unnecessary, 2 = deprecated.
    public var tags: [Int]?
    public var relatedInformation: [DiagnosticRelatedInformation]?
    /// Preserved so the diagnostic can be sent back verbatim in code action requests.
    public var data: JSONValue?

    public init(range: LSPRange, severity: DiagnosticSeverity? = nil, code: DiagnosticCode? = nil,
                source: String? = nil, message: String, tags: [Int]? = nil,
                relatedInformation: [DiagnosticRelatedInformation]? = nil, data: JSONValue? = nil) {
        self.range = range
        self.severity = severity
        self.code = code
        self.source = source
        self.message = message
        self.tags = tags
        self.relatedInformation = relatedInformation
        self.data = data
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        range = try c.decode(LSPRange.self, forKey: AnyKey("range"))
        severity = c.lenient(DiagnosticSeverity.self, AnyKey("severity"))
        code = c.lenient(DiagnosticCode.self, AnyKey("code"))
        codeDescription = c.lenient(CodeDescription.self, AnyKey("codeDescription"))
        source = c.lenient(String.self, AnyKey("source"))
        message = c.lenient(String.self, AnyKey("message")) ?? ""
        tags = c.lenient([Int].self, AnyKey("tags"))
        relatedInformation = c.lenientArray(DiagnosticRelatedInformation.self, AnyKey("relatedInformation"))
        data = c.lenient(JSONValue.self, AnyKey("data"))
    }
}

public struct PublishDiagnosticsParams: Sendable, Hashable, Decodable {
    public var uri: String
    public var version: Int?
    public var diagnostics: [Diagnostic]
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        uri = try c.decode(String.self, forKey: AnyKey("uri"))
        version = c.lenient(Int.self, AnyKey("version"))
        diagnostics = c.lenientArray(Diagnostic.self, AnyKey("diagnostics")) ?? []
    }
}

// MARK: - Completion

public struct CompletionItemKind: RawRepresentable, Sendable, Hashable, Codable {
    public var rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try Int(from: decoder) }
    public func encode(to encoder: any Encoder) throws { try rawValue.encode(to: encoder) }

    public static let text = Self(rawValue: 1), method = Self(rawValue: 2), function = Self(rawValue: 3)
    public static let constructor = Self(rawValue: 4), field = Self(rawValue: 5), variable = Self(rawValue: 6)
    public static let `class` = Self(rawValue: 7), interface = Self(rawValue: 8), module = Self(rawValue: 9)
    public static let property = Self(rawValue: 10), unit = Self(rawValue: 11), value = Self(rawValue: 12)
    public static let `enum` = Self(rawValue: 13), keyword = Self(rawValue: 14), snippet = Self(rawValue: 15)
    public static let color = Self(rawValue: 16), file = Self(rawValue: 17), reference = Self(rawValue: 18)
    public static let folder = Self(rawValue: 19), enumMember = Self(rawValue: 20), constant = Self(rawValue: 21)
    public static let `struct` = Self(rawValue: 22), event = Self(rawValue: 23), `operator` = Self(rawValue: 24)
    public static let typeParameter = Self(rawValue: 25)
}

public enum InsertTextFormat: Int, Sendable, Hashable, Codable {
    case plainText = 1
    case snippet = 2
}

/// `TextEdit | InsertReplaceEdit`.
public enum CompletionTextEdit: Sendable, Hashable, Codable {
    case edit(TextEdit)
    case insertReplace(InsertReplaceEdit)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        if c.contains(AnyKey("insert")) || c.contains(AnyKey("replace")) {
            self = .insertReplace(try InsertReplaceEdit(from: decoder))
        } else {
            self = .edit(try TextEdit(from: decoder))
        }
    }
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .edit(let e): try e.encode(to: encoder)
        case .insertReplace(let e): try e.encode(to: encoder)
        }
    }
    public var newText: String {
        switch self {
        case .edit(let e): e.newText
        case .insertReplace(let e): e.newText
        }
    }
    /// The range to replace. `preferReplace` picks `replace` over `insert` for InsertReplaceEdit.
    public func range(preferReplace: Bool = true) -> LSPRange {
        switch self {
        case .edit(let e): e.range
        case .insertReplace(let e): preferReplace ? e.replace : e.insert
        }
    }
}

public struct CompletionItemLabelDetails: Sendable, Hashable, Codable {
    public var detail: String?
    public var description: String?
}

public struct CompletionItem: Sendable, Hashable, Codable {
    public var label: String
    public var labelDetails: CompletionItemLabelDetails?
    public var kind: CompletionItemKind?
    public var tags: [Int]?
    public var detail: String?
    public var documentation: MarkupContent?
    public var deprecated: Bool?
    public var preselect: Bool?
    public var sortText: String?
    public var filterText: String?
    public var insertText: String?
    public var insertTextFormat: InsertTextFormat?
    public var insertTextMode: Int?
    public var textEdit: CompletionTextEdit?
    public var textEditText: String?
    public var additionalTextEdits: [TextEdit]?
    public var commitCharacters: [String]?
    public var command: Command?
    /// Opaque server data, preserved for `completionItem/resolve`.
    public var data: JSONValue?

    public init(label: String, kind: CompletionItemKind? = nil, detail: String? = nil,
                documentation: MarkupContent? = nil, insertText: String? = nil,
                insertTextFormat: InsertTextFormat? = nil, textEdit: CompletionTextEdit? = nil,
                additionalTextEdits: [TextEdit]? = nil, sortText: String? = nil, filterText: String? = nil,
                preselect: Bool? = nil, data: JSONValue? = nil) {
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.insertText = insertText
        self.insertTextFormat = insertTextFormat
        self.textEdit = textEdit
        self.additionalTextEdits = additionalTextEdits
        self.sortText = sortText
        self.filterText = filterText
        self.preselect = preselect
        self.data = data
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        label = try c.decode(String.self, forKey: AnyKey("label"))
        labelDetails = c.lenient(CompletionItemLabelDetails.self, AnyKey("labelDetails"))
        kind = c.lenient(CompletionItemKind.self, AnyKey("kind"))
        tags = c.lenient([Int].self, AnyKey("tags"))
        detail = c.lenient(String.self, AnyKey("detail"))
        documentation = c.lenient(MarkupContent.self, AnyKey("documentation"))
        deprecated = c.lenient(Bool.self, AnyKey("deprecated"))
        preselect = c.lenient(Bool.self, AnyKey("preselect"))
        sortText = c.lenient(String.self, AnyKey("sortText"))
        filterText = c.lenient(String.self, AnyKey("filterText"))
        insertText = c.lenient(String.self, AnyKey("insertText"))
        insertTextFormat = c.lenient(InsertTextFormat.self, AnyKey("insertTextFormat"))
        insertTextMode = c.lenient(Int.self, AnyKey("insertTextMode"))
        textEdit = c.lenient(CompletionTextEdit.self, AnyKey("textEdit"))
        textEditText = c.lenient(String.self, AnyKey("textEditText"))
        additionalTextEdits = c.lenientArray(TextEdit.self, AnyKey("additionalTextEdits"))
        commitCharacters = c.lenient([String].self, AnyKey("commitCharacters"))
        command = c.lenient(Command.self, AnyKey("command"))
        data = c.lenient(JSONValue.self, AnyKey("data"))
    }

    public var isSnippet: Bool { insertTextFormat == .snippet }

    /// The text that should be inserted (before snippet expansion).
    public var effectiveInsertText: String { textEdit?.newText ?? insertText ?? label }

    /// The text used for client-side filtering.
    public var effectiveFilterText: String { filterText ?? label }

    /// Documentation normalized to markdown, if any.
    public var documentationMarkdown: String? { documentation?.markdown }
}

/// Defaults a `CompletionList` may supply for its items (LSP 3.17).
public struct CompletionItemDefaults: Sendable, Hashable, Decodable {
    public var commitCharacters: [String]?
    public var editRange: CompletionTextEdit?
    public var insertTextFormat: InsertTextFormat?
    public var insertTextMode: Int?
    public var data: JSONValue?

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        commitCharacters = c.lenient([String].self, AnyKey("commitCharacters"))
        insertTextFormat = c.lenient(InsertTextFormat.self, AnyKey("insertTextFormat"))
        insertTextMode = c.lenient(Int.self, AnyKey("insertTextMode"))
        data = c.lenient(JSONValue.self, AnyKey("data"))
        if let r = c.lenient(LSPRange.self, AnyKey("editRange")) {
            editRange = .edit(TextEdit(range: r, newText: ""))
        } else if let ir = c.lenient([String: LSPRange].self, AnyKey("editRange")),
                  let ins = ir["insert"], let rep = ir["replace"] {
            editRange = .insertReplace(InsertReplaceEdit(newText: "", insert: ins, replace: rep))
        }
    }

    func apply(to item: CompletionItem) -> CompletionItem {
        var item = item
        if item.commitCharacters == nil { item.commitCharacters = commitCharacters }
        if item.insertTextFormat == nil { item.insertTextFormat = insertTextFormat }
        if item.insertTextMode == nil { item.insertTextMode = insertTextMode }
        if item.data == nil { item.data = data }
        if item.textEdit == nil, let er = editRange {
            let text = item.textEditText ?? item.insertText ?? item.label
            switch er {
            case .edit(let e): item.textEdit = .edit(TextEdit(range: e.range, newText: text))
            case .insertReplace(let e):
                item.textEdit = .insertReplace(InsertReplaceEdit(newText: text, insert: e.insert, replace: e.replace))
            }
        }
        return item
    }
}

public struct CompletionList: Sendable, Hashable, Decodable {
    public var isIncomplete: Bool
    public var items: [CompletionItem]

    public init(isIncomplete: Bool, items: [CompletionItem]) {
        self.isIncomplete = isIncomplete
        self.items = items
    }

    /// Accepts `CompletionItem[] | CompletionList | null`; applies `itemDefaults`.
    public init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        if single.decodeNil() { self.init(isIncomplete: false, items: []); return }
        if let arr = try? single.decode([LenientElement<CompletionItem>].self) {
            self.init(isIncomplete: false, items: arr.compactMap(\.value))
            return
        }
        let c = try decoder.container(keyedBy: AnyKey.self)
        let items = c.lenientArray(CompletionItem.self, AnyKey("items")) ?? []
        let defaults = c.lenient(CompletionItemDefaults.self, AnyKey("itemDefaults"))
        self.init(isIncomplete: c.lenient(Bool.self, AnyKey("isIncomplete")) ?? false,
                  items: defaults.map { d in items.map { d.apply(to: $0) } } ?? items)
    }
}

public enum CompletionTriggerKind: Int, Sendable, Codable {
    case invoked = 1
    case triggerCharacter = 2
    case triggerForIncompleteCompletions = 3
}

// MARK: - Hover

public struct Hover: Sendable, Hashable, Decodable {
    /// Contents normalized to a single markdown string.
    public var markdown: String
    public var range: LSPRange?

    public init(markdown: String, range: LSPRange? = nil) {
        self.markdown = markdown
        self.range = range
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        range = c.lenient(LSPRange.self, AnyKey("range"))
        let contents = c.lenient(JSONValue.self, AnyKey("contents")) ?? .null
        markdown = Hover.normalize(contents)
    }

    static func normalize(_ v: JSONValue) -> String {
        switch v {
        case .string(let s): return s // MarkedString as string is markdown
        case .array(let items):
            return items.map(normalize).filter { !$0.isEmpty }.joined(separator: "\n\n---\n\n")
        case .object(let o):
            if let lang = o["language"]?.stringValue {
                let value = o["value"]?.stringValue ?? ""
                return value.isEmpty ? "" : "```\(lang)\n\(value)\n```"
            }
            let value = o["value"]?.stringValue ?? ""
            return o["kind"]?.stringValue == "plaintext" ? MarkupContent.escapeMarkdown(value) : value
        default: return ""
        }
    }
}

// MARK: - Signature help

/// `string | [start, end]` parameter label (offsets are UTF-16 into the signature label per spec).
public enum ParameterLabel: Sendable, Hashable, Codable {
    case string(String)
    case offsets(Int, Int)
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s); return }
        let a = try c.decode([Int].self)
        guard a.count == 2 else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected [start, end]")
        }
        self = .offsets(a[0], a[1])
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .offsets(let a, let b): try c.encode([a, b])
        }
    }

    /// Resolves to the label text, given the signature's label.
    public func text(in signatureLabel: String) -> String {
        switch self {
        case .string(let s): return s
        case .offsets(let a, let b):
            let u = Array(signatureLabel.utf16)
            let lo = max(0, min(a, u.count)), hi = max(lo, min(b, u.count))
            return String(decoding: u[lo..<hi], as: UTF16.self)
        }
    }

    /// The range of this parameter within the signature label, in UTF-16 offsets.
    public func utf16Range(in signatureLabel: String) -> Range<Int>? {
        switch self {
        case .offsets(let a, let b):
            let n = signatureLabel.utf16.count
            let lo = max(0, min(a, n))
            return lo..<max(lo, min(b, n))
        case .string(let s):
            guard !s.isEmpty, let r = signatureLabel.range(of: s) else { return nil }
            let lo = signatureLabel.utf16.distance(from: signatureLabel.startIndex, to: r.lowerBound)
            return lo..<(lo + s.utf16.count)
        }
    }
}

public struct ParameterInformation: Sendable, Hashable, Codable {
    public var label: ParameterLabel
    public var documentation: MarkupContent?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        label = try c.decode(ParameterLabel.self, forKey: AnyKey("label"))
        documentation = c.lenient(MarkupContent.self, AnyKey("documentation"))
    }
}

public struct SignatureInformation: Sendable, Hashable, Codable {
    public var label: String
    public var documentation: MarkupContent?
    public var parameters: [ParameterInformation]?
    public var activeParameter: Int?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        label = try c.decode(String.self, forKey: AnyKey("label"))
        documentation = c.lenient(MarkupContent.self, AnyKey("documentation"))
        parameters = c.lenientArray(ParameterInformation.self, AnyKey("parameters"))
        activeParameter = c.lenient(Int.self, AnyKey("activeParameter"))
    }
}

public struct SignatureHelp: Sendable, Hashable, Codable {
    public var signatures: [SignatureInformation]
    public var activeSignature: Int?
    public var activeParameter: Int?
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        signatures = c.lenientArray(SignatureInformation.self, AnyKey("signatures")) ?? []
        activeSignature = c.lenient(Int.self, AnyKey("activeSignature"))
        activeParameter = c.lenient(Int.self, AnyKey("activeParameter"))
    }

    /// Active parameter index for the active signature (signature-level value wins).
    public var resolvedActiveParameter: Int? {
        let idx = activeSignature ?? 0
        if signatures.indices.contains(idx), let p = signatures[idx].activeParameter { return p }
        return activeParameter
    }
}

// MARK: - Code actions

public struct CodeActionDisabled: Sendable, Hashable, Codable {
    public var reason: String
}

public struct CodeAction: Sendable, Hashable, Codable {
    public var title: String
    public var kind: String?
    public var diagnostics: [Diagnostic]?
    public var isPreferred: Bool?
    public var disabled: CodeActionDisabled?
    public var edit: WorkspaceEdit?
    public var command: Command?
    /// Preserved for `codeAction/resolve`.
    public var data: JSONValue?

    public init(title: String, kind: String? = nil, diagnostics: [Diagnostic]? = nil, isPreferred: Bool? = nil,
                disabled: CodeActionDisabled? = nil, edit: WorkspaceEdit? = nil, command: Command? = nil,
                data: JSONValue? = nil) {
        self.title = title
        self.kind = kind
        self.diagnostics = diagnostics
        self.isPreferred = isPreferred
        self.disabled = disabled
        self.edit = edit
        self.command = command
        self.data = data
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        title = try c.decode(String.self, forKey: AnyKey("title"))
        kind = c.lenient(String.self, AnyKey("kind"))
        diagnostics = c.lenientArray(Diagnostic.self, AnyKey("diagnostics"))
        isPreferred = c.lenient(Bool.self, AnyKey("isPreferred"))
        disabled = c.lenient(CodeActionDisabled.self, AnyKey("disabled"))
        edit = c.lenient(WorkspaceEdit.self, AnyKey("edit"))
        command = c.lenient(Command.self, AnyKey("command"))
        data = c.lenient(JSONValue.self, AnyKey("data"))
    }
}

/// A code action result entry: either a bare `Command` or a `CodeAction`.
public enum CodeActionOrCommand: Sendable, Hashable, Codable {
    case command(Command)
    case action(CodeAction)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        if c.lenient(String.self, AnyKey("command")) != nil, !c.contains(AnyKey("edit")),
           !c.contains(AnyKey("kind")) {
            self = .command(try Command(from: decoder))
        } else {
            self = .action(try CodeAction(from: decoder))
        }
    }
    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .command(let c): try c.encode(to: encoder)
        case .action(let a): try a.encode(to: encoder)
        }
    }
    public var title: String {
        switch self {
        case .command(let c): c.title
        case .action(let a): a.title
        }
    }
}

// MARK: - Symbols

public struct SymbolKind: RawRepresentable, Sendable, Hashable, Codable {
    public var rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try Int(from: decoder) }
    public func encode(to encoder: any Encoder) throws { try rawValue.encode(to: encoder) }

    public static let file = Self(rawValue: 1), module = Self(rawValue: 2), namespace = Self(rawValue: 3)
    public static let package = Self(rawValue: 4), `class` = Self(rawValue: 5), method = Self(rawValue: 6)
    public static let property = Self(rawValue: 7), field = Self(rawValue: 8), constructor = Self(rawValue: 9)
    public static let `enum` = Self(rawValue: 10), interface = Self(rawValue: 11), function = Self(rawValue: 12)
    public static let variable = Self(rawValue: 13), constant = Self(rawValue: 14), string = Self(rawValue: 15)
    public static let number = Self(rawValue: 16), boolean = Self(rawValue: 17), array = Self(rawValue: 18)
    public static let object = Self(rawValue: 19), key = Self(rawValue: 20), null = Self(rawValue: 21)
    public static let enumMember = Self(rawValue: 22), `struct` = Self(rawValue: 23), event = Self(rawValue: 24)
    public static let `operator` = Self(rawValue: 25), typeParameter = Self(rawValue: 26)
}

/// Hierarchical `DocumentSymbol`.
public struct DocumentSymbol: Sendable, Hashable, Decodable {
    public var name: String
    public var detail: String?
    public var kind: SymbolKind
    public var deprecated: Bool?
    public var range: LSPRange
    public var selectionRange: LSPRange
    public var children: [DocumentSymbol]?

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        name = try c.decode(String.self, forKey: AnyKey("name"))
        detail = c.lenient(String.self, AnyKey("detail"))
        kind = c.lenient(SymbolKind.self, AnyKey("kind")) ?? .variable
        deprecated = c.lenient(Bool.self, AnyKey("deprecated"))
        range = try c.decode(LSPRange.self, forKey: AnyKey("range"))
        selectionRange = c.lenient(LSPRange.self, AnyKey("selectionRange")) ?? range
        children = c.lenientArray(DocumentSymbol.self, AnyKey("children"))
    }
}

/// Flat `SymbolInformation` / `WorkspaceSymbol` (location may lack a range).
public struct SymbolInformation: Sendable, Hashable, Decodable {
    public var name: String
    public var kind: SymbolKind
    public var deprecated: Bool?
    public var uri: String
    public var range: LSPRange?
    public var containerName: String?

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        name = try c.decode(String.self, forKey: AnyKey("name"))
        kind = c.lenient(SymbolKind.self, AnyKey("kind")) ?? .variable
        deprecated = c.lenient(Bool.self, AnyKey("deprecated"))
        containerName = c.lenient(String.self, AnyKey("containerName"))
        let loc = try c.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey("location"))
        uri = try loc.decode(String.self, forKey: AnyKey("uri"))
        range = loc.lenient(LSPRange.self, AnyKey("range"))
    }
}

/// Normalized symbol tree used for both `DocumentSymbol[]` and `SymbolInformation[]` results.
public struct Symbol: Sendable, Hashable, Identifiable {
    public var id: String { "\(uri ?? ""):\(selectionRange.start):\(name)" }
    public var name: String
    public var detail: String?
    public var kind: SymbolKind
    public var deprecated: Bool
    /// Full extent of the symbol.
    public var range: LSPRange
    /// The range to reveal/select (typically the name).
    public var selectionRange: LSPRange
    /// Present for flat (`SymbolInformation`/workspace) results.
    public var uri: String?
    public var containerName: String?
    public var children: [Symbol]

    public init(name: String, detail: String? = nil, kind: SymbolKind, deprecated: Bool = false, range: LSPRange,
                selectionRange: LSPRange? = nil, uri: String? = nil, containerName: String? = nil,
                children: [Symbol] = []) {
        self.name = name
        self.detail = detail
        self.kind = kind
        self.deprecated = deprecated
        self.range = range
        self.selectionRange = selectionRange ?? range
        self.uri = uri
        self.containerName = containerName
        self.children = children
    }

    init(_ ds: DocumentSymbol) {
        self.init(name: ds.name, detail: ds.detail, kind: ds.kind, deprecated: ds.deprecated ?? false,
                  range: ds.range, selectionRange: ds.selectionRange,
                  children: (ds.children ?? []).map(Symbol.init))
    }

    init(_ si: SymbolInformation) {
        let r = si.range ?? LSPRange(startLine: 0, startCharacter: 0, endLine: 0, endCharacter: 0)
        self.init(name: si.name, kind: si.kind, deprecated: si.deprecated ?? false, range: r,
                  selectionRange: r, uri: si.uri, containerName: si.containerName)
    }

    /// Depth-first flattening of the tree.
    public var flattened: [Symbol] { [self] + children.flatMap(\.flattened) }
}

/// Decodes `DocumentSymbol[] | SymbolInformation[] | WorkspaceSymbol[] | null`.
struct SymbolsResult: Decodable {
    var symbols: [Symbol]
    var isHierarchical: Bool

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { symbols = []; isHierarchical = false; return }
        // Decode each element once, typed, in place (no JSONValue round trip).
        let raw = (try? c.decode([SymbolElement].self)) ?? []
        if raw.contains(where: \.hasLocation) {
            symbols = raw.compactMap(\.information).map(Symbol.init)
            isHierarchical = false
        } else {
            symbols = raw.compactMap(\.document).map(Symbol.init)
            isHierarchical = true
        }
    }

    /// One array element: `SymbolInformation`/`WorkspaceSymbol` (has `location`) or `DocumentSymbol`.
    struct SymbolElement: Decodable {
        var hasLocation = false
        var information: SymbolInformation?
        var document: DocumentSymbol?
        init(from decoder: any Decoder) throws {
            guard let k = try? decoder.container(keyedBy: AnyKey.self) else { return }
            if k.contains(AnyKey("location")) {
                hasLocation = true
                information = try? SymbolInformation(from: decoder)
            } else {
                document = try? DocumentSymbol(from: decoder)
            }
        }
    }

    /// Builds a tree from flat symbols by range containment (per document).
    static func nest(_ flat: [Symbol]) -> [Symbol] {
        let sorted = flat.sorted {
            if $0.range.start != $1.range.start { return $0.range.start < $1.range.start }
            return $0.range.end > $1.range.end // larger first
        }
        // Build with index-based stack then materialize.
        var nodes = sorted
        var childIdx = Array(repeating: [Int](), count: nodes.count)
        var roots: [Int] = []
        var stack: [Int] = []
        for i in nodes.indices {
            while let top = stack.last,
                  !(nodes[top].range.contains(nodes[i].range) && nodes[top].range != nodes[i].range
                    && nodes[top].uri == nodes[i].uri) {
                stack.removeLast()
            }
            if let top = stack.last { childIdx[top].append(i) } else { roots.append(i) }
            stack.append(i)
        }
        func build(_ i: Int) -> Symbol {
            nodes[i].children = childIdx[i].map(build)
            return nodes[i]
        }
        let result = roots.map(build)
        nodes.removeAll()
        return result
    }
}

// MARK: - Rename

public struct PrepareRenameResult: Sendable, Hashable {
    /// Range of the symbol to rename; nil when the server requests default behavior.
    public var range: LSPRange?
    public var placeholder: String?
    public init(range: LSPRange?, placeholder: String?) {
        self.range = range
        self.placeholder = placeholder
    }
}

struct PrepareRenameResponse: Decodable {
    var result: PrepareRenameResult?
    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { result = nil; return }
        if let r = try? c.decode(LSPRange.self) { result = PrepareRenameResult(range: r, placeholder: nil); return }
        let k = try decoder.container(keyedBy: AnyKey.self)
        if let r = k.lenient(LSPRange.self, AnyKey("range")) {
            result = PrepareRenameResult(range: r, placeholder: k.lenient(String.self, AnyKey("placeholder")))
        } else if k.lenient(Bool.self, AnyKey("defaultBehavior")) == true {
            result = PrepareRenameResult(range: nil, placeholder: nil)
        } else {
            result = nil
        }
    }
}

// MARK: - Document sync

/// A `textDocument/didChange` content change: incremental (with range) or full text.
public struct TextDocumentContentChange: Sendable, Hashable, Codable {
    public var range: LSPRange?
    public var text: String

    public init(range: LSPRange?, text: String) {
        self.range = range
        self.text = text
    }
    public static func incremental(_ range: LSPRange, _ text: String) -> Self { Self(range: range, text: text) }
    public static func full(_ text: String) -> Self { Self(range: nil, text: text) }
}

public enum TextDocumentSyncKind: Int, Sendable, Hashable, Codable {
    case none = 0
    case full = 1
    case incremental = 2
}

public struct FormattingOptions: Sendable, Hashable, Codable {
    public var tabSize: Int
    public var insertSpaces: Bool
    public var trimTrailingWhitespace: Bool?
    public var insertFinalNewline: Bool?
    public var trimFinalNewlines: Bool?
    public init(tabSize: Int, insertSpaces: Bool, trimTrailingWhitespace: Bool? = nil,
                insertFinalNewline: Bool? = nil, trimFinalNewlines: Bool? = nil) {
        self.tabSize = tabSize
        self.insertSpaces = insertSpaces
        self.trimTrailingWhitespace = trimTrailingWhitespace
        self.insertFinalNewline = insertFinalNewline
        self.trimFinalNewlines = trimFinalNewlines
    }
}
