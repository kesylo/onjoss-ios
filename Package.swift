// swift-tools-version: 5.10
// The Onjoss iOS SDK (ADR 0048). Released from packages/sdk-swift to its public mirror repo, where this file sits at
// the root for SwiftPM; Onjoss.podspec is the CocoaPods side.
import PackageDescription

let strict: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
	name: "Onjoss",
	defaultLocalization: "fr",
	platforms: [.iOS("15.1"), .macOS(.v13)],
	products: [
		.library(name: "Onjoss", targets: ["Onjoss"]),
		.library(name: "OnjossCore", targets: ["OnjossCore"]),
	],
	dependencies: [
		.package(url: "https://github.com/get-convex/convex-swift", exact: "0.9.0"),
		.package(url: "https://github.com/webrtc-sdk/Specs", exact: "150.7871.09"),
	],
	targets: [
		// The Protocol and the Call logic: no UIKit, no WebRTC, no Convex. Tested on macOS at 100% (llvm-cov, `npm run check:swift`).
		.target(name: "OnjossCore", swiftSettings: strict),
		// Media: webrtc-sdk with the `control` data channel, on iOS and in the conformance driver.
		.target(
			name: "OnjossMedia", dependencies: ["OnjossCore", .product(name: "WebRTC", package: "Specs")],
			swiftSettings: strict),
		// The Call link over convex-swift, on iOS and in the conformance driver.
		.target(
			name: "OnjossConvex",
			dependencies: ["OnjossCore", .product(name: "ConvexMobile", package: "convex-swift")],
			swiftSettings: strict),
		// iOS: CallKit, PushKit, Keychain and the SwiftUI call screen (empty on macOS).
		.target(name: "Onjoss", dependencies: ["OnjossCore", "OnjossMedia", "OnjossConvex"], swiftSettings: strict),
		// The conformance driver (C26): `OnjossEngine` over the real transport, the Convex link and WebRTC on macOS.
		.executableTarget(
			name: "OnjossConformance", dependencies: ["OnjossCore", "OnjossMedia", "OnjossConvex"],
			swiftSettings: strict),
		.testTarget(name: "OnjossCoreTests", dependencies: ["OnjossCore"]),
	]
)
