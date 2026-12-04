// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import AsyncHTTPClient
import NIOCore
import NIOHTTP1
import ServiceLifecycle
@_spi(TestSupport) import Tailscale
import TailscaleAsyncHTTPClient
import TailscaleServiceLifecycle
import Testing

/// Shared local and encrypted-network workload. Clients use one independently
/// owned node/proxy; both pool owners finish before the request service returns.
enum ExampleHTTPClients {
	static func run(
		endpoint: SocketEndpoint,
		proxy: ProxyService,
		on loops: any EventLoopGroup,
		firstCount: UInt
	) async throws(any Error) {
		let proxyEndpoint = try await proxy.endpoint
		var configuration = HTTPClient.Configuration()
		configuration.proxy = try .tailscale(proxyEndpoint)
		let first = HTTPClient(eventLoopGroupProvider: .shared(loops), configuration: configuration)
		let second = HTTPClient(eventLoopGroupProvider: .shared(loops), configuration: configuration)
		try await ServiceGroup.runUntilComplete(services: [
			HTTPClientService(first), HTTPClientService(second),
			ClosureService {
				try await withThrowingTaskGroup(of: String.self) { calls in
					for client in [first, second] {
						calls.addTask {
							var request = HTTPClientRequest(
								url: "http://\(endpoint.address):\(endpoint.port)/count"
							)
							request.method = .POST
							let response = try await client.execute(request, timeout: .seconds(10))
							#expect(response.status == .ok)
							return try await String(buffer: response.body.collect(upTo: 1024))
						}
					}
					var values: Set<String> = []
					for try await value in calls { values.insert(value) }
					#expect(values == ["{\"count\": \(firstCount)}", "{\"count\": \(firstCount + 1)}"])
				}
			},
		])
	}
}
