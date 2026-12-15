// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import HTTPTypes
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOPosix
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Hummingbird listener ownership", .timeLimit(.minutes(1)))
struct ApplicationServerTests {
	// The adapter's `server(...)` must witness Hummingbird's protocol
	// requirement. A signature mismatch (such as a closure isolation that
	// differs from Hummingbird's) would silently select the default TCP server.
	@Test("The builder replaces Hummingbird's TCP server")
	func replacesTCPServer() throws(any Error) {
		let node = try TailscaleNode()
		let service = try HTTPServerBuilder.tailscale(node: node, port: 8080).buildServer(
			configuration: .init(),
			eventLoopGroup: MultiThreadedEventLoopGroup.singleton,
			logger: Logger(label: "builder"),
			responder: { _, _, _ in }
		)
		#expect(String(reflecting: type(of: service)).hasSuffix(".TailnetHTTPServer"))
	}

	@Test(
		"Middleware, HTTP errors, failed clients and joined shutdown preserve the node",
		arguments: [false, true]
	)
	func lifecycle(ipv6: Bool) async throws(any Error) {
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let address = if ipv6 { try await node.ipv6Address() } else { try await node.ipv4Address() }
				let endpoint = SocketEndpoint(address: address, port: 8097)
				let router = Router(context: PeerRequestContext.self)
				router.add(middleware: MarkerMiddleware())
				router.get("/hello") { _, context in
					#expect(context.remoteAddress?.ipAddress == address.description)
					return "ordinary route"
				}
				router.get("/denied") { _, _ -> String in throw HTTPError(.forbidden) }
				router.get("/broken") { _, _ -> String in
					throw IntegrationProbeError.external("application failure")
				}
				let listening = ListeningSignal()
				let application = try Application(
					router: router,
					server: .tailscale(
						node: node,
						at: endpoint,
						maximumConnections: 1,
						onListening: listening.callback
					),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "listener-ownership")
				)
				try await withThrowingTaskGroup(of: Void.self) { group in
					defer { group.cancelAll(); listening.finish() }
					group.addTask { try await application.run() }
					#expect(try await listening.next() == endpoint)
					// A client can disappear before sending a request without stopping service.
					try await node.withTCPConnection(to: endpoint) { _ in }
					for (path, status) in [("/hello", 200), ("/denied", 403), ("/missing", 404), ("/broken", 500)] {
						try await node.withTCPConnection(to: endpoint) { stream in
							try await stream.writeAll(
								Array(
									"GET \(path) HTTP/1.1\r\nHost: service.invalid\r\nX-Forwarded-For: 203.0.113.9\r\n\r\n"
										.utf8
								)
							)
							try await stream.finishSending()
							var bytes: [UInt8] = []
							while let chunk = try await stream.receive() { bytes.append(contentsOf: chunk) }
							let text = String(decoding: bytes, as: UTF8.self)
							#expect(text.hasPrefix("HTTP/1.1 \(status)"))
							if path == "/hello" {
								#expect(text.contains("x-adapter-test: middleware"))
								#expect(text.hasSuffix("ordinary route"))
							}
						}
					}
					// Cancellation must also join a worker blocked on a partial request.
					let (partial, partialSignal) = AsyncStream<Void>.makeStream(
						bufferingPolicy: .bufferingNewest(1)
					)
					defer { partialSignal.finish() }
					group.addTask {
						do {
							try await node.withTCPConnection(to: endpoint) { stream in
								try await stream.writeAll(Array("GET /hello HTTP/1.1\r\n".utf8))
								partialSignal.yield(())
								_ = try await stream.receive()
							}
						} catch {
							if !Task.isCancelled { throw error }
						}
					}
					var partialRequest = partial.makeAsyncIterator()
					#expect(await partialRequest.next() != nil)
					group.cancelAll()
					try await group.waitForAll()
				}
				try await node.withTCPListener(at: endpoint) { _ in }
				try await node.withUDPSocket(at: endpoint) { socket throws(NodeError) in
					try await socket.send([7], to: endpoint)
					#expect(try await socket.receive().payload == [7])
				}
			}
		} catch {
			do {
				try await loops.shutdownGracefully()
			} catch {
				Issue.record(error)
			}
			throw error
		}
		#expect(try await loops.next().submit { 42 }.get() == 42)
		try await loops.shutdownGracefully()
	}
}

private struct MarkerMiddleware: RouterMiddleware {
	@concurrent
	func handle(
		_ request: Request,
		context: PeerRequestContext,
		next: @concurrent (Request, PeerRequestContext) async throws(any Error) -> Response
	) async throws(any Error) -> Response {
		var response = try await next(request, context)
		response.headers[.init("x-adapter-test")!] = "middleware"
		return response
	}
}
