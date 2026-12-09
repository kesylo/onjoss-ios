import XCTest
@testable import OnjossCore

private func call(
	_ state: CallState, role: Role = .callee, end: EndReason? = nil, name: String? = "Alice Martin",
	route: AudioRoute? = nil, connectedAt: Int64? = nil, edit: (inout CallView) -> Void = { _ in }
) -> OnjossCall {
	var view = CallView(callId: "c1", role: role, state: state, endReason: end, peerEndUserId: "alice")
	edit(&view)
	return OnjossCall(view: view, peerName: name, audioRoute: route, connectedAt: connectedAt)
}

private let fr = callStrings("fr-FR")
private let en = callStrings("en")

/** What the prebuilt call screen and bar show (D06). */
@MainActor
final class CallScreenTests: XCTestCase {
	func testNamesEachPhaseOfTheCall() {
		XCTAssertEqual(callPhase(call(.ringing)), .incoming)
		XCTAssertEqual(callPhase(call(.ringing, role: .caller)), .outgoing)
		XCTAssertEqual(callPhase(call(.connecting)), .connecting)
		XCTAssertEqual(callPhase(call(.active)), .active)
		XCTAssertEqual(callPhase(call(.active) { $0.reconnecting = true }), .reconnecting)
		XCTAssertEqual(callPhase(call(.active) { $0.held = true }), .held)
		XCTAssertEqual(callPhase(call(.active) { $0.peerHeld = true }), .held)
		XCTAssertEqual(callPhase(call(.ended)), .ended)
	}

	func testFormatsTheDuration() {
		XCTAssertEqual(
			[-5, 7_000, 754_000, 3_723_000].map { formatDuration($0) }, ["0:00", "0:07", "12:34", "1:02:03"])
	}

	func testSaysWhatIsHappeningUnderTheNameInFrenchAndEnglish() {
		XCTAssertEqual(statusLine(call(.ringing), fr, now: 0), "Appel entrant")
		XCTAssertEqual(statusLine(call(.ringing, role: .caller), en, now: 0), "Calling…")
		XCTAssertEqual(statusLine(call(.connecting), fr, now: 0), "Connexion…")
		XCTAssertEqual(statusLine(call(.active) { $0.reconnecting = true }, en, now: 0), "Reconnecting…")
		XCTAssertEqual(statusLine(call(.active) { $0.held = true }, fr, now: 0), "En attente")
		XCTAssertEqual(statusLine(call(.active, connectedAt: 1_000), fr, now: 8_000), "0:07")
		XCTAssertEqual(statusLine(call(.active), fr, now: 8_000), "0:00")
		XCTAssertEqual(statusLine(call(.ended, role: .caller, end: .declined), fr, now: 0), "Appel refusé")
		XCTAssertEqual(statusLine(call(.ended, end: .durationLimit), en, now: 0), "Time limit reached")
	}

	func testCallsARingThisPhoneNeverAnsweredMissed() {
		XCTAssertEqual(endedText(call(.ended, end: .unanswered), fr), "Appel manqué")
		XCTAssertEqual(endedText(call(.ended, end: .cancelled), en), "Missed call")
		XCTAssertEqual(endedText(call(.ended, role: .caller, end: .unanswered), fr), "Pas de réponse")
		XCTAssertEqual(endedText(call(.ended, role: .caller), en), "Call ended")
		for reason in EndReason.allCases {
			XCTAssertFalse(fr.ended[reason]!.isEmpty)
			XCTAssertFalse(en.ended[reason]!.isEmpty)
		}
	}

	func testLabelsThePeerWithItsNameOrIdAndInitials() {
		XCTAssertEqual(peerLabel(call(.ringing)), "Alice Martin")
		XCTAssertEqual(peerLabel(call(.ringing, name: nil)), "alice")
		XCTAssertEqual(initials("Alice Martin"), "AM")
		XCTAssertEqual(initials("  jean-paul sartre "), "JP")
		XCTAssertEqual(initials("bob"), "B")
		XCTAssertEqual(initials(" ._- "), "?")
	}

	func testMinimizesAndShowsAudioControlsOnlyWhenTheyMeanSomething() {
		XCTAssertFalse(canMinimize(.incoming))
		XCTAssertFalse(canMinimize(.ended))
		XCTAssertTrue(canMinimize(.outgoing))
		XCTAssertTrue(hasAudioControls(call(.active), .active))
		XCTAssertFalse(hasAudioControls(call(.active) { $0.isConnectionTest = true }, .active))
		XCTAssertFalse(hasAudioControls(call(.ringing), .incoming))
	}

	func testPicksTheRouteButtonsAction() {
		let earpiece = AudioRouteOption(route: .earpiece, name: "iPhone", selected: true)
		let speaker = AudioRouteOption(route: .speaker, name: "Speaker", selected: false)
		let onSpeaker = AudioRouteOption(route: .speaker, name: "Speaker", selected: true)
		let airpods = AudioRouteOption(route: .bluetooth, name: "AirPods", selected: false, portId: "bt")
		XCTAssertEqual(routeChoice([earpiece, speaker]), .set(.speaker))
		XCTAssertEqual(routeChoice([earpiece, onSpeaker]), .set(.earpiece))
		XCTAssertEqual(routeChoice([earpiece, speaker, airpods]), .pick)
		XCTAssertEqual(routeChoice([onSpeaker]), nil)
		XCTAssertNil(routeChoice([]))
		XCTAssertEqual(routeLabel(airpods, fr), "AirPods")
		XCTAssertEqual(routeLabel(AudioRouteOption(route: .bluetooth, name: "", selected: false), en), "Bluetooth")
		XCTAssertEqual(routeLabel(AudioRouteOption(route: .headset, name: "Wired", selected: false), fr), "Casque")
	}

	func testNamesTheRouteButtonAudioWhenAHeadsetCanTakeTheSound() {
		XCTAssertEqual(routeButton(call(.active, route: .speaker), fr), RouteButton(label: "Haut-parleur", onSpeaker: true))
		XCTAssertEqual(routeButton(call(.active, route: .bluetooth), en), RouteButton(label: "Audio", onSpeaker: false))
		XCTAssertEqual(routeButton(call(.active, route: .headset), en).label, "Audio")
		XCTAssertEqual(routeButton(call(.active), en), RouteButton(label: "Speaker", onSpeaker: false))
	}

	func testExplainsAFailedActionInWords() {
		XCTAssertEqual(errorText(OnjossError("microphone_denied"), fr), fr.errors.microphone)
		XCTAssertEqual(errorText(OnjossError("bluetooth_denied"), en), "Allow Bluetooth to use this device.")
		XCTAssertEqual(errorText(Boom("x"), fr), "Action impossible. Réessayez.")
	}

	func testExposesTheViewsFieldsThroughTheCall() {
		let shown = call(.active, role: .caller) {
			$0.muted = true
			$0.peerMuted = true
			$0.path = .relay
			$0.linkOpen = true
		}
		XCTAssertEqual([shown.callId, shown.peerEndUserId], ["c1", "alice"])
		XCTAssertEqual(shown.role, .caller)
		XCTAssertEqual(shown.state, .active)
		XCTAssertNil(shown.endReason)
		XCTAssertEqual([shown.muted, shown.peerMuted, shown.held, shown.peerHeld], [true, true, false, false])
		XCTAssertEqual([shown.linkOpen, shown.reconnecting, shown.isConnectionTest], [true, false, false])
		XCTAssertEqual(shown.path, .relay)
		XCTAssertNil(shown.peerAvatar)
	}

	func testShowsTheCallOnTheScreenOrTheBarNeverBoth() {
		let presentation = Presentation()
		let ringing = call(.ringing).view
		let active = call(.active).view
		XCTAssertFalse(presentation.screen(nil))
		XCTAssertFalse(presentation.bar(nil))
		presentation.observe(nil)
		presentation.observe(ringing)
		XCTAssertTrue(presentation.screen(ringing))
		XCTAssertFalse(presentation.bar(ringing))
		presentation.minimize("c1")
		// A ringing Call takes the screen, whatever was minimized.
		XCTAssertTrue(presentation.screen(ringing))
		XCTAssertFalse(presentation.bar(ringing))
		XCTAssertFalse(presentation.screen(active))
		XCTAssertTrue(presentation.bar(active))
		presentation.restore()
		XCTAssertTrue(presentation.screen(active))
		XCTAssertFalse(presentation.bar(active))
		XCTAssertEqual(presentation.version, 2)
	}

	func testShowsHowALiveCallEndedUntilDismissedButNotOneEndedMinimizedOrNeverSeenLive() {
		let presentation = Presentation()
		let ended = call(.ended, end: .remoteEnded).view
		XCTAssertFalse(presentation.screen(ended))
		presentation.observe(call(.active).view)
		presentation.observe(ended)
		XCTAssertTrue(presentation.screen(ended))
		XCTAssertFalse(presentation.bar(ended))
		presentation.dismiss("c1")
		XCTAssertFalse(presentation.screen(ended))
		presentation.minimize("c1")
		XCTAssertFalse(presentation.screen(ended))
		XCTAssertEqual(endedVisibleMs, 3_000)
	}

	func testPicksTheSdksOwnWordsAndTheDefaultTheme() {
		XCTAssertEqual(sdkCopy("fr").unknownCaller, "Appel")
		XCTAssertEqual(sdkCopy("en-GB"), SdkCopy(connectionTest: "Onjoss connection test", unknownCaller: "Call"))
		XCTAssertEqual(callStrings("FR"), fr)
		XCTAssertNotEqual(fr, en)
		let theme = CallTheme()
		XCTAssertEqual(theme.background, 0xFF1C1C1E)
		XCTAssertEqual(theme.barText, 0xFFFFFFFF)
	}
}
