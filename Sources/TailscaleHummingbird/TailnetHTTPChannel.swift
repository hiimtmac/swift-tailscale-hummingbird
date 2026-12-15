// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import HummingbirdCore
import Logging
import NIOCore
import NIOSSL
import ServiceLifecycle
@_spi(AdapterSupport) import Tailscale
@_spi(AdapterSupport) import TailscaleHTTPS
@_spi(AdapterSupport) import TailscaleNIO

/// Hummingbird's HTTP/1.1 child channel on tailnet streams. `Application`
/// supplies the responder; this type adds TLS below the HTTP pipeline and
/// replaces Hummingbird's TCP server with a tailnet listener.
struct TailnetHTTPChannel: ServerChildChannel {
	typealias Value = HTTP1Channel.Value

	enum Security: Sendable {
		case plaintext
		case custom(NIOSSLContext)
		case managed(ManagedCertificate)
	}

	let http: HTTP1Channel
	let security: Security
	let bridge: TCPChannelBridge
	let listener: TailnetHTTPServer.Listener

	var managedCertificate: ManagedCertificate? {
		if case .managed(let certificate) = security { certificate } else { nil }
	}

	func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Value> {
		let context: NIOSSLContext
		switch security {
		case .plaintext:
			return http.setup(channel: channel, logger: logger)
		case .custom(let custom):
			context = custom
		case .managed(let certificate):
			do {
				context = try certificate.context(http2: false)
			} catch {
				return channel.eventLoop.makeFailedFuture(error)
			}
		}
		return channel.eventLoop.makeCompletedFuture {
			try channel.pipeline.syncOperations.addHandlers(
				NIOSSLServerHandler(context: context),
				TLSShutdownObserver()
			)
		}.flatMap { http.setup(channel: channel, logger: logger) }
	}

	func handle(value: Value, logger: Logger) async {
		await http.handle(value: value, logger: logger)
	}

	/// The tailnet listener that replaces Hummingbird's TCP server. Of the
	/// server configuration only `serverName` applies, through `Application`.
	/// `onServerRunning` is not called: there is no listening channel; the
	/// builder's `onListening` reports each bound endpoint instead.
	func server(
		configuration: ServerConfiguration,
		onServerRunning: (@Sendable @concurrent (any Channel) async -> Void)?,
		eventLoopGroup: any EventLoopGroup,
		logger: Logger
	) -> any Service {
		TailnetHTTPServer(channel: self, eventLoopGroup: eventLoopGroup, logger: logger)
	}

	/// Serves one accepted stream. With a drain, the channel is registered
	/// once its handlers are installed and removed when it closes.
	func serve(
		stream: borrowing TCPStream,
		on eventLoop: any EventLoop,
		drain: ConnectionDrain?,
		logger: Logger
	) async throws(ChannelBridgeFailure) {
		try await bridge.withChannel(
			stream: stream,
			on: eventLoop,
			setup: { channel in
				// `Application` writes a buffered body as one buffer and may close
				// in the same turn as its last write, as on an OS socket.
				do {
					try bridge.addWriteSlicing(to: channel)
				} catch {
					return channel.eventLoop.makeFailedFuture(error)
				}
				let value = setup(channel: channel, logger: logger)
				guard let drain else { return value }
				return value.map { value in
					drain.register(channel)
					channel.closeFuture.whenComplete { _ in drain.remove(channel) }
					return value
				}
			},
			body: { await http.handle(value: $0, logger: logger) }
		)
	}
}
