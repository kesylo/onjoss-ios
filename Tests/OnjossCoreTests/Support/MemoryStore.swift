@testable import OnjossCore

/** The Keychain in memory; `failSave` and the hooks reproduce a locked phone or a failing store. */
@MainActor
final class MemoryStore: CredentialStore {
	var device: StoredDevice?
	var loads = 0
	var saves = 0
	var failSave: Error?
	var failLoad: Error?
	var failClear: Error?
	var beforeLoad: (() async -> Void)?
	var beforeClear: (() async -> Void)?

	init(_ device: StoredDevice? = nil) { self.device = device }

	func load() async throws -> StoredDevice? {
		loads += 1
		await beforeLoad?()
		if let failLoad { throw failLoad }
		return device
	}

	func save(_ device: StoredDevice) async throws {
		saves += 1
		if let failSave { throw failSave }
		self.device = device
	}

	func clear() async throws {
		await beforeClear?()
		if let failClear { throw failClear }
		device = nil
	}
}

/** An error whose text reads like the TypeScript suites' (`Error: boom`). */
struct Boom: Error, CustomStringConvertible {
	let message: String

	init(_ message: String = "boom") { self.message = message }

	var description: String { "Error: \(message)" }
}
