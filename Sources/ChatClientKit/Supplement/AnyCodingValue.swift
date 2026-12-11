import Foundation

public enum AnyCodingValue: Sendable, Codable, Equatable, Hashable {
    case null(NSNull), bool(Bool), int(Int), double(Double), string(String)
    case array([AnyCodingValue]), object([String: AnyCodingValue])

    private struct StringCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? {
            nil
        }

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue _: Int) {
            nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case let .object(object) = self {
            // Encode with sorted keys so the resulting JSON is deterministic regardless of
            // JSONEncoder.outputFormatting, preserving prompt/tool prefix caching.
            var container = encoder.container(keyedBy: StringCodingKey.self)
            for key in object.keys.sorted() {
                try container.encode(object[key]!, forKey: StringCodingKey(stringValue: key))
            }
            return
        }
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(v): try container.encode(v)
        case let .int(v): try container.encode(v)
        case let .double(v): try container.encode(v)
        case let .string(v): try container.encode(v)
        case let .array(v): try container.encode(v)
        case .object: break
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null(NSNull())
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int.self) {
            self = .int(v)
        } else if let v = try? container.decode(Double.self) {
            self = .double(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([AnyCodingValue].self) {
            self = .array(v)
        } else if let v = try? container.decode([String: AnyCodingValue].self) {
            self = .object(v)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unexpected JSON value")
        }
    }
}

private extension AnyCodingValue {
    var untypedValue: Any {
        switch self {
        case .null: NSNull()
        case let .bool(v): v
        case let .int(v): v
        case let .double(v): v
        case let .string(v): v
        case let .array(v): v.map(\.untypedValue)
        case let .object(v): v.untypedDictionary
        }
    }
}

public extension [String: AnyCodingValue] {
    var untypedDictionary: [String: Any] {
        mapValues(\.untypedValue)
    }
}

extension AnyCodingValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral _: ()) {
        self = .null(NSNull())
    }

    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }

    public init(integerLiteral value: Int) {
        self = .int(value)
    }

    public init(floatLiteral value: Double) {
        self = .double(value)
    }

    public init(stringLiteral value: String) {
        self = .string(value)
    }

    public init(arrayLiteral elements: AnyCodingValue...) {
        self = .array(elements)
    }

    public init(dictionaryLiteral elements: (String, AnyCodingValue)...) {
        self = .object(.init(uniqueKeysWithValues: elements))
    }
}
