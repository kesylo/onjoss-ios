# The CocoaPods side of the Onjoss iOS SDK (ADR 0048, ADR 0052). Released with Package.swift to the public mirror
# repo; apps install it from git (`pod 'Onjoss', :git => …, :tag => …`): the CocoaPods trunk is read-only.
# One module, `Onjoss`: OnjossCore, OnjossMedia and the iOS layer. convex-swift has no pod, so the Call link polls
# over HTTP (PollingLink) instead of the Convex WebSocket.
Pod::Spec.new do |s|
  s.name = 'Onjoss'
  s.version = File.read(File.join(__dir__, 'Sources/OnjossCore/Version.swift'))[/version = "([^"]+)"/, 1]
  s.summary = 'Voice calls between your app users, with CallKit and a ready-made call screen.'
  s.homepage = 'https://onjoss.app'
  s.license = { type: 'MIT', file: 'LICENSE' }
  s.author = { 'Onjoss' => 'https://onjoss.app' }
  s.source = { git: 'https://github.com/kesylo/onjoss-ios.git', tag: s.version.to_s }
  s.platform = :ios, '15.1'
  s.swift_version = '5.10'
  s.source_files = 'Sources/OnjossCore/**/*.swift', 'Sources/OnjossMedia/**/*.swift', 'Sources/Onjoss/**/*.swift'
  s.frameworks = 'AVFoundation', 'CallKit', 'PushKit', 'Security', 'SwiftUI', 'UIKit'
  s.dependency 'WebRTC-SDK', '150.7871.09'
end
