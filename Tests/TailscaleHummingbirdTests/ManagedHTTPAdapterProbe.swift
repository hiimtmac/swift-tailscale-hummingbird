// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import NIOCore
import NIOPosix
import NIOSSL
@_spi(AdapterSupport) import TailscaleHTTPS
import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

struct ManagedHTTPAdapterProbe: Sendable {
	let handler: HTTPConnectionHandler

	init(manager: ManagedCertificate) throws(any Error) {
		let router = Router()
		router.get("/") { _, _ in "managed HTTPS" }
		self.handler = try HTTPConnectionHandler(
			responder: router.buildResponder(),
			transportSecurity: .managed(manager)
		)
	}

	func verify(root: NIOSSLCertificate) async throws(any Error) {
		var configuration = TLSConfiguration.makeClientConfiguration()
		configuration.trustRoots = .certificates([root])
		let context = try NIOSSLContext(configuration: configuration)
		try await BridgeConnectionFixture.withPair { stream, loop in
			try await handler.handle(stream: stream, on: loop)
		} client: { stream in
			try await TCPChannelBridge().withChannel(
				stream: stream,
				on: MultiThreadedEventLoopGroup.singleton.next(),
				setup: { channel in
					channel.eventLoop.makeCompletedFuture {
						let drain = TLSShutdownDrain(eventLoop: channel.eventLoop)
						try channel.pipeline.syncOperations.addHandlers(
							drain,
							NIOSSLClientHandler(context: context, serverHostname: "node.ts.net"),
							TLSShutdownObserver(drain: drain)
						)
						return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
					}
				},
				body: { connection in
					try await connection.executeThenClose { inbound, outbound in
						try await outbound.write(
							ByteBuffer(string: "GET / HTTP/1.1\r\nHost: node.ts.net\r\nConnection: close\r\n\r\n")
						)
						try await connection.channel.flushAndWaitForWrites()
						var response = ""
						for try await bytes in inbound {
							response += String(decoding: bytes.readableBytesView, as: UTF8.self)
						}
						#expect(response.hasPrefix("HTTP/1.1 200 OK"))
						#expect(response.hasSuffix("managed HTTPS"))
					}
				}
			)
		}
	}
}
