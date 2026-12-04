// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import NIOCore
import NIOPosix
import NIOSSL
@_spi(TestSupport) import Tailscale
@_spi(AdapterSupport) import TailscaleHTTPS
@testable import TailscaleHummingbird
@testable @_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("TLS cancellation", .timeLimit(.minutes(1)))
struct TLSCancellationTests {
	@Test("Cancellation joins a TLS handshake or stalled response", arguments: [false, true])
	func cancellation(streaming: Bool) async throws(any Error) {
		let cert = try NIOSSLCertificate(bytes: Array(TLSFixtures.certificate.utf8), format: .pem)
		let key = try NIOSSLPrivateKey(bytes: Array(TLSFixtures.privateKey.utf8), format: .pem)
		let config = TLSConfiguration.makeServerConfiguration(
			certificateChain: [.certificate(cert)],
			privateKey: .privateKey(key)
		)
		var clientConfig = TLSConfiguration.makeClientConfiguration()
		clientConfig.trustRoots = try .certificates([
			NIOSSLCertificate(bytes: Array(TLSFixtures.ca.utf8), format: .pem)
		]
		)
		let clientTLS = try NIOSSLContext(configuration: clientConfig)
		let router = Router(context: PeerRequestContext.self)
		router.get("/") { _, _ in
			Response(
				status: .ok,
				body: .init(contentLength: 4_194_304) { writer in
					for _ in 0..<256 { try await writer.write(ByteBuffer(repeating: 42, count: 16_384)) }
					try await writer.finish(nil)
				}
			)
		}
		let handler = try HTTPConnectionHandler(
			responder: router.buildResponder(),
			transportSecurity: .custom(config)
		)
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8096)
				try await node.withTCPListener(at: endpoint) { listener in
					let acceptor = listener.acceptor
					let (ready, readySignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
					let (configured, signal) = AsyncStream<any Channel>.makeStream(
						bufferingPolicy: .bufferingNewest(1)
					)
					defer { readySignal.finish(); signal.finish() }
					try await withThrowingTaskGroup(of: Void.self) { group in
						defer { group.cancelAll() }
						group.addTask {
							do {
								try await acceptor.withConnection { stream in
									try await TCPChannelBridge(limits: .init(pendingWriteBytes: 65_536))
										.withChannel(
											stream: stream,
											on: loops.next(),
											setup: { channel in
												handler.setup(channel: channel).map { value in
													signal.yield(channel)
													return value
												}
											},
											body: { await handler.http.handle(value: $0, logger: handler.logger) }
										)
								}
							} catch {
								if !Task.isCancelled { throw error }
							}
						}
						group.addTask {
							do {
								try await node.withTCPConnection(to: endpoint) { stream in
									let (hold, finish) = AsyncStream<Void>.makeStream(
										bufferingPolicy: .bufferingNewest(1)
									)
									defer { finish.finish() }
									if streaming {
										try await TCPChannelBridge().withChannel(
											stream: stream,
											on: loops.next(),
											setup: { channel in
												channel.eventLoop.makeCompletedFuture {
													try channel.pipeline.syncOperations.addHandler(
														NIOSSLClientHandler(
															context: clientTLS,
															serverHostname: "localhost"
														)
													)
													return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
														wrappingChannelSynchronously: channel
													)
												}
											},
											body: { connection in
												try await connection.executeThenClose { inbound, outbound in
													try await outbound.write(
														ByteBuffer(
															string: "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
														)
													)
													var iterator = inbound.makeAsyncIterator()
													#expect(try await iterator.next() != nil)
													readySignal.yield(())
													for await _ in hold {}
												}
											}
										)
									} else {
										try await stream.writeAll([22, 3, 3])
										readySignal.yield(())
										for await _ in hold {}
									}
								}
							} catch {
								if !Task.isCancelled { throw error }
							}
						}
						var readiness = ready.makeAsyncIterator()
						#expect(await readiness.next() != nil)
						var channels = configured.makeAsyncIterator()
						let channel = try #require(await channels.next()) as! StreamChannel
						if streaming {
							while try await channel.eventLoop.submit({ channel.state.value.inFlight == nil }).get() {
								await Task.yield()
							}
						}
						group.cancelAll()
						try await group.waitForAll()
						#expect(!channel.isActive)
					}
				}
				try await node.withTCPListener(at: endpoint) { _ in }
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
