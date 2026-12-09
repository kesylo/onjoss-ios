@testable import OnjossCore

/** The Protocol code `body` failed with, the error's text for any other failure, nil when it succeeded. */
func codeOf(_ body: () async throws -> Void) async -> String? {
	do {
		try await body()
		return nil
	} catch {
		return error.onjossCode ?? "\(error)"
	}
}
