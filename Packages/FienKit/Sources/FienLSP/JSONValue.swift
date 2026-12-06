import Foundation
import Synchronization

/// A dynamically-typed JSON value. Used for opaque protocol payloads
/// (`data` fields, initialization options, settings, server capabilities).
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Decodes without a `try?` cascade: a single `String` attempt either succeeds (the most common leaf)
    /// or fails with a type mismatch whose description names the actual kind, so at most one error is
    /// thrown per non-string node. Falls back to probing if the description is unrecognized.
    public init(from decoder: any Decoder) throws {
        JSONValue.Instrumentation.current?.codableInits.add(1, ordering: .relaxed)
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        let hint: String
        do {
            self = .string(try c.decode(String.self))
            return
        } catch DecodingError.typeMismatch(_, let ctx) {
            hint = ctx.debugDescription
        }
        if hint.contains("dictionary") || hint.contains("object") {
            self = .object(try c.decode([String: JSONValue].self))
        } else if hint.contains("array") {
            self = .array(try c.decode([JSONValue].self))
        } else if hint.contains("bool") {
            self = .bool(try c.decode(Bool.self))
        } else if hint.contains("number") {
            self = .number(try c.decode(Double.self))
        } else {
            if let b = try? c.decode(Bool.self) { self = .bool(b); return }
            if let n = try? c.decode(Double.self) { self = .number(n); return }
            if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
            if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    /// Parses JSON bytes directly (JSONSerialization + conversion; no Codable error cascade).
    public static func parse(_ data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        return JSONValue(foundation: obj)
    }

    /// Converts a JSONSerialization object graph. `NSNumber` booleans stay `.bool`.
    init(foundation obj: Any) {
        switch obj {
        case let s as String: self = .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let a as [Any]: self = .array(a.map(JSONValue.init(foundation:)))
        case let d as [String: Any]: self = .object(d.mapValues(JSONValue.init(foundation:)))
        default: self = .null
        }
    }

    /// Test hook: counts slow-path work while a counter is installed for the current task.
    public final class Instrumentation: Sendable {
        /// `JSONValue.init(from:)` calls (Codable path).
        public let codableInits = Atomic<Int>(0)
        /// Encode→decode round trips (`decode(_:)` / `init(encoding:)`).
        public let roundTrips = Atomic<Int>(0)
        public init() {}
        @TaskLocal public static var current: Instrumentation?
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9.0e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    // MARK: Accessors

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public subscript(index: Int) -> JSONValue? {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return nil
    }

    public var isNull: Bool { if case .null = self { return true }; return false }
    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var doubleValue: Double? { if case .number(let n) = self { return n }; return nil }
    public var intValue: Int? {
        if case .number(let n) = self, n.isFinite, n.rounded() == n { return Int(n) }
        return nil
    }
    public var arrayValue: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var objectValue: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    /// Treats `true` and any object as "supported" (LSP capability convention).
    public var isTruthyCapability: Bool {
        switch self {
        case .bool(let b): return b
        case .object: return true
        default: return false
        }
    }

    // MARK: Conversion

    /// Encode any `Encodable` into a `JSONValue`.
    public init<T: Encodable>(encoding value: T) throws {
        JSONValue.Instrumentation.current?.roundTrips.add(1, ordering: .relaxed)
        self = try JSONValue.parse(try JSONEncoder().encode(value))
    }

    /// Decode this value into a concrete type.
    public func decode<T: Decodable>(_ type: T.Type = T.self) throws -> T {
        JSONValue.Instrumentation.current?.roundTrips.add(1, ordering: .relaxed)
        let data = try JSONEncoder().encode(self)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
}
