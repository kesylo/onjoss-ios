#if os(iOS)
import os

/** The SDK's lines in the unified log (Console, `log stream --predicate 'subsystem == "app.onjoss"'`). */
enum Log {
	private static let logger = Logger(subsystem: "app.onjoss", category: "Onjoss")

	static func warn(_ message: String) { logger.warning("\(message, privacy: .public)") }

	static func error(_ message: String) { logger.error("\(message, privacy: .public)") }
}
#endif
