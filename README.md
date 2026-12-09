# Onjoss for iOS

The iOS SDK of [Onjoss](https://onjoss.app): 1:1 voice calls between the users of your app, ringing through CallKit even when the app is closed, with a ready-made SwiftUI call screen. iOS 15.1 and later.

## Install

Swift Package Manager: in Xcode, **File** › **Add Package Dependencies**, paste `https://github.com/kesylo/onjoss-ios`, then add the `Onjoss` product to your app target. Or in `Package.swift`:

```swift
.package(url: "https://github.com/kesylo/onjoss-ios", from: "0.1.2")
```

CocoaPods:

```ruby
platform :ios, '15.1'
pod 'Onjoss', :git => 'https://github.com/kesylo/onjoss-ios.git', :tag => '0.1.2'
```

Then give the app target **Push Notifications**, **Background Modes** (Audio, Voice over IP, Remote notifications) and the microphone, camera and local network texts in `Info.plist` (`NSMicrophoneUsageDescription`, `NSCameraUsageDescription`, `NSLocalNetworkUsageDescription`), and check the setup:

```sh
npx onjoss@latest doctor
```

## Use

```swift
import Onjoss

// In your AppDelegate, at launch: a VoIP push may start the app to ring.
do {
	try Onjoss.configure(OnjossConfig(environmentId: "env_…"))
} catch {
	print("Onjoss not configured: \(error)") // nothing rings until this is fixed
}

// Your server signs the Session token and the Call grant (@onjoss/server).
final class YourHandlers: OnjossHandlers {
	func getSessionToken() async throws -> String { /* POST /onjoss/session */ }
	func authorizeCall(callee: String, context: String?) async throws -> String { /* POST /onjoss/grant */ }
}

// Once your user is signed in:
try Onjoss.setHandlers(YourHandlers())
try await Onjoss.start()

// Then:
try await Onjoss.call(user.id, displayName: user.name)
```

## Docs

https://onjoss.app/en/docs/app-setup#ios-swift
