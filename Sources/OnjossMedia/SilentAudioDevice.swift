import Foundation
import WebRTC

/**
 * An audio device with no microphone and no speaker: WebRTC negotiates audio and the data channel without touching
 * the Mac's audio hardware (the conformance driver, as webrtc-java's headless module does for the Kotlin driver).
 */
public final class SilentAudioDevice: NSObject, RTCAudioDevice {
	public let deviceInputSampleRate = 48_000.0
	public let inputIOBufferDuration = 0.01
	public let inputNumberOfChannels = 1
	public let inputLatency = 0.0
	public let deviceOutputSampleRate = 48_000.0
	public let outputIOBufferDuration = 0.01
	public let outputNumberOfChannels = 1
	public let outputLatency = 0.0
	public private(set) var isInitialized = false
	public private(set) var isPlayoutInitialized = false
	public private(set) var isPlaying = false
	public private(set) var isRecordingInitialized = false
	public private(set) var isRecording = false

	public func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
		isInitialized = true
		return true
	}

	public func terminateDevice() -> Bool {
		isInitialized = false
		return true
	}

	public func initializePlayout() -> Bool {
		isPlayoutInitialized = true
		return true
	}

	public func startPlayout() -> Bool {
		isPlaying = true
		return true
	}

	public func stopPlayout() -> Bool {
		isPlaying = false
		return true
	}

	public func initializeRecording() -> Bool {
		isRecordingInitialized = true
		return true
	}

	public func startRecording() -> Bool {
		isRecording = true
		return true
	}

	public func stopRecording() -> Bool {
		isRecording = false
		return true
	}
}
