// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import HTTPTypes
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOEmbedded
import NIOHTTPTypes
@testable import TailscaleHummingbird
import TailscaleTestSupport
import Testing

// Swift-authored provider feasibility proof. The supplied channel is a test
// device, not a production transport or evidence of TCP backpressure.
@Suite("Hummingbird public connection boundary", .timeLimit(.minutes(1)))
struct HummingbirdBoundaryTests {
	@Test("Ordinary route accepts fragmented HTTP and retains the supplied channel's peer address")
	func route() async throws(IntegrationProbeError) {
		let loop = NIOAsyncTestingEventLoop()
		do {
			let remote = try SocketAddress(ipAddress: "100.64.0.42", port: 54443)
			let payload = String(repeating: "q", count: 65_536)
			let router = Router()
			router.post("/echo") { request, _ in
				#expect(request.head.authority == "service.tailnet.invalid")
				let body = try await request.body.collect(upTo: 65_536)
				return Response(status: .ok, body: .init(byteBuffer: body))
			}
			let responder = router.buildResponder()
			let logger = Logger(label: "integration-proof")
			let handler = HTTP1Channel(
				responder: { request, writer, channel in
					#expect(channel.remoteAddress == remote)
					let context = BasicRequestContext(source: .init(channel: channel, logger: logger))
					let response = try await responder.respond(to: request, context: context)
					try await writer.write(response: response.head, body: response.body)
				},
				configuration: .init(idleTimeout: nil)
			)
			let channel = NIOAsyncTestingChannel(loop: loop)
			let connection = try await channel.eventLoop.flatSubmit {
				handler.setup(channel: channel, logger: logger)
			}.get()
			try await channel.connect(to: remote)
			try await withThrowingTaskGroup(of: Void.self) { group in
				defer { group.cancelAll() }
				group.addTask { await handler.handle(value: connection, logger: logger) }
				let header = "POST /echo HTTP/1.1\r\nHost: service.tailnet.invalid\r\nContent-Length: 65536\r\n\r\n"
				for byte in header.utf8 {
					try await channel.writeInbound(ByteBuffer(bytes: [byte]))
				}
				var remaining = payload.utf8.count
				while remaining > 0 {
					let count = min(997, remaining)
					try await channel.writeInbound(
						ByteBuffer(bytes: repeatElement(UInt8(ascii: "q"), count: count))
					)
					remaining -= count
				}
				var response = ""
				while !response.hasSuffix("\r\n\r\n" + payload) {
					let part = try await channel.waitForOutboundWrite(as: IOData.self)
					guard case .byteBuffer(let buffer) = part else {
						throw IntegrationProbeError.external("unexpected file-region response")
					}
					response += String(decoding: buffer.readableBytesView, as: UTF8.self)
					guard response.utf8.count < 70_000 else {
						throw IntegrationProbeError.external("unexpected response framing or size")
					}
				}
				#expect(response.hasPrefix("HTTP/1.1 200 OK\r\n"))
				try await channel.close()
				try await group.waitForAll()
			}
			// NIOAsyncChannel also forwards decoded events down the pipeline.
			// The testing channel records these at its tail; verify that diagnostic
			// copy before requiring clean shutdown, rather than treating it as an
			// unread request in Hummingbird's async stream.
			var heads = 0
			var ends = 0
			var forwardedBytes = 0
			while let part = try await channel.readInbound(as: HTTPRequestPart.self) {
				switch part {
				case .head(let head):
					heads += 1
					#expect(head.path == "/echo")
				case .body(let buffer):
					forwardedBytes += buffer.readableBytes
					#expect(buffer.readableBytesView.allSatisfy { $0 == UInt8(ascii: "q") })
				case .end:
					ends += 1
				}
			}
			#expect(heads == 1 && ends == 1 && forwardedBytes == 65_536)
			#expect(try await channel.finish(acceptAlreadyClosed: true).isClean)
		} catch {
			await loop.shutdownGracefully()
			throw .external(String(describing: error))
		}
		await loop.shutdownGracefully()
	}
}
