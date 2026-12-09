#if os(iOS)
import AVFoundation
#if canImport(OnjossCore)
import OnjossCore
#endif
import WebRTC

/**
 * On an iPhone CallKit owns the audio session (ADR 0019): WebRTC plays and records only between CallKit's
 * `didActivate` and `didDeactivate`. On the Simulator, without CallKit, WebRTC runs the session itself.
 */
extension WebRtcPlatform: AudioSessionAware {
	/** Hands the audio session to CallKit: call once, before the first Call. */
	public static func audioFromCallKit() {
		let rtc = RTCAudioSession.sharedInstance()
		rtc.useManualAudio = true
		rtc.isAudioEnabled = false
	}

	public func audioSession(_ active: Bool) {
		let rtc = RTCAudioSession.sharedInstance()
		if active {
			rtc.audioSessionDidActivate(AVAudioSession.sharedInstance())
		} else {
			rtc.audioSessionDidDeactivate(AVAudioSession.sharedInstance())
		}
		rtc.isAudioEnabled = active
	}
}
#endif
