// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOPosix
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

// Project-authored transport regressions. The pinned Axum adapter has no unit
// tests; its no_run example serves an ordinary GET / with "Hello world!".
@Suite("Real TCP bridge", .timeLimit(.minutes(1)))
struct TCPBridgeTests {
	@Test("axum.rs example route over userspace TCP; buffered request before FIN", arguments: [false, true])
	func route(ipv6: Bool) async throws(any Error) {
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let address = if ipv6 { try await node.ipv6Address() } else { try await node.ipv4Address() }
				let endpoint = SocketEndpoint(address: address, port: 8080)
				let router = Router(context: PeerRequestContext.self)
				router.get("/") { _, context in
					#expect(context.remoteAddress?.ipAddress == address.description)
					#expect(context.localAddress?.port == 8080)
					#expect(context.remoteAddress?.port != 8080)
					return "Hello world!"
				}
				let responder = router.buildResponder()
				let logger = Logger(label: "tcp-bridge-proof")
				let http = try HTTPConnectionHandler(responder: responder, logger: logger)
				try await node.withTCPListener(at: endpoint) { listener in
					let acceptor = listener.acceptor
					async let server: Void = acceptor.withConnection { stream in
						try await http.handle(stream: stream, on: loops.next())
					}
					try await node.withTCPConnection(to: endpoint) { stream throws(NodeError) in
						try await stream.writeAll(Array("GET / HTTP/1.1\r\nHost: proof.ts.net\r\n\r\n".utf8))
						try await stream.finishSending()
						var response: [UInt8] = []
						while let bytes = try await stream.receive(maximumLength: 7) {
							response.append(contentsOf: bytes)
						}
						let text = String(decoding: response, as: UTF8.self)
						#expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
						#expect(text.hasSuffix("Hello world!"))
					}
					try await server
				}
				// The bridge owns neither the node nor its listener. Rebinding and a
				// sibling UDP socket remain usable after the HTTP connection ends.
				try await node.withTCPListener(at: endpoint) { _ in }
				try await node.withUDPSocket(at: endpoint) { socket throws(NodeError) in
					try await socket.send([42], to: endpoint)
					#expect(try await socket.receive().payload == [42])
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
		try await loops.shutdownGracefully()
	}
}
