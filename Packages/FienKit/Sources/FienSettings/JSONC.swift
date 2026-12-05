import Foundation

public struct JSONCError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// JSON with comments (`//`, `/* */`) and trailing commas.
public enum JSONC {
    /// Parses JSONC into Foundation objects (`[String: Any]`, `[Any]`, `String`, `NSNumber`, `NSNull`).
    public static func parse(_ data: Data) throws -> Any {
        guard let text = String(data: data, encoding: .utf8) else { throw JSONCError("File is not valid UTF-8") }
        let cleaned = stripCommentsAndTrailingCommas(text)
        if cleaned.allSatisfy(\.isWhitespace) { throw JSONCError("File is empty") }
        do {
            return try JSONSerialization.jsonObject(with: Data(cleaned.utf8), options: [.fragmentsAllowed])
        } catch {
            throw JSONCError(describe(error))
        }
    }

    /// Parses JSONC into a typed `JSONValue`.
    public static func parseValue(_ data: Data) throws -> JSONValue {
        guard let text = String(data: data, encoding: .utf8) else { throw JSONCError("File is not valid UTF-8") }
        return try parseValue(text)
    }

    public static func parseValue(_ text: String) throws -> JSONValue {
        let cleaned = stripCommentsAndTrailingCommas(text)
        if cleaned.allSatisfy(\.isWhitespace) { throw JSONCError("File is empty") }
        // Validate with JSONSerialization first: its errors carry line/column information.
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: Data(cleaned.utf8), options: [.fragmentsAllowed])
        } catch {
            throw JSONCError(describe(error))
        }
        return JSONValue(foundation: object)
    }

    /// Removes comments and trailing commas. Removed characters are replaced by spaces (newlines are
    /// kept) so line/column positions in parser errors still point at the original text.
    public static func stripCommentsAndTrailingCommas(_ s: String) -> String {
        var out = Array(s.utf8)
        let n = out.count
        let quote = UInt8(ascii: "\""), slash = UInt8(ascii: "/"), star = UInt8(ascii: "*")
        let backslash = UInt8(ascii: "\\"), newline = UInt8(ascii: "\n"), space = UInt8(ascii: " ")
        var i = 0
        var lastSignificant = -1
        while i < n {
            let c = out[i]
            if c == quote {
                i += 1
                while i < n, out[i] != quote, out[i] != newline {
                    if out[i] == backslash { i += 1 }
                    i += 1
                }
                lastSignificant = min(i, n - 1)
                i += 1
            } else if c == slash, i + 1 < n, out[i + 1] == slash {
                while i < n, out[i] != newline { out[i] = space; i += 1 }
            } else if c == slash, i + 1 < n, out[i + 1] == star {
                out[i] = space; out[i + 1] = space; i += 2
                while i < n, !(out[i] == star && i + 1 < n && out[i + 1] == slash) {
                    if out[i] != newline { out[i] = space }
                    i += 1
                }
                if i < n { out[i] = space; if i + 1 < n { out[i + 1] = space }; i += 2 }
            } else if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") {
                if lastSignificant >= 0, out[lastSignificant] == UInt8(ascii: ",") { out[lastSignificant] = space }
                lastSignificant = i
                i += 1
            } else {
                if !(c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) { lastSignificant = i }
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if let d = ns.userInfo[NSDebugDescriptionErrorKey] as? String { return d }
        return ns.localizedDescription
    }
}

/// A Codable, Hashable JSON value.
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? c.decode([String: JSONValue].self) { self = .object(o) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Converts a Foundation JSON object (from `JSONSerialization`).
    public init(foundation object: Any) {
        switch object {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(JSONValue.init(foundation:)))
        case let d as [String: Any]: self = .object(d.mapValues(JSONValue.init(foundation:)))
        default: self = .null
        }
    }

    public var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var doubleValue: Double? { if case .number(let d) = self { d } else { nil } }
    public var intValue: Int? {
        guard case .number(let d) = self, d.rounded() == d, abs(d) < 1e15 else { return nil }
        return Int(d)
    }
    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { a } else { nil } }
    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { o } else { nil } }

    /// Compact single-line JSON text with sorted object keys, e.g. `["a", "b"]`, `{"k": 1}`.
    public var jsonText: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let d):
            if d.rounded() == d, abs(d) < 1e15 { return String(Int(d)) }
            return String(d)
        case .string(let s): return Self.quote(s)
        case .array(let a): return "[" + a.map(\.jsonText).joined(separator: ", ") + "]"
        case .object(let o):
            if o.isEmpty { return "{}" }
            return "{ " + o.keys.sorted().map { Self.quote($0) + ": " + o[$0]!.jsonText }.joined(separator: ", ") + " }"
        }
    }

    static func quote(_ s: String) -> String {
        var r = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": r += "\\\""
            case "\\": r += "\\\\"
            case "\n": r += "\\n"
            case "\r": r += "\\r"
            case "\t": r += "\\t"
            default:
                if u.value < 0x20 { r += String(format: "\\u%04x", u.value) } else { r.unicodeScalars.append(u) }
            }
        }
        return r + "\""
    }
}
