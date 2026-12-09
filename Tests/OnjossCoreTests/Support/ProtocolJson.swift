import Foundation
@testable import OnjossCore

/** The checked-in Protocol JSON export (packages/protocol/json, C26): what the Swift SDK is written against. */
enum ProtocolJson {
	static let dir = URL(fileURLWithPath: #filePath)
		.deletingLastPathComponent().appendingPathComponent("../../../../protocol/json").standardized
	static let protocolJson: JSON = load("protocol.json")
	static let scenarios: JSON = load("scenarios.json")

	private static func load(_ name: String) -> JSON {
		try! JSONDecoder().decode(JSON.self, from: Data(contentsOf: dir.appendingPathComponent(name)))
	}

	static func function(_ name: String) -> JSON { protocolJson["functions"]![name]! }

	/**
	 * Schema errors of `value` against `schema` (a node of protocol.json); empty when it conforms. The JSON Schema the
	 * export uses: type, enum, const, properties, required, items, anyOf, oneOf, pattern, minimum.
	 */
	static func violations(_ schema: JSON, _ value: JSON, at path: String = "$") -> [String] {
		guard case .object(let rule) = schema else { return [] }
		var errors: [String] = []
		if case .array(let options)? = rule["anyOf"] ?? rule["oneOf"] {
			let matching = options.filter { violations($0, value, at: path).isEmpty }.count
			if matching == 0 || (rule["oneOf"] != nil && matching > 1) { errors.append("\(path): no option matches") }
		}
		if case .array(let allowed)? = rule["enum"], !allowed.contains(value) {
			errors.append("\(path): \(value) not in enum")
		}
		if let constant = rule["const"], constant != value { errors.append("\(path): not \(constant)") }
		if case .string(let type)? = rule["type"], !matches(type, value) { errors.append("\(path): not \(type)") }
		if case .string(let pattern)? = rule["pattern"], case .string(let text) = value,
			text.range(of: pattern, options: .regularExpression) == nil
		{
			errors.append("\(path): does not match \(pattern)")
		}
		if case .object(let fields) = value {
			if case .array(let required)? = rule["required"] {
				for case .string(let key) in required where fields[key] == nil { errors.append("\(path).\(key): required") }
			}
			if case .object(let properties)? = rule["properties"] {
				for (key, field) in fields {
					if let property = properties[key] {
						errors += violations(property, field, at: "\(path).\(key)")
					} else if rule["additionalProperties"] == .bool(false) {
						errors.append("\(path).\(key): not allowed")
					}
				}
			}
		}
		if case .array(let items) = value, let item = rule["items"] {
			for (index, element) in items.enumerated() { errors += violations(item, element, at: "\(path)[\(index)]") }
		}
		return errors
	}

	private static func matches(_ type: String, _ value: JSON) -> Bool {
		switch (type, value) {
		case ("null", .null), ("boolean", .bool), ("number", .number), ("string", .string), ("array", .array),
			("object", .object):
			return true
		case ("integer", .number(let number)): return number == number.rounded()
		default: return false
		}
	}
}
