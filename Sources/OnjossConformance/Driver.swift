import Foundation
import OnjossConvex
import OnjossCore
import OnjossMedia

/** The driver contract this driver speaks (e2e/conformance/README.md). */
private let contract = 1

private func log(_ text: String) { OnjossConformance.log(text) }

/** One Device: an `OnjossEngine` as an iOS app holds it, over the real transport and the convex-swift Call link. */
@MainActor
private final class Device {
	let engine: OnjossEngine
	let transport: Silenceable
	let handlers: RunnerHandlers

	init(engine: OnjossEngine, transport: Silenceable, handlers: RunnerHandlers) {
		self.engine = engine
		self.transport = transport
		self.handlers = handlers
	}
}

/**
 * The Swift SDK's conformance driver (C26, ADR 0048): one `OnjossEngine` per Device, all on the main actor as in an
 * iOS app, pushes through the PushKit path (`voipPush`). Requests run concurrently; replies go out as they finish.
 */
@MainActor
private final class Driver {
	private var devices: [String: Device] = [:]
	private lazy var platform = WebRtcPlatform(audioDevice: SilentAudioDevice())
	private var running = 0
	private var closed = false

	func handle(_ line: String) {
		running += 1
		Task {
			let answer: JSON
			var id: JSON = .null
			do {
				let request = try JSON(parsing: line).fields
				id = request["id"] ?? .null
				var fields = try await run(request)
				fields["id"] = id
				fields["ok"] = true
				answer = .object(fields)
			} catch {
				log("request \(id) failed: \(String(reflecting: error))")
				answer = ["id": id, "ok": false, "message": .string("\(error)")]
			}
			print(answer.description)
			fflush(stdout)
			running -= 1
			exitIfDone()
		}
	}

	/** stdin closed: the runner is done once the last replies are out. */
	func close() {
		closed = true
		exitIfDone()
	}

	private func exitIfDone() {
		if closed, running == 0 { exit(0) }
	}

	private func text(_ request: [String: JSON], _ key: String) throws -> String {
		guard let value = request[key]?.stringValue else { throw DriverError("no \(key)") }
		return value
	}

	private func device(_ request: [String: JSON]) throws -> Device {
		let name = try text(request, "device")
		guard let device = devices[name] else { throw DriverError("no Device \(name)") }
		return device
	}

	private func run(_ request: [String: JSON]) async throws -> [String: JSON] {
		switch try text(request, "op") {
		case "hello":
			guard case .number(let asked)? = request["contract"], Int(asked) == contract else {
				throw DriverError("driver contract \(request["contract"] ?? .null) is not supported (\(contract) is)")
			}
			return ["sdk": .string("swift/\(OnjossSdk.version)"), "maxDevices": .null]
		case "open":
			return try await open(request)
		case "act":
			return try await act(try device(request), request)
		case "push":
			let data = (request["data"]?.fields ?? [:]).compactMapValues(\.stringValue)
			try device(request).engine.voipPush(data) {}
			return [:]
		case "silence":
			try device(request).transport.silenced = true
			return [:]
		case "close":
			let device = try device(request)
			devices[try text(request, "device")] = nil
			try await device.engine.end()
			return [:]
		case let op:
			throw DriverError("unknown op \(op)")
		}
	}

	private func open(_ request: [String: JSON]) async throws -> [String: JSON] {
		guard case .number(let heartbeatMs)? = request["heartbeatMs"] else { throw DriverError("no heartbeatMs") }
		let handlers = RunnerHandlers(sessionToken: try text(request, "sessionToken"))
		var silenceable: Silenceable!
		let engine = OnjossEngine(
			OnjossDeps(
				appVersion: "conformance", appIdentifier: "app.onjoss.conformance", language: "en",
				createTransport: { convexUrl, siteUrl in
					silenceable = Silenceable(
						HttpTransport(
							convexUrl: convexUrl, siteUrl: siteUrl, linkOpener: ConvexCallLink(convexUrl: convexUrl),
							sdk: { "swift/\(OnjossSdk.version)" }))
					return silenceable
				},
				platform: StderrPlatform(platform), credentialStore: { _ in MemoryStore() }, callKit: HeadlessCallKit(),
				permissions: Granted(), voipToken: { nil }, timings: CallTimings(heartbeatMs: Int64(heartbeatMs)),
				sdk: { "swift/\(OnjossSdk.version)" }))
		try engine.configure(
			OnjossConfig(
				environmentId: "conformance", apiUrl: try text(request, "convexUrl"), siteUrl: try text(request, "siteUrl")))
		engine.setHandlers(handlers)
		try await engine.start()
		guard engine.state.signedIn, let deviceId = engine.state.deviceId else { throw DriverError("sign-in failed") }
		devices[try text(request, "device")] = Device(engine: engine, transport: silenceable, handlers: handlers)
		return ["deviceId": .string(deviceId)]
	}

	private func act(_ device: Device, _ request: [String: JSON]) async throws -> [String: JSON] {
		let engine = device.engine
		var code: String?
		do {
			switch try text(request, "action") {
			case "invite":
				device.handlers.grant = try text(request, "grant")
				try await engine.call(try text(request, "callee"))
			case "accept": try await engine.accept()
			case "decline": try await engine.decline()
			case "cancel", "end": try await engine.end()
			case "signIn", "refresh": try await engine.start()
			case "signOut": try await engine.signOut()
			// The SDK beats and reports on its own; `observe` only reads.
			default: break
			}
		} catch let refused as OnjossError {
			code = refused.code
		}
		let call: JSON =
			engine.state.call.map {
				[
					"callId": .string($0.callId), "state": .string($0.state.rawValue),
					"endReason": $0.endReason.map { .string($0.rawValue) } ?? .null,
				]
			} ?? .null
		return ["error": code.map(JSON.string) ?? .null, "call": call]
	}
}

/** The platform with the SDK's warnings and errors on stderr, where the runner shows them. */
@MainActor
private final class StderrPlatform: Platform {
	private let inner: Platform

	init(_ inner: Platform) { self.inner = inner }

	func createPeerConnection(_ ice: IceConfiguration, audio: Bool) throws -> PeerConnection {
		try inner.createPeerConnection(ice, audio: audio)
	}

	func log(_ level: LogLevel, _ message: String) { OnjossConformance.log("[\(level.rawValue)] \(message)") }
}

@main
enum OnjossConformance {
	@MainActor
	static func main() {
		// Replies are JSON lines on stdout: never buffered.
		setvbuf(stdout, nil, _IOLBF, 0)
		let driver = Driver()
		Thread.detachNewThread {
			while let line = readLine() {
				guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
				DispatchQueue.main.async { MainActor.assumeIsolated { driver.handle(line) } }
			}
			DispatchQueue.main.async { MainActor.assumeIsolated { driver.close() } }
		}
		// The main thread runs the main queue (dispatchMain would hand it to another thread).
		RunLoop.main.run()
	}

	fileprivate static func log(_ text: String) { FileHandle.standardError.write(Data("\(text)\n".utf8)) }
}
