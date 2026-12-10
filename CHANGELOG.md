# Changelog

What changed in the `Onjoss` Swift package for your app. Docs: https://onjoss.app/en/docs/versions

## 0.1.3 (2026-12-10)

- The Call summary names the SDK that runs. A saved sign-in from an earlier SDK, kept after a reinstall or an update, named the older one until it expired.
- Packet loss is measured when the other phone sends no receiver report, from the packets this phone lost.
- `Package.swift` and the podspec link to the docs.

## 0.1.2 (2026-12-09)

- The README reports a configuration error instead of ignoring it, and pins the pod at its latest tag.

## 0.1.1 (2026-12-09)

- The README shows how to install and use the SDK.

## 0.1.0 (2026-12-09)

- First release: calls, incoming calls by VoIP push through CallKit, the Device credential in the Keychain, the SwiftUI `CallScreen` and `MinimizedCallBar`. iOS 15.1 and later, with Swift Package Manager or CocoaPods from git; `npx onjoss@latest doctor` checks the Xcode setup.
