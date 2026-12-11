// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import ServiceLifecycle
import Tailscale
import TailscaleHummingbird
import TailscaleServiceLifecycle

/// Owns HTTP work; enrollment and event-loop ownership belong to the outer group.
struct HelloServer: Service {
	let node: TailscaleNode
	let handler: HTTPConnectionHandler
	let loops: any EventLoopGroup

	func run() async throws(any Error) {
		try await cancelWhenGracefulShutdown {
			do {
				if case .interactiveRequired(let login) = try await node.authorization() {
					print("Authorize this node: \(login)")
				}
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8080)
				let service = HTTPServerService(
					node: node,
					server: HTTPServer(at: endpoint, handler: handler),
					on: loops
				)
				try await ServiceGroup.runUntilComplete(services: [
					service,
					ClosureService {
						let bound = try await service.endpoint
						print("Serving http://\(bound.address):\(bound.port)/index.html")
						try await gracefulShutdown()
					},
				])
			} catch is CancellationError where Task.isCancelled {
				// The nested group has joined its listener and readiness task.
				// Normalize requested cancellation in the task that was cancelled.
			} catch NodeError.cancelled where Task.isCancelled {
				// Enrollment can be cancelled before the listener exists.
			}
		}
	}
}
