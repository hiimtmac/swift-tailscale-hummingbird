// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import Hummingbird
public import HummingbirdCore
import HummingbirdTLS
public import Logging
public import NIOCore
import NIOHTTP1
public import NIOSSL
@_spi(AdapterSupport) public import Tailscale
@_spi(AdapterSupport) public import TailscaleHTTPS
@_spi(AdapterSupport) public import TailscaleNIO

/// Serves an ordinary Hummingbird responder on a caller-owned TCP stream.
/// It neither runs nor shuts down the node or the event loop. Response chunks
/// are paced by TCP write completion, including closure-backed streaming bodies:
/// a body write returns with at most one 16 KiB chunk still queued, and finishing
/// the body waits for every byte to enter TCP.
public struct HTTPConnectionHandler: Sendable {
	let http: HTTP1Channel
	let tls: TLSChannel<HTTP1Channel>?
	let managedCertificate: ManagedCertificate?
	let logger: Logger
	let bridge: TCPChannelBridge

	/// HTTP/1.1 only. A connection with no request in progress for `idleTimeout`
	/// is closed, so idle or slow peers cannot hold every connection slot; `nil`
	/// keeps connections until the peer closes them or the server stops.
	/// A managed certificate must be running; ``HTTPServer`` waits for its first
	/// certificate before listening. Custom contexts must use Hummingbird's
	/// channel-based source.
	public init<Responder: HTTPResponder>(
		responder: Responder,
		logger: Logger = .current,
		limits: TCPChannelBridge.Limits = .init(pendingWriteBytes: 65_536),
		idleTimeout: Duration? = .seconds(60),
		transportSecurity: TransportSecurity<TLSConfiguration> = .plaintext
	) throws(ConfigurationError)
	where Responder.Context: RequestContext, Responder.Context.Source == ApplicationRequestContextSource {
		self.logger = logger
		managedCertificate = transportSecurity.managedCertificate
		self.bridge = TCPChannelBridge(limits: limits)
		let chunkBytes = min(16_384, max(1, limits.pendingWriteBytes / 2))
		let configuration = HTTP1Channel.Configuration(idleTimeout: idleTimeout.map { TimeAmount($0) })
		let responder: HTTPChannelHandler.Responder = { request, writer, channel in
			// As in Hummingbird's `Application.run()`: each request gets its own
			// ID in a copy of the logger, which `RequestContext.id` requires, and
			// that logger is `Logger.current` while the request is served.
			var requestLogger = logger
			requestLogger[metadataKey: "hb.request.id"] = .stringConvertible(RequestID())
			let response = try await withLogger(requestLogger) { logger in
				try await Self.respond(to: request, channel: channel, responder: responder, logger: logger)
			}
			// The async writer flushes the head; the paced body writer's barriers
			// and its finish bound everything after it. Awaiting a separate head
			// barrier cost every response another event-loop round trip.
			let bodyWriter = try await writer.writeHead(response.head)
			try await withLogger(requestLogger) { _ in
				do {
					try await response.body.write(
						PacedResponseBodyWriter(base: bodyWriter, channel: channel, chunkBytes: chunkBytes)
					)
				} catch let error as HTTPParserError {
					// A head has already been sent; do not let the provider send a second one.
					throw ResponseBodyFailure.parseErrorAfterHead(error)
				}
			}
		}
		let http = HTTP1Channel(responder: responder, configuration: configuration)
		self.http = http
		do {
			if case .custom(let configuration) = transportSecurity {
				self.tls = try TLSChannel(http, tlsConfiguration: configuration)
			} else {
				self.tls = nil
			}
		} catch {
			throw .tls(error)
		}
	}

	private static func respond<Responder: HTTPResponder>(
		to request: Request,
		channel: any Channel,
		responder: Responder,
		logger: Logger
	) async throws -> Response
	where Responder.Context: RequestContext, Responder.Context.Source == ApplicationRequestContextSource {
		let context = Responder.Context(source: .init(channel: channel, logger: logger))
		let response: Response
		do {
			response = try await responder.respond(to: request, context: context)
		} catch let error as HTTPParserError {
			throw error
		} catch is CancellationError {
			throw CancellationError()
		} catch {
			logger.debug("Unhandled request error", metadata: ["error": "\(error)"])
			response = Response(status: .internalServerError)
		}
		return response
	}

	public func handle(
		stream: borrowing TCPStream,
		on eventLoop: any EventLoop
	) async throws(ChannelBridgeFailure) {
		try await handle(stream: stream, on: eventLoop, drain: nil)
	}

	/// With a drain, the channel is registered once its handlers are installed
	/// and removed when it closes.
	func handle(
		stream: borrowing TCPStream,
		on eventLoop: any EventLoop,
		drain: ConnectionDrain?
	) async throws(ChannelBridgeFailure) {
		guard let drain else {
			return try await bridge.withChannel(
				stream: stream,
				on: eventLoop,
				setup: { setup(channel: $0) },
				body: { await http.handle(value: $0, logger: logger) }
			)
		}
		try await bridge.withChannel(
			stream: stream,
			on: eventLoop,
			setup: { channel in
				setup(channel: channel).map { value in
					drain.register(channel)
					channel.closeFuture.whenComplete { _ in drain.remove(channel) }
					return value
				}
			},
			body: { await http.handle(value: $0, logger: logger) }
		)
	}

	func setup(channel: any Channel) -> EventLoopFuture<HTTP1Channel.Value> {
		if let managedCertificate {
			return channel.eventLoop.makeCompletedFuture {
				let context = try managedCertificate.context(http2: false)
				try channel.pipeline.syncOperations.addHandlers(
					NIOSSLServerHandler(context: context),
					TLSShutdownObserver()
				)
			}.flatMap { http.setup(channel: channel, logger: logger) }
		}
		if let tls {
			return tls.setup(channel: channel, logger: logger).flatMapThrowing { connection in
				let ssl = try channel.pipeline.syncOperations.handler(type: NIOSSLServerHandler.self)
				try channel.pipeline.syncOperations.addHandler(TLSShutdownObserver(), position: .after(ssl))
				return connection
			}
		}
		return http.setup(channel: channel, logger: logger)
	}
}

extension HTTPConnectionHandler {
	/// Failure to initialize the caller's TLS configuration.
	public enum ConfigurationError: Error {
		case tls(any Error)
	}
}
