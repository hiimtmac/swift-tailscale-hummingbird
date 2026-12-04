// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import class Foundation.Bundle
import PlatformFoundation
import Testing

// Project-authored acceptance of examples/axum/main.rs; upstream has no tests.
@Suite("tailscale-rs::examples::axum", .timeLimit(.minutes(1)))
struct ExampleParityTests {
	private struct Reference: Decodable {
		let method: String
		let path: String
		let status: Int
		let contentType: String
		let body: [UInt8]
	}

	@Test("Pinned Axum assets, MIME types, missing paths, methods and preincrement counter")
	func referenceResponses() async throws(any Error) {
		let url = try #require(Bundle.module.url(forResource: "axum-responses", withExtension: "json"))
		let responses = try JSONDecoder().decode([Reference].self, from: Data(contentsOf: url))
		#expect(responses.count == 21)
		try await ExampleHTTPFixture.withServer { node, endpoint in
			for expected in responses {
				let reply = try await ExampleHTTPFixture.request(
					node: node,
					endpoint: endpoint,
					method: expected.method,
					path: expected.path
				)
				#expect(reply.status == expected.status, "\(expected.method) \(expected.path)")
				#expect(reply.contentType == expected.contentType, "\(expected.method) \(expected.path)")
				#expect(reply.body == expected.body, "\(expected.method) \(expected.path)")
			}
		}
	}

	@Test("Concurrent POST requests increment exactly once; independent servers start at zero")
	func concurrentCounter() async throws(any Error) {
		for _ in 0..<2 {
			try await ExampleHTTPFixture.withServer { node, endpoint in
				let values = try await withThrowingTaskGroup(of: String.self) { clients in
					for _ in 0..<32 {
						clients.addTask {
							let reply = try await ExampleHTTPFixture.request(
								node: node,
								endpoint: endpoint,
								method: "POST",
								path: "/count"
							)
							#expect(reply.status == 200)
							return String(decoding: reply.body, as: UTF8.self)
						}
					}
					var values: Set<String> = []
					for try await value in clients { values.insert(value) }
					return values
				}
				#expect(values == Set((0..<32).map { "{\"count\": \($0)}" }))
			}
		}
	}
}
