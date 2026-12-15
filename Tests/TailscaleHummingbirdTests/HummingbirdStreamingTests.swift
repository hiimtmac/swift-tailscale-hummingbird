// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import Synchronization
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@testable @_spi(AdapterSupport) import TailscaleNIO

@Suite("Hummingbird bounded streaming", .timeLimit(.minutes(1)))
struct HummingbirdStreamingTests {
	@Test("A 4 MiB ordinary route suspends its producer within a 64 KiB transport window")
	func streaming() async throws(any Error) {
		let produced = Mutex(0)
		let (started, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		let (channels, channelSignal) = AsyncStream<any Channel>.makeStream(bufferingPolicy: .bufferingNewest(1))
		defer { signal.finish(); channelSignal.finish() }
		let router = Router(context: ChannelRequestContext.self)
		router.get("/") { _, context in
			channelSignal.yield(context.channel)
			return Response(
				status: .ok,
				body: .init(contentLength: 4_194_304) { writer in
					for index in 0..<256 {
						produced.withLock { $0 += 1 }
						if index == 1 { signal.yield(()) }
						try await writer.write(ByteBuffer(repeating: 42, count: 16_384))
					}
					try await writer.finish(nil)
				}
			)
		}
		try await ApplicationFixture.withConnection(
			responder: router.buildResponder(),
			logger: Logger(label: "bounded-hummingbird")
		) { stream in
			try await stream.writeAll(Array("GET / HTTP/1.1\r\nHost: streaming.ts.net\r\n\r\n".utf8))
			try await stream.finishSending()
			var notification = started.makeAsyncIterator()
			#expect(await notification.next() != nil)
			var connection = channels.makeAsyncIterator()
			let channel = try #require(await connection.next()) as! StreamChannel
			// The bridge turns unwritable at its high watermark, which suspends
			// Hummingbird's outbound writer and with it the route's producer.
			while try await channel.eventLoop.submit({ channel.isWritable }).get() {
				await Task.yield()
			}
			try await channel.eventLoop.submit {
				// The bridge stops writability one slice (16.5 KiB) below its 64 KiB limit,
				// so a slice written just below that watermark still fits.
				#expect(channel.state.value.pendingBytes <= 65_536)
				// Beyond the bridge, only the node's TCP send buffer (at most 1 MiB)
				// and the reading peer's window (at most 512 KiB) hold bytes, plus one
				// chunk in Hummingbird's writer; 10 to 13 chunks are typical. The
				// suspended producer cannot run ahead to the 4 MiB body's end.
				let bound = (65_536 + 1_048_576 + 524_288) / 16_384 + 1
				let count = produced.withLock { $0 }
				#expect(count <= bound, "produced \(count) chunks")
			}.get()
			var response: [UInt8] = []
			while let bytes = try await stream.receive(maximumLength: 4093) { response.append(contentsOf: bytes) }
			let separator = try #require(
				response.indices.dropLast(3).first {
					response[$0] == 13 && response[$0 + 1] == 10 && response[$0 + 2] == 13 && response[$0 + 3] == 10
				}
			)
			#expect(String(decoding: response[..<separator], as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
			#expect(response.count - separator - 4 == 4_194_304)
			#expect(response[(separator + 4)...].allSatisfy { $0 == 42 })
			#expect(produced.withLock { $0 } == 256)
		}
	}
}

/// Exposes the connection's channel so the test can inspect the bridge.
private struct ChannelRequestContext: RequestContext {
	var coreContext: CoreRequestContextStorage
	let channel: any Channel

	init(source: ApplicationRequestContextSource) {
		coreContext = .init(source: source)
		channel = source.channel
	}
}
