# sdk-swift

The iOS SDK (C29, ADR 0048, ADR 0052): the Swift package `Onjoss`, also a pod (`Onjoss.podspec`). Not an npm workspace. Released to the public mirror repo `kesylo/onjoss-ios` (`docs/setup/ios-mirror.md` in the Onjoss repo).

| Target              | What                                                                            |
| ------------------- | ------------------------------------------------------------------------------- |
| `OnjossCore`        | Protocol JSON, Call client, call screen model, polling link (macOS tests, 100%) |
| `OnjossMedia`       | WebRTC (webrtc-sdk) with the `control` data channel; CallKit's audio session    |
| `OnjossConvex`      | The Call link over convex-swift (SwiftPM only)                                  |
| `Onjoss`            | iOS: CallKit, PushKit, Keychain, SwiftUI `CallScreen` and `MinimizedCallBar`    |
| `OnjossConformance` | macOS driver for `e2e/conformance` (SDK-034)                                    |

```sh
npm run check:swift                                   # build, tests, OnjossCore at 100% (llvm-cov)
npm run test:protocol -- e2e/protocol/conformance/swift.test.ts
npm run test:mobile -- --app ios --build --grep SDK-03
```

Needs Xcode 26+ and, for `examples/ios`, xcodegen (`brew install xcodegen`). Simulator builds need an Apple silicon Mac. `OnjossSdk.version` in `Sources/OnjossCore/Version.swift` is the SDK version (`Onjoss-Sdk: ios/<version>`) and the podspec's; the release sets it.
