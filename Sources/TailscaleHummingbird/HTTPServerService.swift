// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import NIOCore
public import ServiceLifecycle
@_spi(AdapterSupport) public import Tailscale
@_spi(LifecycleSupport) import TailscaleServiceLifecycle

/// Owns an HTTP listener and its accepted requests. The node and event loops
/// remain caller-owned. Register this service after them and before request producers.
public struct HTTPServerService: Service {
	private let node: TailscaleNode
	private let server: HTTPServer
	private let eventLoopGroup: any EventLoopGroup
	private let gracefulShutdownTimeout: Duration?
	private let readiness = ServiceReadiness<SocketEndpoint>()

	/// `gracefulShutdownTimeout` selects how graceful group shutdown treats
	/// accepted requests. `nil`, the default, cancels and joins them at once.
	/// A duration lets in-flight requests finish first, as Vapor's drain does:
	/// idle keep-alive connections close at once, busy ones after their current
	/// response, and connections still open when the duration ends are cancelled.
	/// New connections during the drain are closed without a response.
	/// ``shutdown()`` always cancels at once.
	public init(
		node: TailscaleNode,
		server: HTTPServer,
		on eventLoopGroup: any EventLoopGroup,
		gracefulShutdownTimeout: Duration? = nil
	) {
		if let gracefulShutdownTimeout { precondition(gracefulShutdownTimeout >= .zero) }
		self.node = node
		self.server = server
		self.eventLoopGroup = eventLoopGroup
		self.gracefulShutdownTimeout = gracefulShutdownTimeout
	}

	/// Waits for successful listener binding, independently of node enrollment.
	/// Cancellation affects only this waiter. A stopped listener is never ready.
	public var endpoint: SocketEndpoint {
		get async throws(any Error) { try await readiness.value() }
	}

	/// Graceful group shutdown cancels and joins all accepted HTTP requests,
	/// after the drain selected by `gracefulShutdownTimeout`. Work outside a
	/// request still needs an owner registered after this service that joins it
	/// before returning from graceful shutdown.
	public func run() async throws(any Error) {
		try await readiness.start()
		do {
			if let gracefulShutdownTimeout {
				try await drainOnGracefulShutdown(timeout: gracefulShutdownTimeout)
			} else {
				try await cancelWhenGracefulShutdown { try await serve(drain: nil) }
			}
			await readiness.finish()
		} catch {
			await readiness.finish(error: error)
			throw error
		}
	}

	private func serve(drain: ConnectionDrain?) async throws(any Error) {
		try await withThrowingTaskGroup(of: Void.self) { tasks in
			defer { tasks.cancelAll() }
			tasks.addTask {
				do {
					try await server.run(node: node, on: eventLoopGroup, drain: drain) { endpoint in
						if Task.isCancelled { await readiness.requestStop() }
						await readiness.publish(endpoint)
					}
				} catch SocketScopeError<any Error>.operation(.cancelled) where Task.isCancelled {
					// Normalize only requested cancellation, in the task that
					// owns the listener, after its socket scope has joined.
				}
			}
			tasks.addTask { await readiness.waitForStop() }
			_ = try await tasks.next()
			await readiness.requestStop()
			tasks.cancelAll()
			try await tasks.waitForAll()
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

	/// Withdraw readiness, stop accepting, cancel requests and join cleanup.
	/// Even a cancelled shutdown caller waits for the listener owner to finish.
	public func shutdown() async {
		await readiness.stop()
	}
}
