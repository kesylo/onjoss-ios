import XCTest
@testable import OnjossCore

final class ProtocolTests: XCTestCase {
	private let json = ProtocolJson.protocolJson

	private func strings(_ key: String) -> [String] {
		guard case .array(let items)? = json[key] else { return [] }
		return items.compactMap(\.stringValue)
	}

	func testSpeaksTheProtocolVersionHeadersAndPathsOfTheJsonExport() {
		XCTAssertEqual(json["protocolVersion"]?.intValue, OnjossProtocol.version)
		XCTAssertEqual(json["headers"]?["sdk"]?.stringValue, OnjossProtocol.sdkHeader)
		XCTAssertEqual(json["headers"]?["protocol"]?.stringValue, OnjossProtocol.protocolHeader)
		XCTAssertEqual(json["headers"]?["deprecation"]?.stringValue, OnjossProtocol.deprecationHeader)
		XCTAssertEqual(json["http"]?["session"]?["path"]?.stringValue, OnjossProtocol.sessionPath)
		XCTAssertEqual(json["http"]?["deviceToken"]?["path"]?.stringValue, OnjossProtocol.deviceTokenPath)
		XCTAssertEqual(json["http"]?["errors"]?["path"]?.stringValue, OnjossProtocol.errorsPath)
	}

	func testNamesEverySdkFunctionAsTheJsonExportDoesQueryOrMutation() {
		let functions = json["functions"]!.fields
		XCTAssertEqual(Set(functions.keys), Set(SdkFunction.allCases.map(\.key)))
		for fn in SdkFunction.allCases {
			XCTAssertEqual(functions[fn.key]?["name"]?.stringValue, fn.path, fn.key)
			XCTAssertEqual(functions[fn.key]?["kind"]?.stringValue == "query", fn.isQuery, fn.key)
		}
	}

	func testKnowsEveryCallStateEndReasonErrorCodeAndControlMessage() {
		XCTAssertEqual(strings("callStates"), CallState.allCases.map(\.rawValue))
		XCTAssertEqual(strings("endReasons"), EndReason.allCases.map(\.rawValue))
		XCTAssertEqual(strings("errorCodes"), ErrorCodes.all)
		XCTAssertEqual(strings("errorReportKinds"), ErrorReports.kinds)
		XCTAssertEqual(strings("errorReportSteps"), ErrorReports.steps)
		XCTAssertEqual(strings("controlMessages"), ControlMessage.allCases.map(\.rawValue))
		guard case .array(let kinds)? = ProtocolJson.function("signal")["args"]?["properties"]?["kind"]?["enum"] else {
			return XCTFail("no signal kinds")
		}
		XCTAssertEqual(kinds.compactMap(\.stringValue), SignalKind.allCases.map(\.rawValue))
	}

	func testCapsWhatTheJsonExportCaps() {
		let limits = json["limits"]!
		XCTAssertEqual(limits["candidatesPerSignal"]?.intValue, OnjossProtocol.candidatesPerSignal)
		XCTAssertEqual(limits["errorReportsPerCall"]?.intValue, OnjossProtocol.errorReportsPerCall)
		XCTAssertEqual(limits["errorKindPattern"]?.stringValue, OnjossProtocol.errorKindPattern)
		XCTAssertEqual(limits["errorMessageMaxLength"]?.intValue, OnjossProtocol.errorMessageMaxLength)
		XCTAssertEqual(limits["errorStackMaxLength"]?.intValue, OnjossProtocol.errorStackMaxLength)
		XCTAssertEqual(limits["relayCheckTimeoutMs"]?.intValue, Int(OnjossProtocol.relayCheckTimeoutMs))
		XCTAssertEqual(json["push"]?["marker"]?.stringValue, OnjossProtocol.pushMarker)
		XCTAssertEqual(json["push"]?["version"]?.stringValue, OnjossProtocol.pushVersion)
	}

	func testDerivesEachCallsCallKitUuidAsEverySdkDoes() {
		guard case .array(let vectors)? = json["callUuidVectors"] else { return XCTFail("no vectors") }
		XCTAssertFalse(vectors.isEmpty)
		for case .array(let pair) in vectors {
			XCTAssertEqual(callUuid(pair[0].stringValue!), pair[1].stringValue!, pair[0].stringValue!)
		}
	}
}
