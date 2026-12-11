// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

// Cancellation regressions adapted from Hummingbird 7cd70eae and 2.29.0
// (GHSA-rgp4-jj2h-f9h9), CoreTests.swift.
// Copyright (c) the Hummingbird authors; SPDX-License-Identifier: Apache-2.0.
// The Apache-2.0 notice is in THIRD-PARTY-NOTICES.md (Hummingbird).
import Hummingbird
import HummingbirdCore
import NIOCore
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Hummingbird edited request body EOF", .timeLimit(.minutes(1)))
struct RequestBodyEOFTests {
	// Port of Hummingbird 7cd70eae's testCancelOnCloseInboundAfterCollect.
	// AsyncStream supplies a cancellation-aware suspension without a timer.
	@Test("Collecting the body preserves cancellation on inbound close", arguments: ["", "payload"])
	func cancellation(payload: String) async throws(any Error) {
		let (started, ready) = AsyncStream<Void>.makeStream()
		defer { ready.finish() }
		let router = Router(context: PeerRequestContext.self)
		router.post("/cancel") { original, _ in
			var request = original
			_ = try await request.collectBody(upTo: 1024)
			await #expect(throws: CancellationError.self) {
				try await request.body.consumeWithCancellationOnInboundClose { _ in
					let (pending, source) = AsyncStream<Void>.makeStream()
					defer { source.finish() }
					ready.yield(())
					var suspended = pending.makeAsyncIterator()
					_ = await suspended.next()
					try Task.checkCancellation()
				}
			}
			return Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: "cancelled")))
		}
		let handler = try HTTPConnectionHandler(responder: router.buildResponder())
		try await BridgeConnectionFixture.withPair { stream, loop in
			try await handler.handle(stream: stream, on: loop)
		} client: { stream in
			let request =
				"POST /cancel HTTP/1.1\r\nHost: proof\r\nContent-Length: \(payload.utf8.count)\r\n\r\n\(payload)"
			try await stream.writeAll(Array(request.utf8))
			var readiness = started.makeAsyncIterator()
			#expect(await readiness.next() != nil)
			try await stream.finishSending()
			var response: [UInt8] = []
			while let bytes = try await stream.receive() { response.append(contentsOf: bytes) }
			let text = String(decoding: response, as: UTF8.self)
			#expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
			#expect(text.hasSuffix("\r\n\r\ncancelled"))
		}
	}

	// Hummingbird 2.28.0 repeatedly polls a terminal nil after an edited body
	// ends. Exercise the public adapter and both supported replacement forms;
	// the close notification must release the route and join the connection.
	@Test(
		"A replaced request body observes peer half-close and can reply",
		arguments: [false, true],
		["", "payload"]
	)
	func halfClose(streamed: Bool, payload: String) async throws(any Error) {
		let router = Router(context: PeerRequestContext.self)
		router.post("/close") { original, _ in
			var request = original
			let collected = try await request.collectBody(upTo: 1024)
			#expect(String(decoding: collected.readableBytesView, as: UTF8.self) == payload)
			if streamed {
				let (body, source) = AsyncStream<ByteBuffer>.makeStream()
				source.yield(collected)
				source.finish()
				request.body = RequestBody(asyncSequence: body)
			}
			let (closed, signal) = AsyncStream<Void>.makeStream()
			defer { signal.finish() }
			return try await request.body.consumeWithInboundCloseHandler { body in
				let replayed = try await body.collect(upTo: 1024)
				#expect(replayed == collected)
				var notification = closed.makeAsyncIterator()
				#expect(await notification.next() == nil)
				return Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: "closed")))
			} onInboundClosed: {
				signal.finish()
			}
		}
		let handler = try HTTPConnectionHandler(responder: router.buildResponder())
		try await BridgeConnectionFixture.withPair { stream, loop in
			try await handler.handle(stream: stream, on: loop)
		} client: { stream in
			let request =
				"POST /close HTTP/1.1\r\nHost: proof\r\nContent-Length: \(payload.utf8.count)\r\n\r\n\(payload)"
			try await stream.writeAll(Array(request.utf8))
			try await stream.finishSending()
			var response: [UInt8] = []
			while let bytes = try await stream.receive() { response.append(contentsOf: bytes) }
			let text = String(decoding: response, as: UTF8.self)
			#expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
			#expect(text.hasSuffix("\r\n\r\nclosed"))
		}
	}

	// Port of Hummingbird 2.29.0's testWithCancelOnCloseInbound. The route never
	// reads a body larger than RequestBody's four-part high watermark; the
	// body-free form must still drain it and cancel on the peer's half-close.
	@Test("Cancellation on inbound close ignores an unread body")
	func unreadCancellation() async throws(any Error) {
		let (started, ready) = AsyncStream<Void>.makeStream()
		defer { ready.finish() }
		let router = Router(context: PeerRequestContext.self)
		router.post("/cancel") { request, _ in
			await #expect(throws: CancellationError.self) {
				try await request.body.withCancellationOnInboundClose {
					let (pending, source) = AsyncStream<Void>.makeStream()
					defer { source.finish() }
					ready.yield(())
					var suspended = pending.makeAsyncIterator()
					_ = await suspended.next()
					try Task.checkCancellation()
				}
			}
			return Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: "cancelled")))
		}
		let handler = try HTTPConnectionHandler(responder: router.buildResponder())
		try await BridgeConnectionFixture.withPair { stream, loop in
			try await handler.handle(stream: stream, on: loop)
		} client: { stream in
			try await stream.writeAll(Self.chunkedRequest(path: "/cancel"))
			var readiness = started.makeAsyncIterator()
			#expect(await readiness.next() != nil)
			try await stream.finishSending()
			let text = try await Self.receiveAll(stream)
			#expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
			#expect(text.hasSuffix("\r\n\r\ncancelled"))
		}
	}

	// Port of Hummingbird 2.29.0's testConsumeWithCloseInboundHandlerWriteFail,
	// throwing directly instead of from a failed write. 2.28.1 cannot cancel the
	// body reader once back pressure stops it, so the throwing route never returns.
	// On 2.29.0 the cancelled reader also ends NIO's inbound stream, which stops
	// channel reads; the connection closes only because the bridge still observes
	// the peer's EOF, as a NIO socket does.
	@Test("A throwing route returns while its unread body is back-pressured", arguments: [false, true])
	func unreadFailure(cancelling: Bool) async throws(any Error) {
		let (sent, signal) = AsyncStream<Void>.makeStream()
		defer { signal.finish() }
		let router = Router(context: PeerRequestContext.self)
		router.post("/fail") { request, _ -> Response in
			let operation: (RequestBody) async throws -> Response = { _ in
				var notification = sent.makeAsyncIterator()
				#expect(await notification.next() != nil)
				throw UnreadBodyFailure()
			}
			if cancelling {
				return try await request.body.consumeWithCancellationOnInboundClose(operation)
			}
			return try await request.body.consumeWithInboundCloseHandler(operation) {}
		}
		let handler = try HTTPConnectionHandler(responder: router.buildResponder())
		try await BridgeConnectionFixture.withPair { stream, loop in
			try await handler.handle(stream: stream, on: loop)
		} client: { stream in
			try await stream.writeAll(Self.chunkedRequest(path: "/fail"))
			signal.yield(())
			try await stream.finishSending()
			let text = try await Self.receiveAll(stream)
			#expect(text.hasPrefix("HTTP/1.1 500 Internal Server Error\r\n"))
		}
	}

	/// Sixteen 64-byte chunks: each decodes as its own body part, well past the
	/// four-part high watermark, while the whole request stays small enough to
	/// reach the server even when nothing reads the body.
	private static func chunkedRequest(path: String) -> [UInt8] {
		var request = "POST \(path) HTTP/1.1\r\nHost: proof\r\nTransfer-Encoding: chunked\r\n\r\n"
		let chunk = String(repeating: "x", count: 64)
		for _ in 0..<16 { request += "40\r\n\(chunk)\r\n" }
		request += "0\r\n\r\n"
		return Array(request.utf8)
	}

	private static func receiveAll(_ stream: borrowing TCPStream) async throws(any Error) -> String {
		var response: [UInt8] = []
		while let bytes = try await stream.receive() { response.append(contentsOf: bytes) }
		return String(decoding: response, as: UTF8.self)
	}
}

private struct UnreadBodyFailure: Error {}
