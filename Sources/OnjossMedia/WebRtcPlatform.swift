import Foundation
#if canImport(OnjossCore)
import OnjossCore
#endif
import WebRTC
import os

/**
 * Media for the iOS SDK and the conformance driver (ADR 0048): webrtc-sdk with the `control` data channel and the
 * candidate JSON every Onjoss SDK uses. `audioDevice`: nil for the phone's microphone and speaker; the conformance
 * driver passes `SilentAudioDevice`.
 */
@MainActor
public final class WebRtcPlatform: Platform {
	private let audioDevice: RTCAudioDevice?
	private let logger = Logger(subsystem: "app.onjoss", category: "Onjoss")
	/** Builds the factory on first use: WebRTC loads only once a Call needs it. */
	private lazy var factory: RTCPeerConnectionFactory = {
		RTCInitializeSSL()
		return RTCPeerConnectionFactory(
			encoderFactory: RTCDefaultVideoEncoderFactory(), decoderFactory: RTCDefaultVideoDecoderFactory(),
			audioDevice: audioDevice)
	}()

	public init(audioDevice: RTCAudioDevice? = nil) { self.audioDevice = audioDevice }

	public func createPeerConnection(_ ice: IceConfiguration, audio: Bool) throws -> PeerConnection {
		try WebRtcPeer(factory: factory, ice: ice, audio: audio)
	}

	public func log(_ level: LogLevel, _ message: String) {
		switch level {
		case .warn: logger.warning("\(message, privacy: .public)")
		case .error: logger.error("\(message, privacy: .public)")
		}
	}
}

/** WebRTC refused the configuration or a description. */
public struct WebRtcFailure: Error, CustomStringConvertible {
	public let description: String
}

private func candidateJson(_ candidate: RTCIceCandidate) -> String {
	var fields: [String: JSON] = [
		"candidate": .string(candidate.sdp), "sdpMLineIndex": .number(Double(candidate.sdpMLineIndex)),
	]
	fields["sdpMid"] = candidate.sdpMid.map(JSON.string)
	return JSON.object(fields).description
}

private func connectionState(_ state: RTCPeerConnectionState) -> ConnectionState {
	switch state {
	case .connected: .connected
	case .disconnected: .disconnected
	case .failed: .failed
	case .closed: .closed
	default: .connecting
	}
}

private func statValue(_ value: NSObject) -> StatValue? {
	if let number = value as? NSNumber {
		// A BOOL comes as an NSNumber too.
		return CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
	}
	if let text = value as? String { return .string(text) }
	return nil
}

@MainActor
final class WebRtcPeer: NSObject, PeerConnection {
	private var candidates: [@MainActor (String?) -> Void] = []
	private var states: [@MainActor (ConnectionState) -> Void] = []
	private var controls: [@MainActor (ControlMessage) -> Void] = []
	private var pending: [ControlMessage] = []
	private var gathered = false
	private var pc: RTCPeerConnection!
	private var channel: RTCDataChannel!
	private var track: RTCAudioTrack?
	private let events = Events()

	init(factory: RTCPeerConnectionFactory, ice: IceConfiguration, audio: Bool) throws {
		super.init()
		let config = RTCConfiguration()
		config.iceServers = ice.iceServers.map {
			RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
		}
		config.iceTransportPolicy = ice.iceTransportPolicy == "relay" ? .relay : .all
		config.sdpSemantics = .unifiedPlan
		config.continualGatheringPolicy = .gatherOnce
		events.peer = self
		let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
		guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: events) else {
			throw WebRtcFailure(description: "WebRTC refused the configuration")
		}
		self.pc = pc
		let options = RTCDataChannelConfiguration()
		options.isNegotiated = true
		options.channelId = 0
		guard let channel = pc.dataChannel(forLabel: "control", configuration: options) else {
			throw WebRtcFailure(description: "WebRTC refused the control channel")
		}
		self.channel = channel
		channel.delegate = events
		if audio {
			let track = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "audio")
			pc.add(track, streamIds: ["onjoss"])
			self.track = track
		} else {
			// A Connection test's Relay check: the data channel only, no microphone (C10).
			let receiveOnly = RTCRtpTransceiverInit()
			receiveOnly.direction = .recvOnly
			pc.addTransceiver(of: .audio, init: receiveOnly)
		}
	}

	/** A candidate as JSON (made on WebRTC's thread), or nil once gathering completes. */
	fileprivate func candidate(_ json: String?) {
		if let json { return candidates.forEach { $0(json) } }
		guard !gathered else { return }
		gathered = true
		candidates.forEach { $0(nil) }
	}

	fileprivate func state(_ state: RTCPeerConnectionState) {
		let mapped = connectionState(state)
		states.forEach { $0(mapped) }
	}

	fileprivate func channelState(_ state: RTCDataChannelState) {
		guard state == .open else { return }
		let waiting = pending
		pending = []
		waiting.forEach(send)
	}

	fileprivate func message(_ text: String) {
		guard let message = ControlMessage(rawValue: text) else { return }
		controls.forEach { $0(message) }
	}

	private func send(_ message: ControlMessage) {
		channel.sendData(RTCDataBuffer(data: Data(message.rawValue.utf8), isBinary: false))
	}

	private static let noConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

	private func setLocal(_ type: RTCSdpType, _ sdp: String) async throws {
		try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
			pc.setLocalDescription(RTCSessionDescription(type: type, sdp: sdp)) { error in
				error.map { done.resume(throwing: $0) } ?? done.resume()
			}
		}
	}

	private func setRemote(_ type: RTCSdpType, _ sdp: String) async throws {
		try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
			pc.setRemoteDescription(RTCSessionDescription(type: type, sdp: sdp)) { error in
				error.map { done.resume(throwing: $0) } ?? done.resume()
			}
		}
	}

	/** The SDP of a new offer or answer: a string crosses WebRTC's thread, its description object does not. */
	private func describe(offer: Bool) async throws -> String {
		try await withCheckedThrowingContinuation { (done: CheckedContinuation<String, Error>) in
			let handler: @Sendable (RTCSessionDescription?, Error?) -> Void = { description, error in
				if let description { return done.resume(returning: description.sdp) }
				done.resume(throwing: error ?? WebRtcFailure(description: "WebRTC made no description"))
			}
			if offer {
				pc.offer(for: Self.noConstraints, completionHandler: handler)
			} else {
				pc.answer(for: Self.noConstraints, completionHandler: handler)
			}
		}
	}

	func createOffer() async throws -> String {
		let offer = try await describe(offer: true)
		try await setLocal(.offer, offer)
		return offer
	}

	func acceptOffer(_ sdp: String) async throws -> String {
		try await setRemote(.offer, sdp)
		let answer = try await describe(offer: false)
		try await setLocal(.answer, answer)
		return answer
	}

	func acceptAnswer(_ sdp: String) async throws { try await setRemote(.answer, sdp) }

	func addCandidate(_ candidate: String) async throws {
		let json = try JSON(parsing: candidate)
		guard let line = json["candidate"]?.stringValue else { throw WebRtcFailure(description: "no candidate line") }
		var index: Int32 = 0
		if case .number(let value)? = json["sdpMLineIndex"] { index = Int32(value) }
		let ice = RTCIceCandidate(sdp: line, sdpMLineIndex: index, sdpMid: json["sdpMid"]?.stringValue ?? "0")
		try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
			pc.add(ice) { error in error.map { done.resume(throwing: $0) } ?? done.resume() }
		}
	}

	func onCandidate(_ listener: @escaping @MainActor (String?) -> Void) { candidates.append(listener) }

	func onStateChange(_ listener: @escaping @MainActor (ConnectionState) -> Void) { states.append(listener) }

	func sendControl(_ message: ControlMessage) {
		if channel.readyState == .open { send(message) } else { pending.append(message) }
	}

	func onControl(_ listener: @escaping @MainActor (ControlMessage) -> Void) { controls.append(listener) }

	func sample() async throws -> MediaSample {
		let stats = await withCheckedContinuation { (done: CheckedContinuation<[Stat], Never>) in
			pc.statistics { report in
				done.resume(
					returning: report.statistics.values.map { stat in
						Stat(type: stat.type, id: stat.id, values: stat.values.compactMapValues(statValue))
					})
			}
		}
		return sampleFromStats(stats)
	}

	func setMuted(_ muted: Bool) { track?.isEnabled = !muted }

	func close() {
		events.peer = nil
		pc.close()
	}
}

/** WebRTC's delegate callbacks, on its own threads, handed to the peer on the main actor in order. */
private final class Events: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate, @unchecked Sendable {
	weak var peer: WebRtcPeer?

	func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
		let json = candidateJson(candidate)
		onMain { [weak self] in self?.peer?.candidate(json) }
	}

	func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
		guard newState == .complete else { return }
		onMain { [weak self] in self?.peer?.candidate(nil) }
	}

	func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
		onMain { [weak self] in self?.peer?.state(newState) }
	}

	func dataChannelDidChangeState(_ channel: RTCDataChannel) {
		let state = channel.readyState
		onMain { [weak self] in self?.peer?.channelState(state) }
	}

	func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
		let text = String(decoding: buffer.data, as: UTF8.self)
		onMain { [weak self] in self?.peer?.message(text) }
	}

	func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
	func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
	func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
	func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
	func peerConnection(_ pc: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
	func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
	func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
