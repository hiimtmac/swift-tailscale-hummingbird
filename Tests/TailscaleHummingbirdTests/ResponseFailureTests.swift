// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import NIOCore
import NIOHTTP1
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Hummingbird response failure", .timeLimit(.minutes(1)))
struct ResponseFailureTests {
	@Test("A request parser failure during a streamed response cannot send a second HTTP head")
	func parserFailureAfterHead() async throws(any Error) {
		let (written, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		defer { signal.finish() }
		let router = Router(context: PeerRequestContext.self)
		router.post("/reflect") { request, _ in
			Response(
				status: .ok,
				body: .init { writer in
					for try await chunk in request.body {
						try await writer.write(chunk)
						signal.yield(())
					}
					try await writer.finish(nil)
				}
			)
		}
		let handler = try HTTPConnectionHandler(responder: router.buildResponder())
		try await BridgeConnectionFixture.withPair { stream, loop in
			do throws(ChannelBridgeFailure) {
				try await handler.handle(stream: stream, on: loop)
			} catch {
				if case .transport(let cause) = error {
					#expect(cause is HTTPParserError)
				} else {
					throw error
				}
			}
		} client: { stream in
			try await stream.writeAll(
				Array("POST /reflect HTTP/1.1\r\nHost: proof\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nx\r\n".utf8)
			)
			var notification = written.makeAsyncIterator()
			#expect(await notification.next() != nil)
			try await stream.writeAll(Array("not-a-hex-length\r\n".utf8))
			try await stream.finishSending()
			var bytes: [UInt8] = []
			while let chunk = try await stream.receive() { bytes.append(contentsOf: chunk) }
			let text = String(decoding: bytes, as: UTF8.self)
			// The head is awaited before the body, so it always arrives. The paced
			// writer keeps one chunk queued ahead of TCP; a connection failure
			// may drop that last chunk, as with any buffered writer.
			#expect(text.hasPrefix("HTTP/1.1 200 OK"))
			#expect(text.ranges(of: "HTTP/1.1 ").count == 1)
			#expect(!text.contains("400 Bad Request"))
		}
	}
}
