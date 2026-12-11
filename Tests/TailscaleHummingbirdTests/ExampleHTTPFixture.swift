// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import class Foundation.Bundle
import Hummingbird
import NIOPosix
import PlatformFoundation
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

/// The same bundled application used by Hello, parity and lifecycle acceptance.
enum ExampleHTTPFixture {
	struct Reply: Sendable {
		let status: Int
		let contentType: String
		let body: [UInt8]
	}

	static func routes() throws(any Error) -> ExampleRoutes {
		try ExampleRoutes(directory: #require(Bundle.module.resourceURL))
	}

	static func request(
		node: TailscaleNode,
		endpoint: SocketEndpoint,
		method: String = "GET",
		path: String
	) async throws(any Error) -> Reply {
		try await node.withTCPConnection(to: endpoint) { stream in
			try await stream.writeAll(
				Array(
					"\(method) \(path) HTTP/1.1\r\nHost: example.test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
						.utf8
				)
			)
			var bytes: [UInt8] = []
			while let chunk = try await stream.receive() { bytes.append(contentsOf: chunk) }
			let marker: [UInt8] = [13, 10, 13, 10]
			let boundary = try #require(
				bytes.indices.first { index in
					bytes[index...].starts(with: marker)
				}
			)
			let lines = String(decoding: bytes[..<boundary], as: UTF8.self).components(separatedBy: "\r\n")
			let statusText = try #require(lines.first?.split(separator: " ").dropFirst().first)
			let status = try #require(Int(statusText))
			let type = lines.first { $0.lowercased().hasPrefix("content-type:") }
			return Reply(
				status: status,
				contentType: type.map { String($0.dropFirst(13).drop(while: { $0 == " " || $0 == "\t" })) } ?? "",
				body: Array(bytes[(boundary + 4)...])
			)
		}
	}

	static func withServer(
		body: @Sendable (TailscaleNode, SocketEndpoint) async throws(any Error) -> Void
	) async throws(any Error) {
		try await MultiThreadedEventLoopGroup.withEventLoopGroup(numberOfThreads: 1) { loops in
			try await BridgeNodeFixture.withNode { node in
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8099)
				let handler = try HTTPConnectionHandler(responder: routes().router().buildResponder())
				let server = HTTPServer(at: endpoint, handler: handler)
				let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { signal.finish() }
				try await withThrowingTaskGroup(of: Void.self) { group in
					defer { group.cancelAll() }
					group.addTask { try await server.run(node: node, on: loops) { _ in signal.yield(()) } }
					var iterator = ready.makeAsyncIterator()
					_ = try #require(await iterator.next())
					try await body(node, endpoint)
					group.cancelAll()
					try await group.waitForAll()
				}
			}
		}
	}
}
