// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Logging
import NIOCore
import ServiceLifecycle
@_spi(AdapterSupport) import Tailscale
@_spi(AdapterSupport) import TailscaleHTTPS
@_spi(AdapterSupport) import TailscaleNIO

/// The `Application` server service: bounded tailnet listeners whose accepted
/// streams run Hummingbird's HTTP/1.1 child channel. The node and the event
/// loops stay with their owners; `Application` runs its own services, such as
/// the node, before this one and stops them after it.
struct TailnetHTTPServer: Service {
	/// Where and how the server listens.
	struct Listener: Sendable {
		enum Binding: Sendable {
			/// Every tailnet address the node has once it is online.
			case port(UInt16)
			case endpoint(SocketEndpoint)
		}

		let node: TailscaleNode
		let binding: Binding
		let maximumConnections: Int
		let gracefulShutdownTimeout: Duration?
		let onListening: @Sendable (SocketEndpoint) async -> Void
	}

	let channel: TailnetHTTPChannel
	let eventLoopGroup: any EventLoopGroup
	let logger: Logger

	private var listener: Listener { channel.listener }

	/// Graceful shutdown cancels and joins accepted requests at once, or after
	/// the drain selected by `gracefulShutdownTimeout`. Listener and startup
	/// failures propagate; requested cancellation returns.
	func run() async throws {
		if let timeout = listener.gracefulShutdownTimeout {
			try await drainOnGracefulShutdown(timeout: timeout)
		} else {
			try await cancelWhenGracefulShutdown { try await serve(drain: nil) }
		}
	}

	private func serve(drain: ConnectionDrain?) async throws(any Error) {
		do {
			// With a managed certificate, wait for it so early connections are not refused.
			if let certificate = channel.managedCertificate { try await certificate.ready() }
			let endpoints = try await endpoints()
			try await withThrowingTaskGroup(of: Void.self) { group in
				for endpoint in endpoints {
					group.addTask { try await listen(at: endpoint, drain: drain) }
				}
				try await group.waitForAll()
			}
		} catch  where Task.isCancelled && Self.isCancellation(error) {
			// Normalize only requested cancellation, in the task that owns
			// the listeners, after their socket scopes have joined.
		}
	}

	private func endpoints() async throws(NodeError) -> [SocketEndpoint] {
		switch listener.binding {
		case .endpoint(let endpoint):
			return [endpoint]
		case .port(let port):
			let local = try await listener.node.selfNode()
			let addresses = [local.ipv4Address, local.ipv6Address].compactMap(\.self)
			guard !addresses.isEmpty else { throw .unaddressable }
			return addresses.map { SocketEndpoint(address: $0, port: port) }
		}
	}

	private func listen(at endpoint: SocketEndpoint, drain: ConnectionDrain?) async throws(any Error) {
		let listener = listener
		let channel = channel
		let eventLoopGroup = eventLoopGroup
		let logger = logger
		// Listens again after a node restart closes the listener.
		try await listener.node.withTCPListenerAcrossRestarts(at: endpoint) { tcp in
			let bound = tcp.localEndpoint
			try await tcp.acceptor.serveConnections(
				workers: listener.maximumConnections,
				onStarted: {
					logger.info("Server started and listening on \(bound.address) port \(bound.port)")
					await listener.onListening(bound)
				},
				onConnectionFailure: { failure in
					logger.debug("Connection ended", metadata: ["error": "\(failure)"])
				},
				onCleanupFailure: { failure, cleanup in
					logger.info(
						"Connection cleanup failed",
						metadata: ["error": "\(failure)", "cleanup": "\(cleanup)"]
					)
				},
				connection: { stream throws(ChannelBridgeFailure) in
					try await channel.serve(stream: stream, on: eventLoopGroup.next(), drain: drain, logger: logger)
				}
			)
		}
	}

	/// Serves until it ends or graceful shutdown has drained (or the drain
	/// timed out), then cancels what remains.
	private func drainOnGracefulShutdown(timeout: Duration) async throws(any Error) {
		let drain = ConnectionDrain()
		try await withThrowingTaskGroup(of: Void.self) { tasks in
			defer { tasks.cancelAll() }
			tasks.addTask { try await serve(drain: drain) }
			tasks.addTask {
				// Cancelled when serving ends first: nothing is left to drain.
				do { try await gracefulShutdown() } catch { return }
				drain.start()
				await withTaskGroup(of: Void.self) { wait in
					wait.addTask { await drain.waitUntilIdle() }
					wait.addTask { try? await Task.sleep(for: timeout) }
					await wait.next()
					wait.cancelAll()
				}
			}
			_ = try await tasks.next()
			tasks.cancelAll()
			try await tasks.waitForAll()
		}
	}

	private static func isCancellation(_ error: any Error) -> Bool {
		switch error {
		case is CancellationError, NodeError.cancelled, ChannelBridgeFailure.cancelled:
			true
		case SocketScopeError<any Error>.operation(.cancelled):
			true
		case SocketScopeError<any Error>.body(let failure):
			isCancellation(failure)
		default:
			false
		}
	}
}
