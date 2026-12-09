import Foundation

/** An HTTP server stand-in: answers queued replies in order and keeps every request it saw. */
final class StubHttp: URLProtocol, @unchecked Sendable {
	struct Reply {
		let status: Int
		let body: String
		var headers: [String: String] = [:]
		/** Never answers, like a server that went quiet. */
		var hangs = false
	}

	struct Seen {
		let path: String
		let method: String
		let headers: [String: String]
		let body: String
	}

	private static let lock = NSLock()
	nonisolated(unsafe) private static var replies: [Reply] = []
	nonisolated(unsafe) private static var seen: [Seen] = []

	static func reset() { lock.withLock { replies = []; seen = [] } }
	static func enqueue(_ reply: Reply) { lock.withLock { replies.append(reply) } }
	static func take() -> Seen { lock.withLock { seen.removeFirst() } }

	/** A session whose every request this stub answers. */
	static func session() -> URLSession {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [StubHttp.self]
		return URLSession(configuration: configuration)
	}

	override class func canInit(with request: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

	private static func body(_ request: URLRequest) -> String {
		if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
		guard let stream = request.httpBodyStream else { return "" }
		stream.open()
		defer { stream.close() }
		var data = Data()
		var buffer = [UInt8](repeating: 0, count: 4_096)
		while stream.hasBytesAvailable {
			let read = stream.read(&buffer, maxLength: buffer.count)
			if read <= 0 { break }
			data.append(buffer, count: read)
		}
		return String(decoding: data, as: UTF8.self)
	}

	override func startLoading() {
		let url = request.url!
		let seen = Seen(
			path: url.path, method: request.httpMethod ?? "", headers: request.allHTTPHeaderFields ?? [:],
			body: Self.body(request))
		let reply = Self.lock.withLock {
			Self.seen.append(seen)
			return Self.replies.removeFirst()
		}
		if reply.hangs { return }
		let response = HTTPURLResponse(
			url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}
}
