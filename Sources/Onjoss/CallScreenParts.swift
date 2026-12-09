#if os(iOS)
#if canImport(OnjossCore)
import OnjossCore
#endif
import SwiftUI

extension Color {
	/** A `CallTheme` color: `0xAARRGGBB`. */
	init(argb: ARGB) {
		self.init(
			.sRGB, red: Double((argb >> 16) & 0xFF) / 255, green: Double((argb >> 8) & 0xFF) / 255,
			blue: Double(argb & 0xFF) / 255, opacity: Double((argb >> 24) & 0xFF) / 255)
	}
}

/** The current Call for the screen and the bar, with where it shows. */
@MainActor
final class CallModel: ObservableObject {
	@Published private(set) var now = Date()
	/** A command's error, kept with its Call: a late failure of an earlier Call never shows on the next one. */
	@Published private var failed: (callId: String?, text: String)?
	/** Invalidated on the main run loop it ticks on, also from deinit, which may run on another thread. */
	nonisolated(unsafe) private var ticking: Timer?

	/** Now, every second while the Call runs: the duration ticks without the Call changing. */
	func tick(_ running: Bool) {
		guard running != (ticking != nil) else { return }
		ticking?.invalidate()
		ticking = nil
		now = Date()
		guard running else { return }
		ticking = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
			onMain { self?.now = Date() }
		}
	}

	var nowMs: Int64 { Int64(now.timeIntervalSince1970 * 1000) }

	func error(_ callId: String?) -> String? { failed?.callId == callId ? failed?.text : nil }

	func run(_ callId: String?, _ strings: CallStrings, _ command: @escaping @MainActor () async throws -> Void) {
		failed = nil
		Task {
			do {
				try await command()
			} catch {
				failed = (callId, errorText(error, strings))
			}
		}
	}

	deinit {
		nonisolated(unsafe) let timer = ticking
		DispatchQueue.main.async { timer?.invalidate() }
	}
}

/** A round button with its label underneath; VoiceOver reads the label. */
struct RoundButton: View {
	let id: String
	let label: String
	let symbol: String
	let fill: Color
	var glyph: Color = .white
	var labelColor: Color = .white
	var showLabel = true
	var selected = false
	let action: () -> Void

	var body: some View {
		VStack(spacing: 8) {
			Button(action: action) {
				Image(systemName: symbol).font(.system(size: 28, weight: .medium)).foregroundColor(glyph)
					.frame(width: 72, height: 72).background(Circle().fill(fill))
			}
			.accessibilityLabel(label)
			.accessibilityAddTraits(selected ? .isSelected : [])
			.accessibilityIdentifier(id)
			if showLabel { Text(label).font(.footnote).foregroundColor(labelColor).accessibilityHidden(true) }
		}
	}
}

/** The photo, or the initials on a disc. */
struct Avatar: View {
	let url: String?
	let initials: String
	let theme: CallTheme

	private var disc: some View {
		Circle().fill(Color(argb: theme.avatar))
			.overlay(Text(initials).font(.system(size: 40, weight: .semibold)).foregroundColor(Color(argb: theme.avatarText)))
	}

	var body: some View {
		Group {
			if let url, let address = URL(string: url) {
				AsyncImage(url: address) { image in image.resizable().scaledToFill() } placeholder: { disc }
			} else {
				disc
			}
		}
		.frame(width: 112, height: 112).clipShape(Circle()).accessibilityHidden(true)
		.accessibilityIdentifier("onjoss-call-avatar")
	}
}

/** One audio output in the list the route button opens. */
struct RouteRow: View {
	let id: String
	let label: String
	let selected: Bool
	let theme: CallTheme
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			HStack {
				Text(label).foregroundColor(Color(argb: selected ? theme.controlActiveText : theme.text))
				Spacer()
				if selected { Image(systemName: "checkmark").foregroundColor(Color(argb: theme.controlActiveText)) }
			}
			.padding(.horizontal, 20).frame(minHeight: 52)
			.background(RoundedRectangle(cornerRadius: 14).fill(Color(argb: selected ? theme.controlActive : theme.control)))
		}
		.accessibilityAddTraits(selected ? .isSelected : [])
		.accessibilityIdentifier(id)
	}
}
#endif
