import Foundation

/** The line under the name while the Call is not active. */
public struct StatusStrings: Equatable, Sendable {
	public var incoming: String
	public var outgoing: String
	public var connecting: String
	public var reconnecting: String
	public var held: String
}

public struct ErrorStrings: Equatable, Sendable {
	public var microphone: String
	public var bluetooth: String
	public var failed: String
}

/**
 * What the prebuilt call screen and bar say. French is the reference; Integrators change any of it:
 * `var strings = callStrings(Onjoss.language); strings.accept = "Décrocher"`.
 */
public struct CallStrings: Equatable, Sendable {
	public var status: StatusStrings
	/** The line under the name once the Call ended, by end reason. */
	public var ended: [EndReason: String]
	/** A Call this phone rang but did not answer. */
	public var missed: String
	public var accept: String
	public var decline: String
	public var mute: String
	/** The bar's mark while the microphone is off. */
	public var muted: String
	public var speaker: String
	/** The route button when a headset or Bluetooth device can take the audio: it opens the list. */
	public var audio: String
	public var routes: [AudioRoute: String]
	public var hangUp: String
	public var minimize: String
	/** The minimized bar, read by VoiceOver: tapping it opens the call screen again. */
	public var returnToCall: String
	public var resume: String
	public var close: String
	public var errors: ErrorStrings
}

private let fr = CallStrings(
	status: StatusStrings(
		incoming: "Appel entrant", outgoing: "Appel…", connecting: "Connexion…", reconnecting: "Reconnexion…",
		held: "En attente"),
	ended: [
		.declined: "Appel refusé",
		.cancelled: "Appel annulé",
		.busy: "Occupé",
		.unanswered: "Pas de réponse",
		.answeredElsewhere: "Décroché sur un autre appareil",
		.connectionFailed: "Échec de la connexion",
		.remoteEnded: "Appel terminé",
		.networkLost: "Réseau perdu",
		.revoked: "Appel terminé",
		.durationLimit: "Durée maximale atteinte",
	],
	missed: "Appel manqué",
	accept: "Accepter",
	decline: "Refuser",
	mute: "Muet",
	muted: "Micro coupé",
	speaker: "Haut-parleur",
	audio: "Audio",
	routes: [.earpiece: "Téléphone", .speaker: "Haut-parleur", .bluetooth: "Bluetooth", .headset: "Casque"],
	hangUp: "Raccrocher",
	minimize: "Réduire",
	returnToCall: "Revenir à l’appel",
	resume: "Reprendre",
	close: "Fermer",
	errors: ErrorStrings(
		microphone: "Autorisez l’accès au micro pour passer cet appel.",
		bluetooth: "Autorisez l’accès au Bluetooth pour utiliser cet appareil.",
		failed: "Action impossible. Réessayez.")
)

private let en = CallStrings(
	status: StatusStrings(
		incoming: "Incoming call", outgoing: "Calling…", connecting: "Connecting…", reconnecting: "Reconnecting…",
		held: "On hold"),
	ended: [
		.declined: "Call declined",
		.cancelled: "Call cancelled",
		.busy: "Busy",
		.unanswered: "No answer",
		.answeredElsewhere: "Answered on another device",
		.connectionFailed: "Connection failed",
		.remoteEnded: "Call ended",
		.networkLost: "Network lost",
		.revoked: "Call ended",
		.durationLimit: "Time limit reached",
	],
	missed: "Missed call",
	accept: "Accept",
	decline: "Decline",
	mute: "Mute",
	muted: "Muted",
	speaker: "Speaker",
	audio: "Audio",
	routes: [.earpiece: "Phone", .speaker: "Speaker", .bluetooth: "Bluetooth", .headset: "Headphones"],
	hangUp: "End",
	minimize: "Minimize",
	returnToCall: "Return to call",
	resume: "Resume",
	close: "Close",
	errors: ErrorStrings(
		microphone: "Allow the microphone for this call.",
		bluetooth: "Allow Bluetooth to use this device.",
		failed: "That did not work. Try again.")
)

private func french(_ language: String) -> Bool { language.lowercased().hasPrefix("fr") }

/** French or English from the phone's language (BCP 47). */
public func callStrings(_ language: String) -> CallStrings { french(language) ? fr : en }

/** An sRGB color as `0xAARRGGBB`. */
public typealias ARGB = UInt32

/** The prebuilt call screen's colors: a dark, native-like look by default; Integrators change any token. */
public struct CallTheme: Equatable, Sendable {
	public var background: ARGB = 0xFF1C1C1E
	public var text: ARGB = 0xFFFFFFFF
	/** The status line, labels under buttons, errors. */
	public var secondaryText: ARGB = 0xB3EBEBF5
	/** Round controls (mute, route) when off. */
	public var control: ARGB = 0x2EFFFFFF
	/** Round controls when on (muted, on the speaker), and their glyph. */
	public var controlActive: ARGB = 0xFFFFFFFF
	public var controlActiveText: ARGB = 0xFF1C1C1E
	public var accept: ARGB = 0xFF34C759
	/** Decline and hang up. */
	public var decline: ARGB = 0xFFFF3B30
	public var avatar: ARGB = 0xFF636366
	public var avatarText: ARGB = 0xFFFFFFFF
	/** The minimized bar. */
	public var bar: ARGB = 0xFF34C759
	public var barText: ARGB = 0xFFFFFFFF

	public init() {}
}

/** The few strings the SDK shows itself (French is the reference), picked from the phone's language. */
public struct SdkCopy: Equatable, Sendable {
	/** The caller CallKit shows for a Connection test (C10). */
	public let connectionTest: String
	/** The caller CallKit shows for a VoIP push it cannot read. */
	public let unknownCaller: String
}

public func sdkCopy(_ language: String) -> SdkCopy {
	french(language)
		? SdkCopy(connectionTest: "Test de connexion Onjoss", unknownCaller: "Appel")
		: SdkCopy(connectionTest: "Onjoss connection test", unknownCaller: "Call")
}
