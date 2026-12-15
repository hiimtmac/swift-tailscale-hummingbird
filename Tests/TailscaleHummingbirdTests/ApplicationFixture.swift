// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import Logging
import NIOCore
import NIOPosix
import NIOSSL
@_spi(TestSupport) import Tailscale
import TailscaleHTTPS
import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

/// Reports the endpoints a tailnet `Application` server binds.
struct ListeningSignal: Sendable {
	private let stream: AsyncStream<SocketEndpoint>
	private let continuation: AsyncStream<SocketEndpoint>.Continuation

	init() {
		(stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
	}

	var callback: @Sendable (SocketEndpoint) async -> Void {
		{ [continuation] in continuation.yield($0) }
	}

	func next() async throws(any Error) -> SocketEndpoint {
		var iterator = stream.makeAsyncIterator()
		return try #require(await iterator.next())
	}

	func finish() {
		continuation.finish()
	}
}

/// Runs Hummingbird `Application`s with the adapter's server on a loopback node.
enum ApplicationFixture {
	/// Runs `application` until `body` returns, then cancels it and expects it
	/// to return cleanly. `body` receives the first bound endpoint.
	static func run<App: ApplicationProtocol>(
		_ application: App,
		listening: ListeningSignal,
		body: (SocketEndpoint) async throws(any Error) -> Void
	) async throws(any Error) {
		try await withThrowingTaskGroup(of: Void.self) { group in
			defer { group.cancelAll(); listening.finish() }
			group.addTask { try await application.run() }
			let endpoint = try await listening.next()
			try await body(endpoint)
			group.cancelAll()
			try await group.waitForAll()
		}
	}

	/// One `Application` serving `responder` on a fresh loopback node at
	/// `100.64.0.1:8090` (or the node's IPv6 address). `body` gets the node and
	/// the bound endpoint, then the application is cancelled.
	static func withApplication<Responder: HTTPResponder>(
		responder: Responder,
		ipv6: Bool = false,
		port: UInt16 = 8090,
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext,
		maximumConnections: Int = 64,
		limits: TCPChannelBridge.Limits = .init(pendingWriteBytes: 65_536),
		logger: Logger = Logger(label: "application-fixture"),
		body: @Sendable (TailscaleNode, SocketEndpoint) async throws(any Error) -> Void
	) async throws(any Error) where Responder.Context: InitializableFromSource<ApplicationRequestContextSource> {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let address = if ipv6 { try await node.ipv6Address() } else { try await node.ipv4Address() }
				let listening = ListeningSignal()
				let application = try Application(
					responder: responder,
					server: .tailscale(
						node: node,
						at: SocketEndpoint(address: address, port: port),
						transportSecurity: transportSecurity,
						maximumConnections: maximumConnections,
						limits: limits,
						onListening: listening.callback
					),
					eventLoopGroupProvider: .shared(loops),
					logger: logger
				)
				try await run(application, listening: listening) { endpoint throws(any Error) in
					try await body(node, endpoint)
				}
			}
		}
	}

	/// One client connection to `responder` served by an `Application`, as
	/// `BridgeConnectionFixture.withPair` does for a single stream.
	static func withConnection<Responder: HTTPResponder>(
		responder: Responder,
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext,
		logger: Logger = Logger(label: "application-fixture"),
		client: @Sendable (borrowing TCPStream) async throws(any Error) -> Void
	) async throws(any Error) where Responder.Context: InitializableFromSource<ApplicationRequestContextSource> {
		try await withApplication(
			responder: responder,
			transportSecurity: transportSecurity,
			logger: logger
		) { node, endpoint throws(any Error) in
			try await node.withTCPConnection(to: endpoint, body: client)
		}
	}
}
