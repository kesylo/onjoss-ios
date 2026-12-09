import Foundation
@testable import OnjossCore

let tokenMs: Int64 = 15 * 60_000
let ringMs: Int64 = 45_000

/** What a Device sent: the function, its arguments, the JWT. */
struct Sent {
	let fn: SdkFunction
	let args: [String: JSON]
	let token: String
}

extension Dictionary where Key == String, Value == JSON {
	func text(_ key: String) -> String { self[key]!.stringValue! }
}

/**
 * Onjoss in memory, for the client's tests: sign-in, Devices, Calls with per-Device views, signals, the Call link,
 * pushes and error reports, close to the Call engine's rules. Every request's arguments and every reply are checked
 * against the Protocol JSON's schemas (`schemaErrors`). `onRequest` replaces a function's answer for a test.
 */
@MainActor
final class FakeOnjoss: Transport {
	private let clock: Clock
	var sent: [Sent] = []
	var reports: [(report: ErrorReport, token: String)] = []
	var schemaErrors: [String] = []
	var exchanges: [String] = []
	/** Per function: answers instead of the engine; return nil to let the engine answer. */
	var onRequest: [SdkFunction: (Sent) async throws -> JSON?] = [:]
	var onExchange: ((String) async throws -> Void)?
	var onOpenLink: ((String) throws -> Void)?
	var deprecation: String?
	var suspended = false

	private var nextId = 0
	private func id(_ prefix: String) -> String {
		nextId += 1
		return "\(prefix)\(nextId)"
	}

	final class Device {
		let id: String
		let endUserId: String
		let credential: String
		var revoked = false
		var registered: [String: JSON]?

		init(id: String, endUserId: String, credential: String) {
			self.id = id
			self.endUserId = endUserId
			self.credential = credential
		}
	}

	private var devices: [String: Device] = [:]
	private var deviceOrder: [String] = []
	private var tokens: [String: (deviceId: String, expiresAt: Int64)] = [:]
	var pushes: [(deviceId: String, payload: PushPayload)] = []

	final class Call {
		let id: String
		let caller: String
		let callerDevice: String
		let callee: String
		var state = "ringing"
		var endReason: String?
		var calleeDevice: String?
		var negotiation = 0
		var signals: [(from: String, signal: JSON)] = []

		init(id: String, caller: String, callerDevice: String, callee: String) {
			self.id = id
			self.caller = caller
			self.callerDevice = callerDevice
			self.callee = callee
		}
	}

	var calls: [Call] = []

	/** A Connection test (C10) and each step a Device reported. */
	final class ConnectionTest {
		let deviceIds: [String]
		var status = "pending"
		var steps: [String] = []
		var answeredBy: String?

		init(deviceIds: [String]) { self.deviceIds = deviceIds }
	}

	var connectionTests: [String: ConnectionTest] = [:]
	/** What the answering Device gets for its Relay check. */
	var relayCheckIce: JSON = [
		"iceTransportPolicy": "relay",
		"iceServers": [["urls": ["turn:relay.test:3478"], "username": "u", "credential": "c"]],
		"expiresAt": 0,
	]
	var relayCheckRefused = false
	var ice: JSON = [
		"iceTransportPolicy": "all", "iceServers": [["urls": ["stun:s"]]], "expiresAt": .number(9e12),
	]

	private final class Link {
		let callId: String
		let deviceId: String
		let onUpdate: @MainActor (WatchReply) -> Void
		let onError: @MainActor (Error) -> Void
		var open = true

		init(
			callId: String, deviceId: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
			onError: @escaping @MainActor (Error) -> Void
		) {
			self.callId = callId
			self.deviceId = deviceId
			self.onUpdate = onUpdate
			self.onError = onError
		}
	}

	private var links: [Link] = []

	init(clock: Clock) { self.clock = clock }

	func device(_ id: String) -> Device { devices[id]! }
	func devicesOf(_ endUserId: String) -> [Device] {
		deviceOrder.compactMap { devices[$0] }.filter { $0.endUserId == endUserId }
	}
	func call(_ id: String) -> Call { calls.first { $0.id == id }! }
	var lastCall: Call { calls.last! }
	func sentOf(_ fn: SdkFunction) -> [Sent] { sent.filter { $0.fn == fn } }
	func revoke(_ deviceId: String) { device(deviceId).revoked = true }
	func expireTokens() { tokens = tokens.mapValues { ($0.deviceId, 0) } }

	/** Rings every Device of `endUserId` with a Connection test push; its ID. */
	@discardableResult
	func startConnectionTest(_ endUserId: String, ringsUntil: Int64? = nil) -> String {
		let id = "test-\(connectionTests.count + 1)"
		let targets = devicesOf(endUserId).filter { !$0.revoked }
		connectionTests[id] = ConnectionTest(deviceIds: targets.map(\.id))
		for target in targets {
			pushes.append(
				(
					target.id,
					PushPayload(
						callId: id, kind: "ring", callerName: "Onjoss connection test",
						ringsUntil: ringsUntil ?? clock.now() + ringMs, connectionTest: true)
				))
		}
		return id
	}

	private func test(_ args: [String: JSON], _ device: Device) throws -> ConnectionTest {
		guard let test = connectionTests[args.text("testId")], test.deviceIds.contains(device.id) else {
			throw OnjossError("not_found")
		}
		return test
	}

	private func testStep(_ args: [String: JSON], _ device: Device) throws -> JSON {
		let test = try test(args, device)
		let finished: JSON = ["proceed": false, "ended": "finished"]
		if test.status != "pending" { return finished }
		let step = args.text("step")
		let reachable = args["reachable"]?.boolValue
		test.steps.append(reachable.map { "\(step):\($0)" } ?? step)
		if step == "answered" {
			if let by = test.answeredBy, by != device.id { return ["proceed": false, "ended": "answered_elsewhere"] }
			test.answeredBy = device.id
			for other in test.deviceIds where other != device.id {
				pushes.append((other, PushPayload(callId: args.text("testId"), kind: "stop", connectionTest: true)))
			}
		}
		if step == "relay" {
			test.status = reachable == true ? "passed" : "failed"
			return finished
		}
		return ["proceed": true]
	}

	private func grant(_ deviceId: String, fresh: Bool) -> TokenGrant {
		let device = device(deviceId)
		let token = id("jwt-\(deviceId)-")
		let expiresAt = clock.now() + tokenMs
		tokens[token] = (deviceId, expiresAt)
		return TokenGrant(
			token: token, expiresAt: expiresAt, deviceId: deviceId, deviceCredential: fresh ? device.credential : nil,
			deprecation: deprecation)
	}

	/** Session tokens are `session:<endUserId>`. */
	func exchangeSession(_ sessionToken: String) async throws -> TokenGrant {
		exchanges.append("session")
		try await onExchange?("session")
		guard sessionToken.hasPrefix("session:") else { throw OnjossError("invalid_token") }
		let device = Device(id: id("d"), endUserId: String(sessionToken.dropFirst(8)), credential: id("cred"))
		devices[device.id] = device
		deviceOrder.append(device.id)
		return grant(device.id, fresh: true)
	}

	func exchangeDevice(_ device: DeviceCredential) async throws -> TokenGrant {
		exchanges.append("device")
		try await onExchange?("device")
		guard let known = devices[device.deviceId], !known.revoked, known.credential == device.credential else {
			throw OnjossError("device_revoked")
		}
		return grant(known.id, fresh: false)
	}

	private func deviceOf(_ token: String) throws -> Device {
		guard let (deviceId, expiresAt) = tokens[token] else { throw OnjossError("not_signed_in") }
		let device = device(deviceId)
		if device.revoked { throw OnjossError("device_revoked") }
		if expiresAt <= clock.now() { throw OnjossError("not_signed_in") }
		return device
	}

	func request(_ fn: SdkFunction, _ args: [String: JSON], token: String) async throws -> JSON {
		let call = Sent(fn: fn, args: args, token: token)
		sent.append(call)
		let schema = ProtocolJson.function(fn.key)
		schemaErrors += ProtocolJson.violations(schema["args"]!, .object(args)).map { "\(fn.key) args: \($0)" }
		let reply: JSON
		if let handler = onRequest[fn], let answer = try await handler(call) {
			reply = answer
		} else {
			reply = try engine(fn, args, try deviceOf(token))
		}
		schemaErrors += ProtocolJson.violations(schema["returns"]!, reply).map { "\(fn.key) returns: \($0)" }
		return reply
	}

	private func view(_ call: Call, _ deviceId: String) -> JSON {
		let device = device(deviceId)
		let caller = device.endUserId == call.caller
		var state = call.state
		var reason = call.endReason
		// A callee Device that did not answer sees an accepted Call as answered elsewhere.
		if !caller, let bound = call.calleeDevice, bound != deviceId, state != "ended" {
			state = "ended"
			reason = "answered_elsewhere"
		}
		let bound = caller || call.calleeDevice == deviceId
		return [
			"callId": .string(call.id),
			"role": caller ? "caller" : "callee",
			"state": .string(state),
			"endReason": reason.map(JSON.string) ?? .null,
			"peerEndUserId": .string(caller ? call.callee : call.caller),
			"ice": bound && call.state != "ringing" && state != "ended" ? ice : .null,
		]
	}

	func watchView(_ call: Call, _ deviceId: String) -> JSON {
		let signals = call.signals.filter { $0.from != deviceId && $0.signal["generation"]?.intValue == call.negotiation }
		var fields = view(call, deviceId).fields
		fields["negotiation"] = .number(Double(call.negotiation))
		fields["signals"] = .array(signals.map(\.signal))
		return .object(fields)
	}

	private func party(_ call: Call, _ device: Device) -> Bool {
		device.endUserId == call.caller || device.endUserId == call.callee
	}

	private func callOf(_ args: [String: JSON], _ device: Device) throws -> Call {
		guard let call = calls.first(where: { $0.id == args.text("callId") }) else { throw OnjossError("not_found") }
		if !party(call, device) { throw OnjossError("forbidden") }
		return call
	}

	private func live(_ call: Call) -> Bool { call.state != "ended" }

	func end(_ call: Call, _ reason: String) {
		if !live(call) { return }
		call.state = "ended"
		call.endReason = reason
		call.signals.removeAll()
		changed(call)
	}

	/** Pushes Call link updates to every open link on that Call. */
	func changed(_ call: Call) {
		for link in links where link.open && link.callId == call.id {
			link.onUpdate(try! watchView(call, link.deviceId).read())
		}
	}

	private func engine(_ fn: SdkFunction, _ args: [String: JSON], _ device: Device) throws -> JSON {
		switch fn {
		case .me:
			return ["endUserId": .string(device.endUserId), "deviceId": .string(device.id), "name": nil, "avatar": nil]
		case .signOut:
			device.revoked = true
			return .null
		case .register:
			device.registered = args
			return .null
		case .invite:
			return try invite(args, device)
		case .accept:
			let call = try callOf(args, device)
			if call.state == "ringing", device.endUserId == call.callee {
				call.state = "connecting"
				call.calleeDevice = device.id
				changed(call)
			}
			return view(call, device.id)
		case .decline:
			let call = try callOf(args, device)
			if call.state == "ringing" { end(call, "declined") }
			return view(call, device.id)
		case .cancel:
			let call = try callOf(args, device)
			if call.state == "ringing" { end(call, "cancelled") }
			return view(call, device.id)
		case .end:
			let call = try callOf(args, device)
			end(call, call.state == "ringing" ? "cancelled" : "remote_ended")
			return view(call, device.id)
		case .report:
			let call = try callOf(args, device)
			let connected = args["connected"]?.boolValue == true
			if call.state == "connecting" {
				if connected {
					call.state = "active"
					changed(call)
				} else {
					end(call, "connection_failed")
				}
			} else if call.state == "active", !connected {
				end(call, "connection_failed")
			}
			return view(call, device.id)
		case .heartbeat:
			let call = try callOf(args, device)
			return live(call) ? ["action": "continue"] : ["action": "end", "reason": call.endReason.map(JSON.string) ?? .null]
		case .signal:
			let call = try callOf(args, device)
			let generation = args["generation"]!.intValue!
			if generation < call.negotiation { throw OnjossError("stale_negotiation") }
			call.negotiation = max(call.negotiation, generation)
			var signal: [String: JSON] = [
				"id": .string(id("s")), "kind": args["kind"]!, "generation": .number(Double(generation)),
			]
			signal["sdp"] = args["sdp"]
			signal["candidates"] = args["candidates"]
			call.signals.append((device.id, .object(signal)))
			changed(call)
			return .null
		case .watch:
			return watchView(try callOf(args, device), device.id)
		case .current:
			return calls.last { live($0) && party($0, device) }.map { view($0, device.id) } ?? .null
		case .testStep:
			return try testStep(args, device)
		case .testStatus:
			let test = try test(args, device)
			let elsewhere = test.answeredBy != nil && test.answeredBy != device.id
			return ["ringing": .bool(test.status == "pending" && !elsewhere), "answeredElsewhere": .bool(elsewhere)]
		case .relayCheck:
			let test = connectionTests[args.text("testId")]
			if relayCheckRefused || test?.status != "pending" || test?.answeredBy != device.id {
				throw OnjossError("forbidden")
			}
			return relayCheckIce
		}
	}

	/** Grants are `grant:<callee>`. */
	private func invite(_ args: [String: JSON], _ device: Device) throws -> JSON {
		let grant = args.text("grant")
		let callee = grant.hasPrefix("grant:") ? String(grant.dropFirst(6)) : grant
		if suspended { throw OnjossError("company_suspended") }
		if callee == device.endUserId { throw OnjossError("self_call") }
		// Crossed invites meet in one Call.
		if let crossed = calls.first(where: {
			live($0) && $0.caller == callee && $0.callee == device.endUserId && $0.state == "ringing"
		}) {
			return view(crossed, device.id)
		}
		let call = Call(id: id("k"), caller: device.endUserId, callerDevice: device.id, callee: callee)
		calls.append(call)
		if calls.contains(where: { $0 !== call && live($0) && ($0.caller == callee || $0.callee == callee) }) {
			call.state = "ended"
			call.endReason = "busy"
		} else {
			for target in devicesOf(callee) where !target.revoked {
				pushes.append(
					(
						target.id,
						PushPayload(
							callId: call.id, kind: "ring", callerEndUserId: device.endUserId,
							callerName: "Name \(device.endUserId)", ringsUntil: clock.now() + ringMs)
					))
			}
		}
		return view(call, device.id)
	}

	func openCallLink(
		callId: String, token: String, onUpdate: @escaping @MainActor (WatchReply) -> Void,
		onError: @escaping @MainActor (Error) -> Void
	) throws -> CallLink {
		try onOpenLink?(callId)
		let device: Device
		do {
			device = try deviceOf(token)
		} catch {
			onError(error)
			return CallLink {}
		}
		guard let call = calls.first(where: { $0.id == callId }) else {
			onError(OnjossError("not_found"))
			return CallLink {}
		}
		let link = Link(callId: callId, deviceId: device.id, onUpdate: onUpdate, onError: onError)
		links.append(link)
		onUpdate(try! watchView(call, device.id).read())
		return CallLink { [weak self] in
			MainActor.assumeIsolated {
				link.open = false
				self?.links.removeAll { $0 === link }
			}
		}
	}

	/** Fails the open links of this Call (of one Device, if given) with `error`, as a dropped socket would. */
	func failLinks(_ callId: String, _ error: Error, deviceId: String? = nil) {
		for link in links where link.callId == callId && link.open && (deviceId == nil || link.deviceId == deviceId) {
			link.open = false
			link.onError(error)
		}
	}

	func reportError(_ report: ErrorReport, token: String) async throws {
		reports.append((report, token))
	}

	func openConnections() -> Int { links.count }
}
