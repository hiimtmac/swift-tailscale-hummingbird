// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import HummingbirdCore
public import NIOCore
public import NIOSSL
@_spi(AdapterSupport) public import Tailscale
@_spi(AdapterSupport) public import TailscaleHTTPS
@_spi(AdapterSupport) public import TailscaleNIO

extension HTTPServerBuilder {
	/// Serves an `Application` over HTTP/1.1 on every tailnet address of
	/// `node` at `port`, instead of an operating-system socket. The addresses
	/// are read when the server starts, after the application's own services,
	/// so the node can be one of them.
	///
	/// ```swift
	/// var app = Application(router: router, server: try .tailscale(node: node, port: 80))
	/// app.addServices(NodeService(node))
	/// try await app.runService()
	/// ```
	///
	/// - Parameters:
	///   - node: The node whose TCP stack accepts connections. The server
	///     neither starts nor stops it.
	///   - port: The port on each of the node's tailnet addresses.
	///   - transportSecurity: Plaintext, a running `ManagedCertificate` (the
	///     server waits for its first certificate before listening) or a
	///     NIOSSL server configuration.
	///   - configuration: Hummingbird's HTTP/1.1 settings. A connection with no
	///     request in progress for `idleTimeout` is closed, so idle or slow
	///     peers cannot hold every connection slot.
	///   - maximumConnections: Connections served at once; further peers wait
	///     in the node's bounded listener backlog.
	///   - limits: Per-connection transport buffering.
	///   - gracefulShutdownTimeout: `nil` cancels accepted requests at once on
	///     graceful shutdown. A duration lets in-flight responses finish first:
	///     idle keep-alive connections close at once, busy ones after their
	///     current response, and connections still open when it ends are
	///     cancelled. Connections accepted during the drain close without a
	///     response.
	///   - onListening: Called with each bound endpoint, again after a node
	///     restart rebinds it. It replaces `Application`'s `onServerRunning`,
	///     which is not called because there is no listening channel.
	/// - Throws: ``TailnetServerConfigurationError/tls(_:)`` when NIOSSL
	///   rejects a custom configuration.
	public static func tailscale(
		node: TailscaleNode,
		port: UInt16,
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext,
		configuration: HTTP1Channel.Configuration = .init(idleTimeout: .seconds(60)),
		maximumConnections: Int = 64,
		limits: TCPChannelBridge.Limits = .init(pendingWriteBytes: 65_536),
		gracefulShutdownTimeout: Duration? = nil,
		onListening: @escaping @Sendable (SocketEndpoint) async -> Void = { _ in }
	) throws(TailnetServerConfigurationError) -> HTTPServerBuilder {
		try tailscale(
			listener: .init(
				node: node,
				binding: .port(port),
				maximumConnections: maximumConnections,
				gracefulShutdownTimeout: gracefulShutdownTimeout,
				onListening: onListening
			),
			transportSecurity: transportSecurity,
			configuration: configuration,
			limits: limits
		)
	}

	/// Serves an `Application` over HTTP/1.1 on one tailnet endpoint of
	/// `node`. Port 0 selects a free port, reported to `onListening`. The
	/// other parameters are those of ``tailscale(node:port:transportSecurity:configuration:maximumConnections:limits:gracefulShutdownTimeout:onListening:)``.
	public static func tailscale(
		node: TailscaleNode,
		at endpoint: SocketEndpoint,
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext,
		configuration: HTTP1Channel.Configuration = .init(idleTimeout: .seconds(60)),
		maximumConnections: Int = 64,
		limits: TCPChannelBridge.Limits = .init(pendingWriteBytes: 65_536),
		gracefulShutdownTimeout: Duration? = nil,
		onListening: @escaping @Sendable (SocketEndpoint) async -> Void = { _ in }
	) throws(TailnetServerConfigurationError) -> HTTPServerBuilder {
		try tailscale(
			listener: .init(
				node: node,
				binding: .endpoint(endpoint),
				maximumConnections: maximumConnections,
				gracefulShutdownTimeout: gracefulShutdownTimeout,
				onListening: onListening
			),
			transportSecurity: transportSecurity,
			configuration: configuration,
			limits: limits
		)
	}

	private static func tailscale(
		listener: TailnetHTTPServer.Listener,
		transportSecurity: TransportSecurity<TLSConfiguration>,
		configuration: HTTP1Channel.Configuration,
		limits: TCPChannelBridge.Limits
	) throws(TailnetServerConfigurationError) -> HTTPServerBuilder {
		precondition(listener.maximumConnections > 0)
		if let timeout = listener.gracefulShutdownTimeout { precondition(timeout >= .zero) }
		let security: TailnetHTTPChannel.Security
		switch transportSecurity {
		case .plaintext:
			security = .plaintext
		case .managed(let certificate):
			security = .managed(certificate)
		case .custom(let tls):
			do { security = .custom(try NIOSSLContext(configuration: tls)) } catch { throw .tls(error) }
		}
		let bridge = TCPChannelBridge(limits: limits)
		return HTTPServerBuilder { responder in
			TailnetHTTPChannel(
				http: HTTP1Channel(responder: responder, configuration: configuration),
				security: security,
				bridge: bridge,
				listener: listener
			)
		}
	}
}
