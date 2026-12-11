// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import AsyncHTTPClient
import Hummingbird
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import ServiceLifecycle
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
				let handler = try HTTPConnectionHandler(
					responder: ExampleHTTPFixture.routes().router().buildResponder()
				)
				let server = HTTPServerService(
					node: node,
					server: HTTPServer(at: address, handler: handler),
					on: loops
				)
				let proxy = ProxyService(node: node)
				let requests = ClosureService {
					let endpoint = try await server.endpoint
					try await ExampleHTTPClients.run(endpoint: endpoint, proxy: proxy, on: loops, firstCount: 0)
					// Client cleanup leaves the independently owned server/node usable.
					let reply = try await ExampleHTTPFixture.request(
						node: node,
						endpoint: endpoint,
						path: "/index.html"
					)
					#expect(reply.status == 200)
				}
				try await ServiceGroup.runUntilComplete(services: [proxy, server, requests])
				await #expect(throws: LifecycleError.stopped) { try await server.endpoint }
				await #expect(throws: SocketScopeError<Never>.operation(.connectionReset)) {
					try await node.withTCPConnection(to: address) { _ in }
				}
				try await node.withTCPListener(at: address) { _ in }
				#expect(try await loops.next().submit { 42 }.get() == 42)
			}
		}
	}

	@Test("Explicit shutdown cancels and joins an active response; duplicate ownership leaves it running")
	func cancelActiveResponse() async throws(any Error) {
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
				let handler = try HTTPConnectionHandler(responder: router.buildResponder())
				let server = HTTPServerService(
					node: node,
					server: HTTPServer(at: address, handler: handler),
					on: loops
				)
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					defer { tasks.cancelAll() }
					tasks.addTask { try await server.run() }
					_ = try await server.endpoint
					await #expect(throws: LifecycleError.alreadyStarted) { try await server.run() }
					#expect(try await server.endpoint == address)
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
					await server.shutdown()
					var completion = finished.makeAsyncIterator()
					_ = try #require(await completion.next())
					await #expect(throws: LifecycleError.stopped) { try await server.endpoint }
					try await tasks.waitForAll()
				}
				try await node.withTCPListener(at: address) { _ in }
			}
		}
	}

	@Test("Shutdown or cancellation before startup prevents listener publication", arguments: [false, true])
	func stopBeforeStartup(cancel: Bool) async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			let node = try TailscaleNode()
			let endpoint = try SocketEndpoint(address: IPAddress("100.64.0.1"), port: 8100)
			let handler = try HTTPConnectionHandler(
				responder: ExampleHTTPFixture.routes().router().buildResponder()
			)
			let server = HTTPServerService(
				node: node,
				server: HTTPServer(at: endpoint, handler: handler),
				on: loops
			)
			if cancel {
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					tasks.cancelAll()
					tasks.addTask { try await server.run() }
					try await tasks.waitForAll()
				}
			} else {
				await server.shutdown()
				await #expect(throws: LifecycleError.stopped) { try await server.run() }
			}
			await #expect(throws: LifecycleError.stopped) { try await server.endpoint }
		}
	}

	@Test("Rejected endpoint wakes readiness waiters and preserves the node")
	func failedBinding() async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = try await SocketEndpoint(address: node.ipv4Address(), port: 8100)
				let handler = try HTTPConnectionHandler(
					responder: ExampleHTTPFixture.routes().router().buildResponder()
				)
				try await node.withTCPListener(at: address) { _ in
					let server = HTTPServerService(
						node: node,
						server: HTTPServer(at: .init(address: address.address, port: 0), handler: handler),
						on: loops
					)
					await #expect(throws: (any Error).self) {
						try await ServiceGroup.runUntilComplete(services: [
							server, ClosureService { _ = try await server.endpoint },
						])
					}
					await #expect(throws: (any Error).self) { try await server.endpoint }
					await server.shutdown()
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
				let handler = try HTTPConnectionHandler(responder: router.buildResponder())
				let server = HTTPServerService(
					node: node,
					server: HTTPServer(at: address, handler: handler),
					on: loops,
					gracefulShutdownTimeout: timesOut ? .milliseconds(200) : .seconds(30)
				)
				let group = ServiceGroup(
					configuration: .init(services: [server], logger: Logger(label: "drain-test"))
				)
				try await withThrowingTaskGroup(of: Void.self) { tasks in
					defer { tasks.cancelAll() }
					tasks.addTask { try await group.run() }
					_ = try await server.endpoint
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
						// The listener keeps running until the response finishes.
						try await Task.sleep(for: .milliseconds(100))
						#expect(try await server.endpoint == address)
						releasing.yield(())
					}
					try await tasks.waitForAll()
				}
				await #expect(throws: LifecycleError.stopped) { try await server.endpoint }
				try await node.withTCPListener(at: address) { _ in }
			}
		}
	}
}
