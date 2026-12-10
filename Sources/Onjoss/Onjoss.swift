#if canImport(OnjossCore)
@_exported import OnjossCore
#endif

#if os(iOS)
import AVFoundation
import Combine
#if canImport(OnjossMedia)
import OnjossMedia
#endif
import UIKit
#if canImport(OnjossConvex)
import OnjossConvex
#endif

/** The microphone, asked the first time a Call needs it. */
@MainActor
private final class PhonePermissions: Permissions {
	func microphone() async -> Bool {
		await withCheckedContinuation { done in
			AVAudioSession.sharedInstance().requestRecordPermission { granted in done.resume(returning: granted) }
		}
	}
}

/** The app's Onjoss state for SwiftUI: signed in or not, this Device, the current Call or the last one. */
@MainActor
public final class OnjossState: ObservableObject {
	@Published public fileprivate(set) var snapshot = OnjossSnapshot()

	public var call: OnjossCall? { snapshot.call }

	/** The Call ringing this phone, while it rings. */
	public var incomingCall: OnjossCall? {
		guard let call, call.role == .callee, call.state == .ringing else { return nil }
		return call
	}
}

/**
 * The app's one Onjoss (ADR 0048), with the same names as `@onjoss/expo`: `Onjoss.configure(_:)` in
 * `application(_:didFinishLaunchingWithOptions:)`, then commands. Commands run on the main actor; refusals throw
 * `OnjossError` with a Protocol code. Idle, it holds no connection (ADR 0008).
 */
@MainActor
public enum Onjoss {
	private static var engine: OnjossEngine?
	private static var pushes: VoipPushes?

	/** Read by SwiftUI: `@ObservedObject var onjoss = Onjoss.state`. */
	public static let state = OnjossState()

	/** Where the current Call shows: the call screen or the minimized bar (`CallScreen`, `MinimizedCallBar`). */
	public static let presentation = Presentation()

	/** The phone's language (BCP 47): the SDK's strings are French for French, else English. */
	nonisolated public static var language: String { Locale.preferredLanguages.first ?? "en" }

	/** The SDK named in `Onjoss-Sdk` and the Device registration: this one, or the SDK that wraps it. */
	private static var sdk = (name: "ios", version: OnjossSdk.version)

	/**
	 * For an SDK built on this one (Flutter): requests name it, `Onjoss-Sdk: <name>/<version>`. It applies from the next
	 * request, even after `configure`, so a version updated since the last launch is named at once.
	 */
	public static func wrappedBy(_ name: String, version: String) { sdk = (name, version) }

	private static func configured() throws -> OnjossEngine {
		guard let engine else { throw OnjossError("not_configured") }
		return engine
	}

	/**
	 * Call once, at launch, with the same `environmentId` on every start: PushKit registers here, so a VoIP push to
	 * a killed app rings. `callKitIcon`: a template image (PNG data) CallKit shows on its call screen.
	 */
	public static func configure(_ config: OnjossConfig, callKitIcon: Data? = nil) throws {
		if let engine { return try engine.configure(config) }
		let media = WebRtcPlatform()
		#if targetEnvironment(simulator)
		let callKit: CallKit = NoCallKit()
		#else
		WebRtcPlatform.audioFromCallKit()
		let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Onjoss"
		let callKit: CallKit = CallKitProvider(appName: appName, iconTemplate: callKitIcon)
		#endif
		var voip: VoipPushes?
		let created = OnjossEngine(
			OnjossDeps(
				appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
				appIdentifier: Bundle.main.bundleIdentifier ?? "", language: language,
				createTransport: transport, platform: media,
				credentialStore: { KeychainCredentialStore(environmentId: $0) }, callKit: callKit,
				permissions: PhonePermissions(), voipToken: { voip?.token }, sdk: { "\(sdk.name)/\(sdk.version)" }))
		try created.configure(config)
		_ = created.observe { state.snapshot = $0 }
		state.snapshot = created.state
		engine = created
		voip = VoipPushes(engine: created)
		pushes = voip
		voip?.start()
	}

	/** The Call link: a convex-swift subscription, or `calls.watch` read over HTTP where convex-swift is absent. */
	private static func transport(_ convexUrl: String, _ siteUrl: String) -> Transport {
		#if canImport(OnjossConvex)
		return HttpTransport(
			convexUrl: convexUrl, siteUrl: siteUrl, linkOpener: ConvexCallLink(convexUrl: convexUrl),
			sdk: { "\(sdk.name)/\(sdk.version)" })
		#else
		var transport: Transport?
		let link = PollingLink(intervalMs: 250) { transport! }
		let made = HttpTransport(
			convexUrl: convexUrl, siteUrl: siteUrl, linkOpener: link, sdk: { "\(sdk.name)/\(sdk.version)" })
		transport = made
		return made
		#endif
	}

	/** Your backend's calls, once your user is signed in; nil when they sign out of your app. */
	public static func setHandlers(_ handlers: OnjossHandlers?) throws { try configured().setHandlers(handlers) }

	/**
	 * Once per launch, after `setHandlers`: signs in, registers this Device, resumes a Call the app was in. Failures
	 * are logged and reported to Onjoss, never thrown; the next start tries again.
	 */
	public static func start() async throws { try await configured().start() }

	/** An Onjoss push your app received itself (not PushKit's). Returns whether it was Onjoss's. */
	@discardableResult
	public static func handlePush(_ data: [String: String]) async throws -> Bool {
		try await configured().handlePush(data)
	}

	/**
	 * A VoIP push your own `PKPushRegistry` received, for an app that runs PushKit itself: reported to CallKit before
	 * this returns, as iOS requires. `completion` is PushKit's.
	 */
	public static func handleVoipPush(_ data: [String: String], completion: @escaping @MainActor () -> Void) {
		do {
			try configured().voipPush(data, completion: completion)
		} catch {
			Log.error("VoIP push before Onjoss.configure")
			reportUnringable(completion)
		}
	}

	/** A VoIP push the SDK cannot ring still goes to CallKit, then ends: iOS stops VoIP pushes to apps that skip it. */
	private static func reportUnringable(_ completion: @escaping @MainActor () -> Void) {
		#if targetEnvironment(simulator)
		completion()
		#else
		let callKit = CallKitProvider(appName: "Onjoss", iconTemplate: nil)
		let uuid = UUID().uuidString.lowercased()
		callKit.reportIncoming(uuid, handle: "onjoss", name: "Onjoss") { _ in
			callKit.reportEnded(uuid, .failed)
			completion()
		}
		#endif
	}

	/** Rings `endUserId` once your backend grants it; `displayName` shows while it rings. Returns the Call ID. */
	@discardableResult
	public static func call(_ endUserId: String, context: String? = nil, displayName: String? = nil) async throws
		-> String
	{
		try await configured().call(endUserId, context: context, displayName: displayName)
	}

	public static func accept() async throws { try await configured().accept() }

	public static func decline() async throws { try await configured().decline() }

	public static func end() async throws { try await configured().end() }

	public static func setMuted(_ muted: Bool) throws { try configured().setMuted(muted) }

	/** Resumes a Call a phone call (GSM) held, or holds it. */
	public static func setHeld(_ held: Bool) throws { try configured().setHeld(held) }

	public static func getAudioRoutes() async throws -> [AudioRouteOption] { try await configured().getAudioRoutes() }

	public static func setAudioRoute(_ route: AudioRoute) async throws { try await configured().setAudioRoute(route) }

	/** Revokes this Device and forgets its credential (ADR 0012). */
	public static func signOut() async throws { try await configured().signOut() }

	/** Convex connections open right now: 0 while idle (ADR 0008). */
	public static func openConnections() -> Int { engine?.openConnections() ?? 0 }
}
#endif
