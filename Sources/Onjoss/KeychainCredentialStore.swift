#if os(iOS)
import Foundation
#if canImport(OnjossCore)
import OnjossCore
#endif
import Security

/** A Keychain failure, with its `OSStatus`. */
struct KeychainFailure: Error, CustomStringConvertible {
	let status: OSStatus
	var description: String { "Keychain error \(status)" }
}

/**
 * The Device credential and its JWT in the Keychain (ADR 0012), one item per Environment, this phone only. Readable
 * after the first unlock, so a VoIP push to a locked phone still signs in and rings.
 */
@MainActor
final class KeychainCredentialStore: CredentialStore {
	private let account: String
	private static let service = "app.onjoss.device"

	init(environmentId: String) { account = environmentId }

	private var query: [String: Any] {
		[kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
		 kSecAttrAccount as String: account]
	}

	func load() async throws -> StoredDevice? {
		var search = query
		search[kSecReturnData as String] = true
		search[kSecMatchLimit as String] = kSecMatchLimitOne
		var item: CFTypeRef?
		let status = SecItemCopyMatching(search as CFDictionary, &item)
		if status == errSecItemNotFound { return nil }
		guard status == errSecSuccess, let data = item as? Data else { throw KeychainFailure(status: status) }
		// An item this version cannot read is no credential: the Device signs in afresh.
		return try? JSONDecoder().decode(StoredDevice.self, from: data)
	}

	func save(_ device: StoredDevice) async throws {
		let data = try JSONEncoder().encode(device)
		let update: [String: Any] = [
			kSecValueData as String: data,
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
		]
		var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
		if status == errSecItemNotFound {
			status = SecItemAdd(query.merging(update) { _, new in new } as CFDictionary, nil)
		}
		guard status == errSecSuccess else { throw KeychainFailure(status: status) }
	}

	func clear() async throws {
		let status = SecItemDelete(query as CFDictionary)
		guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status) }
	}
}
#endif
