// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import NIOCore
import NIOPosix
import NIOSSL
@_spi(AdapterSupport) import TailscaleHTTPS
@testable import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Configured Hummingbird TLS", .timeLimit(.minutes(1)))
struct ConfiguredTLSTests {
	@Test(
		"TLS over userspace TCP retains trust and hostname validation",
		arguments: ["trusted", "peer-first", "large", "wrong-host", "untrusted"]
	)
	func configuredTLS(mode: String) async throws(any Error) {
		let trusted = mode == "trusted" || mode == "peer-first" || mode == "large"
		let cert = try NIOSSLCertificate(bytes: Array(TLSFixtures.certificate.utf8), format: .pem)
		let key = try NIOSSLPrivateKey(bytes: Array(TLSFixtures.privateKey.utf8), format: .pem)
		let config = TLSConfiguration.makeServerConfiguration(
			certificateChain: [.certificate(cert)],
			privateKey: .privateKey(key)
		)
		let expectedBody = mode == "large" ? String(repeating: "x", count: 1_048_576) : "encrypted route"
		let router = Router(context: PeerRequestContext.self)
		router.get("/") { _, context in
			#expect(context.remoteAddress?.ipAddress == "100.64.0.1")
			return expectedBody
		}
		let handler = try HTTPConnectionHandler(
			responder: router.buildResponder(),
			transportSecurity: .custom(config)
		)
		var clientConfig = TLSConfiguration.makeClientConfiguration()
		if mode != "untrusted" {
			let ca = try NIOSSLCertificate(bytes: Array(TLSFixtures.ca.utf8), format: .pem)
			clientConfig.trustRoots = .certificates([ca])
		}
		let clientTLS = try NIOSSLContext(configuration: clientConfig)
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeConnectionFixture.withPair { stream, loop in
				do {
					try await handler.handle(stream: stream, on: loop)
				} catch {
					// A rejected TLS peer may reset TCP while the server sends its alert.
					if trusted { throw error }
				}
			} client: { stream in
				do {
					try await TCPChannelBridge().withChannel(
						stream: stream,
						on: loops.next(),
						setup: { channel in
							channel.eventLoop.makeCompletedFuture {
								let drain = TLSShutdownDrain(eventLoop: channel.eventLoop)
								try channel.pipeline.syncOperations.addHandler(drain)
								try channel.pipeline.syncOperations.addHandler(
									NIOSSLClientHandler(
										context: clientTLS,
										serverHostname: mode == "wrong-host" ? "wrong.invalid" : "localhost"
									)
								)
								try channel.pipeline.syncOperations.addHandler(TLSShutdownObserver(drain: drain))
								return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
									wrappingChannelSynchronously: channel,
									configuration: .init(isOutboundHalfClosureEnabled: mode == "peer-first")
								)
							}
						},
						body: { connection in
							try await connection.executeThenClose { inbound, outbound in
								try await outbound.write(
									ByteBuffer(
										string: "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
									)
								)
								try await connection.channel.flushAndWaitForWrites()
								if mode == "peer-first" { try await connection.channel.close(mode: .output).get() }
								var response = ""
								for try await bytes in inbound {
									response += String(decoding: bytes.readableBytesView, as: UTF8.self)
								}
								#expect(trusted)
								#expect(response.hasPrefix("HTTP/1.1 200 OK"))
								#expect(response.hasSuffix(expectedBody))
							}
						}
					)
					#expect(trusted)
				} catch {
					if trusted { throw error }
					guard let failure = error as? ChannelBridgeFailure else { throw error }
					switch failure {
					case .application(let cause), .transport(let cause):
						#expect(cause is NIOSSLError || cause is NIOSSLExtraError)
					default: Issue.record("Expected TLS verification failure, got \(failure)")
					}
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
