// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Logging
public import NIOCore
@_spi(AdapterSupport) public import Tailscale
@_spi(AdapterSupport) import TailscaleHTTPS
@_spi(AdapterSupport) import TailscaleNIO

/// A bounded HTTP listener on an independently running Tailscale node.
/// Cancellation closes and joins accepted connections before releasing the
/// listener. The supplied node and event-loop group remain caller-owned.
public struct HTTPServer: Sendable {
	public let endpoint: SocketEndpoint
	public let maximumConnections: Int
	public let handler: HTTPConnectionHandler

	public init(
		at endpoint: SocketEndpoint,
		handler: HTTPConnectionHandler,
		maximumConnections: Int = 64
	) {
		precondition(maximumConnections > 0)
		self.endpoint = endpoint
		self.handler = handler
		self.maximumConnections = maximumConnections
	}

	/// Runs until cancellation or a listener failure. With a managed certificate it
	/// first waits for the certificate, so early connections are not refused; a
	/// certificate failure is thrown as the body failure. The readiness callback runs
	/// after binding. Connection failures are logged and isolated; listener errors
	/// propagate to the service owner instead of retrying a failed accept forever.
	public func run(
		node: TailscaleNode,
		on eventLoopGroup: any EventLoopGroup,
		onListening: @Sendable (SocketEndpoint) async -> Void = { _ in }
	) async throws(SocketScopeError<any Error>) {
		try await run(node: node, on: eventLoopGroup, drain: nil, onListening: onListening)
	}

	func run(
		node: TailscaleNode,
		on eventLoopGroup: any EventLoopGroup,
		drain: ConnectionDrain?,
		onListening: @Sendable (SocketEndpoint) async -> Void
	) async throws(SocketScopeError<any Error>) {
		if let certificate = handler.managedCertificate {
			do { try await certificate.ready() } catch { throw .body(error) }
		}
		// Listens again after a node restart closes the listener.
		try await node.withTCPListenerAcrossRestarts(at: endpoint) { listener in
			let boundEndpoint = listener.localEndpoint
			try await listener.acceptor.serveConnections(
				workers: maximumConnections,
				onStarted: { await onListening(boundEndpoint) },
				onConnectionFailure: { failure in
					handler.logger.debug("Connection ended", metadata: ["error": "\(failure)"])
				},
				onCleanupFailure: { failure, cleanup in
					handler.logger.info(
						"Connection cleanup failed",
						metadata: ["error": "\(failure)", "cleanup": "\(cleanup)"]
					)
				},
				connection: { stream throws(ChannelBridgeFailure) in
					try await handler.handle(stream: stream, on: eventLoopGroup.next(), drain: drain)
				}
			)
		}
	}
}
