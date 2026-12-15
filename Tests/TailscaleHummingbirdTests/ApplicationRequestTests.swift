// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import NIOPosix
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

/// Reads `context.id` before the route, as ordinary logging middleware does.
private struct RequestIDMiddleware: RouterMiddleware {
	@concurrent
	func handle(
		_ request: Request,
		context: PeerRequestContext,
		next: @concurrent (Request, PeerRequestContext) async throws(any Error) -> Response
	) async throws(any Error) -> Response {
		let id = context.id
		var response = try await next(request, context)
		response.headers[.init("x-middleware-id")!] = id
		return response
	}
}

@Suite("Hummingbird Application request handling", .timeLimit(.minutes(1)))
struct ApplicationRequestTests {
	@Test("Responses carry Application's Date header and the configured Server header")
	func applicationHeaders() async throws(any Error) {
		let router = Router(context: PeerRequestContext.self)
		router.get("/") { _, _ in "headers" }
		let responder = router.buildResponder()
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8090)
				let listening = ListeningSignal()
				let application = try Application(
					responder: responder,
					server: .tailscale(node: node, at: endpoint, onListening: listening.callback),
					configuration: .init(serverName: "tailnet-test"),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "application-headers")
				)
				try await ApplicationFixture.run(application, listening: listening) { _ throws(any Error) in
					let bytes = try await ExampleHTTPFixture.receive(
						node: node,
						endpoint: endpoint,
						request: "GET / HTTP/1.1\r\nHost: proof\r\nConnection: close\r\n\r\n"
					)
					let head = String(decoding: bytes, as: UTF8.self).split(separator: "\r\n\r\n").first ?? ""
					let fields = head.split(separator: "\r\n").dropFirst().map { $0.lowercased() }
					#expect(head.hasPrefix("HTTP/1.1 200 OK"))
					#expect(fields.contains("server: tailnet-test"))
					#expect(fields.contains { $0.hasPrefix("date: ") && $0.hasSuffix(" gmt") })
				}
			}
		}
	}

	@Test("Each request has its own ID, shared by middleware, the route and Logger.current")
	func requestIDs() async throws(any Error) {
		let router = Router(context: PeerRequestContext.self)
		router.add(middleware: RequestIDMiddleware())
		router.get("/id") { _, context in
			let current = Logger.current
			let body = [
				context.id,
				current[metadataKey: "hb.request.id"]?.description ?? "-",
				current[metadataKey: "application"]?.description ?? "-",
			].joined(separator: " ")
			return Response(status: .ok, body: .init(byteBuffer: .init(string: body)))
		}
		var logger = Logger(label: "request-id-test")
		logger[metadataKey: "application"] = "kept"
		let responder = router.buildResponder()
		let request = Array("GET /id HTTP/1.1\r\nHost: proof\r\n\r\n".utf8)
		var ids: [String] = []
		for requests in [2, 1] {
			let received = try await Self.exchange(
				responder: responder,
				logger: logger,
				request: request,
				count: requests
			)
			ids.append(contentsOf: received)
		}
		#expect(ids.count == 3)
		#expect(Set(ids).count == 3)
	}

	/// Sends `count` keep-alive requests on one connection and returns each
	/// response's ID after checking that all three readers agree.
	private static func exchange(
		responder: RouterResponder<PeerRequestContext>,
		logger: Logger,
		request: [UInt8],
		count: Int
	) async throws(any Error) -> [String] {
		let (results, continuation) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
		try await ApplicationFixture.withConnection(responder: responder, logger: logger) { stream in
			var text = ""
			for _ in 0..<count {
				try await stream.writeAll(request)
				let responses = text.ranges(of: "HTTP/1.1 ").count
				while text.ranges(of: "kept").count == responses {
					guard let chunk = try await stream.receive() else { break }
					text += String(decoding: chunk, as: UTF8.self)
				}
			}
			try await stream.finishSending()
			while let chunk = try await stream.receive() { text += String(decoding: chunk, as: UTF8.self) }
			var ids: [String] = []
			for response in text.split(separator: "HTTP/1.1 ").map(String.init) {
				let header = response.split(separator: "\r\n").first { $0.lowercased().hasPrefix("x-middleware-id:") }
				let middleware = header.map { String($0.dropFirst("x-middleware-id:".count)).trimmingSpaces() }
				let body = response.split(separator: "\r\n\r\n", maxSplits: 1).last.map(String.init) ?? ""
				let parts = body.split(separator: " ").map(String.init)
				#expect(response.hasPrefix("200 OK"))
				#expect(parts.count == 3 && !parts[0].isEmpty)
				#expect(parts.count == 3 && parts[1] == parts[0] && parts[2] == "kept")
				#expect(middleware == parts.first)
				if let id = parts.first { ids.append(id) }
			}
			continuation.yield(ids)
		}
		continuation.finish()
		var iterator = results.makeAsyncIterator()
		let ids = await iterator.next() ?? []
		#expect(ids.count == count)
		return ids
	}
}

extension String {
	fileprivate func trimmingSpaces() -> String {
		String(drop { $0 == " " }.reversed().drop { $0 == " " }.reversed())
	}
}
