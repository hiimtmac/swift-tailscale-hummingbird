// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import AsyncHTTPClient
import Hummingbird
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import ServiceLifecycle
import Synchronization
@_spi(TestSupport) import Tailscale
import TailscaleAsyncHTTPClient
import TailscaleHummingbird
import TailscaleServiceLifecycle
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("HTTP application lifecycle composition", .timeLimit(.minutes(1)))
struct ServerCompositionTests {
	@Test("Enrolled node is not listener readiness; multiple clients share its proxy and counter")
	func sharedClients() async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				let listening = ListeningSignal()
				defer { listening.finish() }
				var application = try Application(
					responder: ExampleHTTPFixture.routes().router().buildResponder(),
					server: .tailscale(node: node, at: address, onListening: listening.callback),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "shared-clients")
				)
				let proxy = ProxyService(node: node)
				application.addServices(proxy)
				let requests = ClosureService {
					let endpoint = try await listening.next()
					try await ExampleHTTPClients.run(endpoint: endpoint, proxy: proxy, on: loops, firstCount: 0)
					// Client cleanup leaves the independently owned server/node usable.
					let reply = try await ExampleHTTPFixture.request(
						node: node,
						endpoint: endpoint,
						path: "/index.html"
					)
					#expect(reply.status == 200)
				}
				try await ServiceGroup.runUntilComplete(services: [application, requests])
				await #expect(throws: SocketScopeError<Never>.operation(.connectionReset)) {
					try await node.withTCPConnection(to: address) { _ in }
				}
				try await node.withTCPListener(at: address) { _ in }
				#expect(try await loops.next().submit { 42 }.get() == 42)
			}
		}
	}

	@Test(
		"Cancellation, or graceful shutdown without a drain, cancels and joins an active response",
		arguments: [false, true]
	)
	func cancelActiveResponse(graceful: Bool) async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				let (started, start) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				let (finished, finish) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { start.finish(); finish.finish() }
				let router = try ExampleHTTPFixture.routes().router()
				router.get("/pending") { _, _ in
					Response(
						status: .ok,
						body: .init(contentLength: 1) { _ in
							let (wait, hold) = AsyncStream<Void>.makeStream()
							defer { hold.finish(); finish.yield(()) }
							start.yield(())
							for await _ in wait {}
							try Task.checkCancellation()
						}
					)
				}
				let listening = ListeningSignal()
				defer { listening.finish() }
				let application = try Application(
					router: router,
					server: .tailscale(node: node, at: address, onListening: listening.callback),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "cancel-active-response")
				)
				let group = ServiceGroup(
					configuration: .init(services: [application], logger: Logger(label: "cancel-active-response"))
				)
				let (stop, stopping) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { stopping.finish() }
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					defer { tasks.cancelAll() }
					tasks.addTask {
						// Its own task group, so cancellation reaches only the application.
						try await withThrowingTaskGroup(of: Void.self) { application in
							application.addTask { try await group.run() }
							application.addTask { for await _ in stop { break } }
							// The application ends after graceful shutdown, or the stop
							// signal arrives first; either way cancel the other task.
							try await application.next()
							application.cancelAll()
							try await application.waitForAll()
						}
					}
					#expect(try await listening.next() == address)
					tasks.addTask {
						// Shutdown cancels the pending response. Its head may or may not
						// have reached TCP before cancellation, so the client sees either
						// the head and EOF, or EOF alone; never a body or a second head.
						let bytes = try await node.withTCPConnection(to: address) { stream in
							try await stream.writeAll(
								Array(
									"GET /pending HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n".utf8
								)
							)
							var bytes: [UInt8] = []
							while let chunk = try await stream.receive() { bytes.append(contentsOf: chunk) }
							return bytes
						}
						let text = String(decoding: bytes, as: UTF8.self)
						#expect(bytes.isEmpty || (text.hasPrefix("HTTP/1.1 200") && text.hasSuffix("\r\n\r\n")))
						#expect(text.ranges(of: "HTTP/1.1 ").count <= 1)
					}
					var iterator = started.makeAsyncIterator()
					_ = try #require(await iterator.next())
					if graceful {
						await group.triggerGracefulShutdown()
					} else {
						stopping.yield(())
					}
					var completion = finished.makeAsyncIterator()
					_ = try #require(await completion.next())
					try await tasks.waitForAll()
				}
				try await node.withTCPListener(at: address) { _ in }
			}
		}
	}

	@Test("Shutdown or cancellation before the node is online never binds", arguments: [false, true])
	func stopBeforeStartup(cancel: Bool) async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			// The node never runs, so its addresses never become known.
			let node = try TailscaleNode()
			let bound = Mutex(false)
			let application = try Application(
				router: ExampleHTTPFixture.routes().router(),
				server: .tailscale(node: node, port: 8100, onListening: { _ in bound.withLock { $0 = true } }),
				eventLoopGroupProvider: .shared(loops),
				logger: Logger(label: "stop-before-startup")
			)
			let group = ServiceGroup(
				configuration: .init(services: [application], logger: Logger(label: "stop-before-startup"))
			)
			try await withThrowingTaskGroup(of: Void.self) { tasks in
				tasks.addTask { try await group.run() }
				await Task.yield()
				if cancel { tasks.cancelAll() } else { await group.triggerGracefulShutdown() }
				try await tasks.waitForAll()
			}
			#expect(!bound.withLock { $0 })
		}
	}

	@Test("Rejected endpoint fails the application and preserves the node")
	func failedBinding() async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				try await node.withTCPListener(at: address) { _ in
					let application = try Application(
						router: ExampleHTTPFixture.routes().router(),
						server: .tailscale(
							node: node,
							at: .init(address: address.address, port: 0),
							onListening: { _ in Issue.record("Rejected endpoint was published") }
						),
						eventLoopGroupProvider: .shared(loops),
						logger: Logger(label: "failed-binding")
					)
					await #expect(throws: (any Error).self) { try await application.run() }
				}
				try await node.withTCPListener(at: address) { _ in }
			}
		}
	}

	@Test(
		"Graceful shutdown with a timeout lets an in-flight response finish; one that outlasts it is cancelled",
		arguments: [false, true]
	)
	func drainInFlightResponse(timesOut: Bool) async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				let (started, start) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				let (release, releasing) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { start.finish(); releasing.finish() }
				let router = try ExampleHTTPFixture.routes().router()
				router.get("/pending") { _, _ in
					Response(
						status: .ok,
						body: .init(contentLength: 4) { writer in
							start.yield(())
							for await _ in release { break }
							try Task.checkCancellation()
							try await writer.write(ByteBuffer(string: "done"))
							try await writer.finish(nil)
						}
					)
				}
				let listening = ListeningSignal()
				defer { listening.finish() }
				let application = try Application(
					router: router,
					server: .tailscale(
						node: node,
						at: address,
						gracefulShutdownTimeout: timesOut ? .milliseconds(200) : .seconds(30),
						onListening: listening.callback
					),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "drain-test")
				)
				let group = ServiceGroup(
					configuration: .init(services: [application], logger: Logger(label: "drain-test"))
				)
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					defer { tasks.cancelAll() }
					tasks.addTask { try await group.run() }
					#expect(try await listening.next() == address)
					tasks.addTask {
						let bytes = try await node.withTCPConnection(to: address) { stream in
							try await stream.writeAll(
								Array("GET /pending HTTP/1.1\r\nHost: example.test\r\n\r\n".utf8)
							)
							var bytes: [UInt8] = []
							while let chunk = try await stream.receive() { bytes.append(contentsOf: chunk) }
							return bytes
						}
						let text = String(decoding: bytes, as: UTF8.self)
						// Drained: the whole response, then the server closes the
						// keep-alive connection. Timed out: never the body.
						#expect(text.hasSuffix("done") != timesOut, "\(text)")
					}
					var iterator = started.makeAsyncIterator()
					_ = try #require(await iterator.next())
					await group.triggerGracefulShutdown()
					if !timesOut {
						// The listener keeps accepting during the drain, but a new
						// connection is closed without a response.
						let late = try await ExampleHTTPFixture.receive(
							node: node,
							endpoint: address,
							request: "GET /index.html HTTP/1.1\r\nHost: example.test\r\n\r\n"
						)
						#expect(late.isEmpty, "\(String(decoding: late, as: UTF8.self))")
						releasing.yield(())
					}
					try await tasks.waitForAll()
				}
				try await node.withTCPListener(at: address) { _ in }
			}
		}
	}

	@Test("Application services start before the server and stop after it; processes run before listening")
	func serviceOrdering() async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				let events = EventLog()
				let listening = ListeningSignal()
				defer { listening.finish() }
				var application = try Application(
					router: ExampleHTTPFixture.routes().router(),
					server: .tailscale(
						node: node,
						at: address,
						onListening: { endpoint in
							events.append("listening")
							await listening.callback(endpoint)
						}
					),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "service-ordering")
				)
				application.addServices(
					ClosureService {
						events.append("service started")
						try? await gracefulShutdown()
						// The server stopped first, so its listener is released.
						try await node.withTCPListener(at: address) { _ in }
						events.append("service stopped")
					}
				)
				application.beforeServerStarts { events.append("before server") }
				let group = ServiceGroup(
					configuration: .init(services: [application], logger: Logger(label: "service-ordering"))
				)
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					defer { tasks.cancelAll() }
					tasks.addTask { try await group.run() }
					_ = try await listening.next()
					let reply = try await ExampleHTTPFixture.request(node: node, endpoint: address, path: "/index.html")
					#expect(reply.status == 200)
					await group.triggerGracefulShutdown()
					try await tasks.waitForAll()
				}
				let recorded = events.entries
				#expect(recorded.last == "service stopped")
				#expect(recorded.firstIndex(of: "before server")! < recorded.firstIndex(of: "listening")!)
				#expect(recorded.contains("service started"))
			}
		}
	}

	@Test("A port binds every tailnet address of the node once it is online")
	func portBinding() async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let listening = ListeningSignal()
				let application = try Application(
					router: ExampleHTTPFixture.routes().router(),
					server: .tailscale(node: node, port: 8100, onListening: listening.callback),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "port-binding")
				)
				try await ApplicationFixture.run(application, listening: listening) { first throws(any Error) in
					let second = try await listening.next()
					let expected = try await Set([node.ipv4Address(), node.ipv6Address()])
					#expect(Set([first.address, second.address]) == expected)
					for endpoint in [first, second] {
						#expect(endpoint.port == 8100)
						let reply = try await ExampleHTTPFixture.request(
							node: node,
							endpoint: endpoint,
							path: "/index.html"
						)
						#expect(reply.status == 200)
					}
				}
			}
		}
	}
}

/// Records lifecycle events from several tasks in order.
private final class EventLog: Sendable {
	private let storage = Mutex<[String]>([])

	func append(_ event: String) {
		storage.withLock { $0.append(event) }
	}

	var entries: [String] {
		storage.withLock { $0 }
	}
}
