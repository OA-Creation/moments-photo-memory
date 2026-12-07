import Foundation

/// A JSON value. The film files (script, character) are written by the
/// cloud run and may carry fields this app version does not know; keeping
/// them as values means an edit never drops them.
public enum FilmJSON: Equatable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([FilmJSON])
    case object([String: FilmJSON])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([FilmJSON].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: FilmJSON].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // Whole numbers stay whole ("2", not "2.0"), as the cloud run wrote them.
            if value.rounded() == value, abs(value) < 1e15 { try container.encode(Int64(value)) } else { try container.encode(value) }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var string: String? { if case .string(let value) = self { return value }; return nil }
    public var number: Double? { if case .number(let value) = self { return value }; return nil }
    public var int: Int? { number.flatMap { $0.rounded() == $0 ? Int($0) : nil } }
    public var array: [FilmJSON]? { if case .array(let value) = self { return value }; return nil }
    public var object: [String: FilmJSON]? { if case .object(let value) = self { return value }; return nil }
    public var isNull: Bool { self == .null }

    public subscript(key: String) -> FilmJSON? { object?[key] }

    public static func optional(_ value: String?) -> FilmJSON { value.map { .string($0) } ?? .null }
    public static func int(_ value: Int) -> FilmJSON { .number(Double(value)) }

    /// Sorted keys, no escaped slashes, Chinese kept as is.
    public func encoded(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> FilmJSON {
        try JSONDecoder().decode(FilmJSON.self, from: data)
    }
}
