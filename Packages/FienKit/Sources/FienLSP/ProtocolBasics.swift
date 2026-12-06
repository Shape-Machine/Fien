import Foundation

// MARK: - Lenient decoding helpers

extension KeyedDecodingContainer {
    /// Decodes a value if present and well-formed; returns nil otherwise (never throws).
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(T.self, forKey: key)) ?? nil
    }

    /// Decodes an array, dropping elements that fail to decode.
    func lenientArray<T: Decodable & Sendable>(_ type: T.Type, _ key: Key) -> [T]? {
        guard let raw = lenient([LenientElement<T>].self, key) else { return nil }
        return raw.compactMap(\.value)
    }
}

/// Wrapper that swallows decoding failures of individual array elements.
struct LenientElement<T: Decodable>: Decodable, Sendable where T: Sendable {
    let value: T?
    init(from decoder: any Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// A coding key built from any string (for ad-hoc container access).
struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

// MARK: - Position encoding

/// The unit in which `Position.character` is measured, as negotiated with the server.
public enum PositionEncoding: String, Sendable, Codable, Hashable, CaseIterable {
    case utf8 = "utf-8"
    case utf16 = "utf-16"
    case utf32 = "utf-32"
}

// MARK: - Basic structures

public struct Position: Sendable, Hashable, Codable, Comparable, CustomStringConvertible {
    public var line: Int
    public var character: Int
    public init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }
    public static func < (a: Position, b: Position) -> Bool {
        a.line != b.line ? a.line < b.line : a.character < b.character
    }
    public var description: String { "\(line):\(character)" }
}

public struct LSPRange: Sendable, Hashable, Codable, CustomStringConvertible {
    public var start: Position
    public var end: Position
    public init(start: Position, end: Position) {
        self.start = start
        self.end = end
    }
    public init(startLine: Int, startCharacter: Int, endLine: Int, endCharacter: Int) {
        self.init(start: Position(line: startLine, character: startCharacter),
                  end: Position(line: endLine, character: endCharacter))
    }
    public func contains(_ other: LSPRange) -> Bool { start <= other.start && other.end <= end }
    public func contains(_ p: Position) -> Bool { start <= p && p <= end }
    public var description: String { "\(start)-\(end)" }
}

/// Converts between `file://` URI strings and `URL`s.
public enum DocumentURI {
    public static func string(from url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.absoluteString : url.absoluteString
    }
    public static func url(from string: String) -> URL? {
        if let u = URL(string: string) { return u }
        if string.hasPrefix("/") { return URL(fileURLWithPath: string) }
        return nil
    }
}

public struct Location: Sendable, Hashable, Codable {
    public var uri: String
    public var range: LSPRange
    public init(uri: String, range: LSPRange) {
        self.uri = uri
        self.range = range
    }
    public var url: URL? { DocumentURI.url(from: uri) }
}

public struct LocationLink: Sendable, Hashable, Codable {
    public var originSelectionRange: LSPRange?
    public var targetUri: String
    public var targetRange: LSPRange
    public var targetSelectionRange: LSPRange
    public init(originSelectionRange: LSPRange? = nil, targetUri: String, targetRange: LSPRange,
                targetSelectionRange: LSPRange) {
        self.originSelectionRange = originSelectionRange
        self.targetUri = targetUri
        self.targetRange = targetRange
        self.targetSelectionRange = targetSelectionRange
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        originSelectionRange = c.lenient(LSPRange.self, AnyKey("originSelectionRange"))
        targetUri = try c.decode(String.self, forKey: AnyKey("targetUri"))
        let tr = c.lenient(LSPRange.self, AnyKey("targetRange"))
        let tsr = c.lenient(LSPRange.self, AnyKey("targetSelectionRange"))
        guard let range = tr ?? tsr else {
            throw DecodingError.keyNotFound(AnyKey("targetRange"), .init(codingPath: c.codingPath, debugDescription: "missing targetRange"))
        }
        targetRange = range
        targetSelectionRange = tsr ?? range
    }
    /// The location an editor should jump to.
    public var location: Location { Location(uri: targetUri, range: targetSelectionRange) }
}

/// Decodes `Location | Location[] | LocationLink[] | null` into a flat list of locations.
struct LocationsResult: Decodable {
    var locations: [Location]
    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { locations = []; return }
        if let one = try? c.decode(Location.self) { locations = [one]; return }
        if let link = try? c.decode(LocationLink.self) { locations = [link.location]; return }
        // Decode elements in place (no JSONValue round trip); undecodable elements are dropped.
        let items = (try? c.decode([LocationOrLink].self)) ?? []
        locations = items.compactMap(\.location)
    }

    /// One element of a `Location[] | LocationLink[]` array; never throws.
    struct LocationOrLink: Decodable {
        var location: Location?
        init(from decoder: any Decoder) throws {
            location = (try? Location(from: decoder)) ?? (try? LocationLink(from: decoder))?.location
        }
    }
}

// MARK: - Markup

public struct MarkupContent: Sendable, Hashable, Codable {
    public static let plaintext = "plaintext"
    public static let markdownKind = "markdown"

    public var kind: String
    public var value: String
    public init(kind: String = MarkupContent.markdownKind, value: String) {
        self.kind = kind
        self.value = value
    }
    public var isMarkdown: Bool { kind == MarkupContent.markdownKind }

    /// Accepts `string | MarkupContent | MarkedString` shapes.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            self.init(kind: MarkupContent.plaintext, value: s)
            return
        }
        let k = try decoder.container(keyedBy: AnyKey.self)
        if let lang = k.lenient(String.self, AnyKey("language")) {
            let v = k.lenient(String.self, AnyKey("value")) ?? ""
            self.init(kind: MarkupContent.markdownKind, value: "```\(lang)\n\(v)\n```")
            return
        }
        self.init(kind: k.lenient(String.self, AnyKey("kind")) ?? MarkupContent.plaintext,
                  value: k.lenient(String.self, AnyKey("value")) ?? "")
    }

    /// The content as markdown; plain text is escaped minimally so it renders literally.
    public var markdown: String {
        isMarkdown ? value : MarkupContent.escapeMarkdown(value)
    }

    static func escapeMarkdown(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            if "\\`*_{}[]<>#|".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }
}

// MARK: - Text edits

public struct TextEdit: Sendable, Hashable, Codable {
    public var range: LSPRange
    public var newText: String
    /// Present when the server sent an `AnnotatedTextEdit`.
    public var annotationId: String?
    public init(range: LSPRange, newText: String, annotationId: String? = nil) {
        self.range = range
        self.newText = newText
        self.annotationId = annotationId
    }
}

public struct InsertReplaceEdit: Sendable, Hashable, Codable {
    public var newText: String
    public var insert: LSPRange
    public var replace: LSPRange
    public init(newText: String, insert: LSPRange, replace: LSPRange) {
        self.newText = newText
        self.insert = insert
        self.replace = replace
    }
}

public struct OptionalVersionedTextDocumentIdentifier: Sendable, Hashable, Codable {
    public var uri: String
    public var version: Int?
    public init(uri: String, version: Int? = nil) {
        self.uri = uri
        self.version = version
    }
}

public struct TextDocumentEdit: Sendable, Hashable, Codable {
    public var textDocument: OptionalVersionedTextDocumentIdentifier
    public var edits: [TextEdit]
    public init(textDocument: OptionalVersionedTextDocumentIdentifier, edits: [TextEdit]) {
        self.textDocument = textDocument
        self.edits = edits
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        textDocument = try c.decode(OptionalVersionedTextDocumentIdentifier.self, forKey: AnyKey("textDocument"))
        edits = c.lenientArray(TextEdit.self, AnyKey("edits")) ?? []
    }
}

public struct FileOperationOptions: Sendable, Hashable, Codable {
    public var overwrite: Bool?
    public var ignoreIfExists: Bool?
    public var recursive: Bool?
    public var ignoreIfNotExists: Bool?
    public init(overwrite: Bool? = nil, ignoreIfExists: Bool? = nil, recursive: Bool? = nil, ignoreIfNotExists: Bool? = nil) {
        self.overwrite = overwrite
        self.ignoreIfExists = ignoreIfExists
        self.recursive = recursive
        self.ignoreIfNotExists = ignoreIfNotExists
    }
}

public struct CreateFile: Sendable, Hashable, Codable {
    public var kind: String = "create"
    public var uri: String
    public var options: FileOperationOptions?
    public init(uri: String, options: FileOperationOptions? = nil) {
        self.uri = uri
        self.options = options
    }
}

public struct RenameFile: Sendable, Hashable, Codable {
    public var kind: String = "rename"
    public var oldUri: String
    public var newUri: String
    public var options: FileOperationOptions?
    public init(oldUri: String, newUri: String, options: FileOperationOptions? = nil) {
        self.oldUri = oldUri
        self.newUri = newUri
        self.options = options
    }
}

public struct DeleteFile: Sendable, Hashable, Codable {
    public var kind: String = "delete"
    public var uri: String
    public var options: FileOperationOptions?
    public init(uri: String, options: FileOperationOptions? = nil) {
        self.uri = uri
        self.options = options
    }
}

/// One entry of `WorkspaceEdit.documentChanges`.
public enum DocumentChange: Sendable, Hashable, Codable {
    case edit(TextDocumentEdit)
    case create(CreateFile)
    case rename(RenameFile)
    case delete(DeleteFile)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        switch c.lenient(String.self, AnyKey("kind")) {
        case "create": self = .create(try CreateFile(from: decoder))
        case "rename": self = .rename(try RenameFile(from: decoder))
        case "delete": self = .delete(try DeleteFile(from: decoder))
        default: self = .edit(try TextDocumentEdit(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .edit(let e): try e.encode(to: encoder)
        case .create(let e): try e.encode(to: encoder)
        case .rename(let e): try e.encode(to: encoder)
        case .delete(let e): try e.encode(to: encoder)
        }
    }
}

public struct WorkspaceEdit: Sendable, Hashable, Codable {
    /// uri -> edits.
    public var changes: [String: [TextEdit]]?
    public var documentChanges: [DocumentChange]?

    public init(changes: [String: [TextEdit]]? = nil, documentChanges: [DocumentChange]? = nil) {
        self.changes = changes
        self.documentChanges = documentChanges
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        changes = c.lenient([String: [LenientElement<TextEdit>]].self, AnyKey("changes"))?
            .mapValues { $0.compactMap(\.value) }
        documentChanges = c.lenientArray(DocumentChange.self, AnyKey("documentChanges"))
    }

    /// All text edits grouped by document URI, merging `changes` and `documentChanges`
    /// (in `documentChanges` order). File operations are not included; see `fileOperations`.
    public var textEditsByURI: [(uri: String, version: Int?, edits: [TextEdit])] {
        var out: [(uri: String, version: Int?, edits: [TextEdit])] = []
        if let dc = documentChanges {
            for change in dc {
                if case .edit(let e) = change { out.append((e.textDocument.uri, e.textDocument.version, e.edits)) }
            }
        } else if let ch = changes {
            for uri in ch.keys.sorted() { out.append((uri, nil, ch[uri] ?? [])) }
        }
        return out
    }

    /// Every operation in the order it must be applied: `documentChanges` as given (text edits,
    /// creates, renames and deletes interleaved, per spec), or `changes` as text edits (sorted by URI)
    /// when there are no `documentChanges`. Apply these sequentially.
    public var operations: [DocumentChange] {
        if let dc = documentChanges { return dc }
        guard let ch = changes else { return [] }
        return ch.keys.sorted().map { uri in
            .edit(TextDocumentEdit(textDocument: .init(uri: uri), edits: ch[uri] ?? []))
        }
    }

    /// File create/rename/delete operations from `documentChanges`, in order.
    public var fileOperations: [DocumentChange] {
        (documentChanges ?? []).filter { if case .edit = $0 { return false }; return true }
    }

    public var isEmpty: Bool {
        (changes?.values.allSatisfy(\.isEmpty) ?? true) && (documentChanges?.isEmpty ?? true)
    }
}

// MARK: - Commands

public struct Command: Sendable, Hashable, Codable {
    public var title: String
    public var command: String
    public var arguments: [JSONValue]?
    public init(title: String, command: String, arguments: [JSONValue]? = nil) {
        self.title = title
        self.command = command
        self.arguments = arguments
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        command = try c.decode(String.self, forKey: AnyKey("command"))
        title = c.lenient(String.self, AnyKey("title")) ?? command
        arguments = c.lenient([JSONValue].self, AnyKey("arguments"))
    }
}
