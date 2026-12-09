@testable import OnjossCore

/**
 * Media in memory: peer connections that find each other through their SDP (`offer:<id>`), connect once each side
 * has the other's description and a candidate, and carry control messages between them. Tests drop, fail and sample
 * them by hand.
 */
@MainActor
final class FakeMedia {
	var peers: [FakePeer] = []
	var logs: [(level: LogLevel, message: String)] = []
	/** Candidates each new peer gathers. */
	var candidates = ["host"]
	/** Whether new peers connect by themselves once negotiated. */
	var autoConnect = true
	var sample = MediaSample(path: .direct, rttMs: 20)
	var failOffer: Error?
	/** A Relay check finds relay candidates. */
	var relayReachable = true
	/** Gathering never ends: the Relay check times out. */
	var gatheringStalls = false
	/** Candidate lines without a type, as broken WebRTC stacks send. */
	var malformedCandidates = false

	@MainActor
	final class FakePlatform: Platform {
		unowned let media: FakeMedia
		let name: String
		var fails: Error?

		init(media: FakeMedia, name: String) {
			self.media = media
			self.name = name
		}

		func createPeerConnection(_ ice: IceConfiguration, audio: Bool) throws -> PeerConnection {
			if let fails { throw fails }
			let peer = FakePeer(media: media, id: "\(name)\(media.peers.count)", ice: ice, audio: audio)
			media.peers.append(peer)
			return peer
		}

		func log(_ level: LogLevel, _ message: String) { media.logs.append((level, message)) }
	}

	func platform(_ name: String) -> FakePlatform { FakePlatform(media: self, name: name) }

	func peer(_ id: String) -> FakePeer { peers.first { $0.id == id }! }
}

@MainActor
final class FakePeer: PeerConnection {
	private unowned let media: FakeMedia
	let id: String
	let ice: IceConfiguration
	let audio: Bool
	private var candidateListeners: [@MainActor (String?) -> Void] = []
	private var stateListeners: [@MainActor (ConnectionState) -> Void] = []
	private var controlListeners: [@MainActor (ControlMessage) -> Void] = []
	var remote: FakePeer?
	var hasRemote = false
	var added: [String] = []
	var sentControl: [ControlMessage] = []
	var muted: Bool?
	var closed = false
	var connected = false
	var sampleError: Error?

	init(media: FakeMedia, id: String, ice: IceConfiguration, audio: Bool) {
		self.media = media
		self.id = id
		self.ice = ice
		self.audio = audio
	}

	private func lines() -> [String] {
		if media.malformedCandidates { return ["candidate:fake \(id)"] }
		if ice.iceTransportPolicy != "relay" { return media.candidates.map { "candidate:1 1 udp 1 10.0.0.1 9 typ \($0)" } }
		if ice.iceServers.isEmpty || !media.relayReachable { return [] }
		return ["candidate:fake \(id) udp typ relay", "candidate:fake \(id) tcp typ relay"]
	}

	private func gather() {
		if media.gatheringStalls { return }
		for line in lines() {
			let candidate = "{\"candidate\":\"\(line)\",\"sdpMid\":\"0\",\"from\":\"\(id)\"}"
			for listener in candidateListeners { listener(candidate) }
		}
		for listener in candidateListeners { listener(nil) }
	}

	func createOffer() async throws -> String {
		if let error = media.failOffer { throw error }
		gather()
		return "offer:\(id)"
	}

	func acceptOffer(_ sdp: String) async throws -> String {
		remote = media.peer(String(sdp.dropFirst("offer:".count)))
		hasRemote = true
		gather()
		maybeConnect()
		return "answer:\(id)"
	}

	func acceptAnswer(_ sdp: String) async throws {
		remote = media.peer(String(sdp.dropFirst("answer:".count)))
		hasRemote = true
		maybeConnect()
	}

	func addCandidate(_ candidate: String) async throws {
		added.append(candidate)
		maybeConnect()
	}

	private func maybeConnect() {
		guard let other = remote, media.autoConnect, !connected, !closed, !other.closed else { return }
		if hasRemote, !added.isEmpty, other.hasRemote, !other.added.isEmpty {
			state(.connected)
			other.state(.connected)
		}
	}

	func state(_ state: ConnectionState) {
		connected = state == .connected
		for listener in stateListeners { listener(state) }
	}

	/** Each side drops, as a network change does. */
	func drop() {
		state(.disconnected)
		remote?.state(.disconnected)
	}

	func onCandidate(_ listener: @escaping @MainActor (String?) -> Void) { candidateListeners.append(listener) }

	/** Emits a candidate as the platform would. */
	func emitCandidate(_ candidate: String?) {
		for listener in candidateListeners { listener(candidate) }
	}

	func onStateChange(_ listener: @escaping @MainActor (ConnectionState) -> Void) { stateListeners.append(listener) }

	func sendControl(_ message: ControlMessage) {
		sentControl.append(message)
		if connected, let other = remote, !other.closed {
			for listener in other.controlListeners { listener(message) }
		}
	}

	func onControl(_ listener: @escaping @MainActor (ControlMessage) -> Void) { controlListeners.append(listener) }

	func sample() async throws -> MediaSample {
		if let sampleError { throw sampleError }
		return media.sample
	}

	func setMuted(_ muted: Bool) { self.muted = muted }

	func close() {
		closed = true
		connected = false
	}
}
