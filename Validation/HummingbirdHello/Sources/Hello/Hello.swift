// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import class Foundation.Bundle
import Hummingbird
import NIOCore
import NIOPosix
import PlatformFoundation
import Tailscale
import TailscaleHummingbird
import TailscaleServiceLifecycle

@main
struct Hello {
	static func main() async throws(any Error) {
		let environment = ProcessInfo.processInfo.environment
		let router = try ExampleRoutes(directory: Bundle.module.resourceURL!.appending(path: "www")).router()
		router.get("/bytes/:count") { _, context in
			guard let size = context.parameters.get("count", as: Int.self), size > 0, size <= 1_048_576 else {
				throw HTTPError(.badRequest)
			}
			return Response(
				status: .ok,
				body: .init(contentLength: size) { writer in
					var remaining = size
					while remaining > 0 {
						let count = min(16_384, remaining)
						try await writer.write(ByteBuffer(repeating: 42, count: count))
						remaining -= count
					}
					try await writer.finish(nil)
				}
			)
		}
		let responder = router.buildResponder()
		if CommandLine.arguments.dropFirst().elementsEqual(["--socket"]) {
			let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
			do {
				let application = Application(
					responder: responder,
					configuration: .init(address: .hostname("127.0.0.1", port: 8080)),
					eventLoopGroupProvider: .shared(loops)
				)
				try await application.runService()
			} catch {
				do {
					try await loops.shutdownGracefully()
				} catch {
					print("Event-loop cleanup failed: \(error)")
				}
				throw error
			}
			try await loops.shutdownGracefully()
			return
		}
		guard CommandLine.arguments.count == 1 else { throw HTTPError(.badRequest, message: "Usage: Hello [--socket]") }
		let node = try TailscaleNode(
			configuration: .init(
				controlURL: environment["TS_CONTROL_URL"] ?? "https://controlplane.tailscale.com",
				hostname: "hummingbird-example",
				ephemeral: true
			),
			authKey: environment["TS_AUTHKEY"]
		)
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			// Serves every tailnet address of the node once it is online.
			var application = try Application(
				responder: responder,
				server: .tailscale(node: node, port: 8080) { bound in
					let host = bound.address.isIPv4 ? "\(bound.address)" : "[\(bound.address)]"
					print("Serving http://\(host):\(bound.port)/index.html")
				},
				eventLoopGroupProvider: .shared(loops)
			)
			// `Application` runs its services before the server and stops them after it.
			application.addServices(NodeService(node))
			application.beforeServerStarts {
				if case .interactiveRequired(let login) = try await node.authorization() {
					print("Authorize this node: \(login)")
				}
			}
			try await application.runService()
		} catch {
			// A listener can observe stack closure before run() reports its cause.
			// The joined node state preserves that initiating service failure.
			if let failure = await node.state.failure {
				print("Node service failed: \(failure)")
			}
			do {
				try await loops.shutdownGracefully()
			} catch {
				print("Event-loop cleanup failed: \(error)")
			}
			throw error
		}
		try await loops.shutdownGracefully()
	}
}
