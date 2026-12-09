import Foundation

/** A JSON value: a Convex function's arguments and results, and the Call link's values (ADR 0008). */
public enum JSON: Equatable, Sendable, Codable, CustomStringConvertible {
	case null
	case bool(Bool)
	case number(Double)
	case string(String)
	case array([JSON])
	case object([String: JSON])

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
		} else if let value = try? container.decode([JSON].self) {
			self = .array(value)
		} else {
			self = .object(try container.decode([String: JSON].self))
		}
	}

	public func encode(to encoder: Encoder) throws {
		var container = encoder.singleValueContainer()
		switch self {
		case .null: try container.encodeNil()
		case .bool(let value): try container.encode(value)
		case .number(let value): try container.encode(value)
		case .string(let value): try container.encode(value)
		case .array(let value): try container.encode(value)
		case .object(let value): try container.encode(value)
		}
	}

	/** Compact JSON with sorted keys. */
	public var description: String { String(decoding: try! JSON.encoder.encode(self), as: UTF8.self) }

	public subscript(key: String) -> JSON? {
		if case .object(let fields) = self { return fields[key] }
		return nil
	}

	public var stringValue: String? {
		if case .string(let value) = self { return value }
		return nil
	}

	public var isNull: Bool { self == .null }

	/** A whole number's value. */
	public var intValue: Int? {
		if case .number(let value) = self, value == value.rounded(), abs(value) < 9e15 { return Int(value) }
		return nil
	}

	public var boolValue: Bool? {
		if case .bool(let value) = self { return value }
		return nil
	}

	/** An object's fields; empty for any other value. */
	public var fields: [String: JSON] {
		if case .object(let value) = self { return value }
		return [:]
	}

	static let encoder: JSONEncoder = {
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
		return encoder
	}()

	/** Any Protocol value as JSON (a `CallMetrics`, a report). */
	public init(encoding value: some Encodable) throws {
		self = try JSONDecoder().decode(JSON.self, from: JSON.encoder.encode(value))
	}

	public init(parsing text: String) throws {
		self = try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
	}

	/** This value read as `T`: fields the SDK does not know are left alone (additive changes, ADR 0006). */
	public func read<T: Decodable>(_ type: T.Type = T.self) throws -> T {
		try JSONDecoder().decode(T.self, from: JSON.encoder.encode(self))
	}
}

/** Arguments of a Convex function. Nils are left out: the Protocol has optional fields, not null ones. */
func args(_ fields: [String: JSON?]) -> [String: JSON] { fields.compactMapValues { $0 } }

extension JSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
	ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
	public init(stringLiteral value: String) { self = .string(value) }
	public init(booleanLiteral value: Bool) { self = .bool(value) }
	public init(integerLiteral value: Int) { self = .number(Double(value)) }
	public init(floatLiteral value: Double) { self = .number(value) }
	public init(arrayLiteral elements: JSON...) { self = .array(elements) }
	public init(dictionaryLiteral elements: (String, JSON)...) {
		self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
	}
	public init(nilLiteral: ()) { self = .null }
}

extension Optional where Wrapped == String {
	/** A string argument, left out when nil. */
	var json: JSON? { map(JSON.string) }
}
