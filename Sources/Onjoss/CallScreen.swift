#if os(iOS)
#if canImport(OnjossCore)
import OnjossCore
#endif
import SwiftUI

/**
 * The optional prebuilt call screen (D06): full screen while a Call rings, connects or runs, then how it ended for a
 * few seconds. Place it last in your root view, over the app (`.overlay { CallScreen() }`), with the same `strings`
 * and `theme` as the bar. It opens no connection of its own (ADR 0008).
 */
public struct CallScreen: View {
	@ObservedObject private var onjoss = Onjoss.state
	@ObservedObject private var presentation = Onjoss.presentation
	@StateObject private var model = CallModel()
	@State private var routes: [AudioRouteOption]?
	private let strings: CallStrings
	private let theme: CallTheme

	public init(strings: CallStrings = callStrings(Onjoss.language), theme: CallTheme = CallTheme()) {
		self.strings = strings
		self.theme = theme
	}

	public var body: some View {
		let call = onjoss.call
		Group {
			if let call, presentation.screen(call.view) { screen(call, callPhase(call)) }
		}
		.onAppear { presentation.observe(call?.view) }
		.onChange(of: call) { next in
			presentation.observe(next?.view)
			model.tick(next.map(callPhase) == .active)
			if next?.callId != call?.callId || next.map(callPhase) != call.map(callPhase) { routes = nil }
			guard let next, next.state == .ended, presentation.screen(next.view) else { return }
			DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(endedVisibleMs))) {
				presentation.dismiss(next.callId)
			}
		}
	}

	private func screen(_ call: OnjossCall, _ phase: CallPhase) -> some View {
		let name = peerLabel(call)
		return VStack(spacing: 0) {
			HStack {
				if canMinimize(phase) {
					Button { presentation.minimize(call.callId) } label: {
						Image(systemName: "chevron.down").font(.system(size: 22, weight: .semibold))
							.foregroundColor(Color(argb: theme.text)).frame(width: 44, height: 44)
					}
					.accessibilityLabel(strings.minimize).accessibilityIdentifier("onjoss-call-minimize")
				}
				Spacer()
			}
			.frame(height: 56).padding(.horizontal, 16)
			VStack(spacing: 12) {
				Spacer().frame(height: 24)
				Avatar(url: call.peerAvatar, initials: initials(name), theme: theme)
				Text(name).font(.system(size: 30, weight: .semibold)).foregroundColor(Color(argb: theme.text))
					.multilineTextAlignment(.center).lineLimit(2).accessibilityIdentifier("onjoss-call-name")
				Text(statusLine(call, strings, now: model.nowMs)).font(.system(size: 17))
					.foregroundColor(Color(argb: theme.secondaryText)).accessibilityIdentifier("onjoss-call-status")
				if let error = model.error(call.callId) {
					Text(error).font(.system(size: 15)).foregroundColor(Color(argb: theme.text))
						.multilineTextAlignment(.center).accessibilityIdentifier("onjoss-call-error")
				}
				Spacer()
			}
			.padding(.horizontal, 32)
			controls(call, phase).padding(.bottom, 24)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity)
		.background(Color(argb: theme.background).ignoresSafeArea())
		.accessibilityElement(children: .contain)
		.accessibilityIdentifier("onjoss-call-screen")
	}

	@ViewBuilder
	private func controls(_ call: OnjossCall, _ phase: CallPhase) -> some View {
		let secondary = Color(argb: theme.secondaryText)
		if let routes {
			VStack(spacing: 8) {
				ForEach(routes, id: \.route) { option in
					RouteRow(
						id: "onjoss-call-route-\(option.route.rawValue)", label: routeLabel(option, strings),
						selected: option.selected, theme: theme
					) {
						self.routes = nil
						model.run(call.callId, strings) { try await Onjoss.setAudioRoute(option.route) }
					}
				}
				RouteRow(id: "onjoss-call-routes-close", label: strings.close, selected: false, theme: theme) {
					self.routes = nil
				}
			}
			.padding(.horizontal, 24).accessibilityIdentifier("onjoss-call-routes")
		} else if phase == .incoming {
			HStack {
				Spacer()
				RoundButton(
					id: "onjoss-call-decline", label: strings.decline, symbol: "phone.down.fill",
					fill: Color(argb: theme.decline), labelColor: secondary
				) { model.run(call.callId, strings) { try await Onjoss.decline() } }
				Spacer()
				RoundButton(
					id: "onjoss-call-accept", label: strings.accept, symbol: "phone.fill", fill: Color(argb: theme.accept),
					labelColor: secondary
				) { model.run(call.callId, strings) { try await Onjoss.accept() } }
				Spacer()
			}
		} else if phase == .ended {
			Spacer().frame(height: 96)
		} else {
			active(call, phase)
		}
	}

	private func active(_ call: OnjossCall, _ phase: CallPhase) -> some View {
		let secondary = Color(argb: theme.secondaryText)
		let route = routeButton(call, strings)
		return VStack(spacing: 24) {
			if hasAudioControls(call, phase) {
				HStack(spacing: 40) {
					RoundButton(
						id: "onjoss-call-mute", label: strings.mute, symbol: call.muted ? "mic.slash.fill" : "mic.fill",
						fill: Color(argb: call.muted ? theme.controlActive : theme.control),
						glyph: Color(argb: call.muted ? theme.controlActiveText : theme.text), labelColor: secondary,
						selected: call.muted
					) { model.run(call.callId, strings) { try Onjoss.setMuted(!call.muted) } }
					RoundButton(
						id: "onjoss-call-route", label: route.label, symbol: "speaker.wave.2.fill",
						fill: Color(argb: route.onSpeaker ? theme.controlActive : theme.control),
						glyph: Color(argb: route.onSpeaker ? theme.controlActiveText : theme.text), labelColor: secondary,
						selected: route.onSpeaker
					) {
						model.run(call.callId, strings) {
							let options = try await Onjoss.getAudioRoutes()
							switch routeChoice(options) {
							case .pick: routes = options
							case .set(let next): try await Onjoss.setAudioRoute(next)
							case nil: break
							}
						}
					}
				}
			}
			if call.held {
				Button { model.run(call.callId, strings) { try Onjoss.setHeld(false) } } label: {
					Text(strings.resume).font(.system(size: 17)).foregroundColor(Color(argb: theme.text))
						.padding(.horizontal, 24).padding(.vertical, 12)
						.background(Capsule().fill(Color(argb: theme.control)))
				}
				.accessibilityIdentifier("onjoss-call-resume")
			}
			RoundButton(
				id: "onjoss-call-hang-up", label: strings.hangUp, symbol: "phone.down.fill", fill: Color(argb: theme.decline),
				showLabel: false
			) { model.run(call.callId, strings) { try await Onjoss.end() } }
		}
	}
}
#endif
