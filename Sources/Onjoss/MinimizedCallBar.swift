#if os(iOS)
#if canImport(OnjossCore)
import OnjossCore
#endif
import SwiftUI

/**
 * The optional minimized bar (D06): shows while the call screen is put away, with the duration, a muted mark and a
 * hang-up button; tapping it opens the screen again. Place it at the top of your layout.
 */
public struct MinimizedCallBar: View {
	@ObservedObject private var onjoss = Onjoss.state
	@ObservedObject private var presentation = Onjoss.presentation
	@StateObject private var model = CallModel()
	private let strings: CallStrings
	private let theme: CallTheme

	public init(strings: CallStrings = callStrings(Onjoss.language), theme: CallTheme = CallTheme()) {
		self.strings = strings
		self.theme = theme
	}

	public var body: some View {
		Group {
			if let call = onjoss.call, presentation.bar(call.view) { bar(call) }
		}
		.onAppear { model.tick(onjoss.call.map(callPhase) == .active) }
		.onChange(of: onjoss.call.map(callPhase)) { model.tick($0 == .active) }
	}

	private func bar(_ call: OnjossCall) -> some View {
		let text = Color(argb: theme.barText)
		return HStack(spacing: 12) {
			Button { presentation.restore() } label: {
				HStack(spacing: 8) {
					Text(peerLabel(call)).fontWeight(.semibold).lineLimit(1)
					Text(statusLine(call, strings, now: model.nowMs)).accessibilityIdentifier("onjoss-call-bar-status")
					if call.muted { Text(strings.muted).accessibilityIdentifier("onjoss-call-bar-muted") }
					Spacer(minLength: 0)
				}
				.foregroundColor(text)
			}
			.accessibilityHint(strings.returnToCall)
			.accessibilityIdentifier("onjoss-call-bar-return")
			Button { model.run(call.callId, strings) { try await Onjoss.end() } } label: {
				Image(systemName: "phone.down.fill").font(.system(size: 16, weight: .semibold)).foregroundColor(.white)
					.frame(width: 36, height: 36).background(Circle().fill(Color(argb: theme.decline)))
			}
			.accessibilityLabel(strings.hangUp)
			.accessibilityIdentifier("onjoss-call-bar-hang-up")
		}
		.padding(.horizontal, 16).padding(.vertical, 8)
		.background(Color(argb: theme.bar).ignoresSafeArea(edges: .top))
		.accessibilityElement(children: .contain)
		.accessibilityIdentifier("onjoss-call-bar")
	}
}
#endif
