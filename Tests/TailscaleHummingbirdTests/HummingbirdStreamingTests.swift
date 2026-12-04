// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import Synchronization
@_spi(TestSupport) import Tailscale
@testable import TailscaleHummingbird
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
		try await BridgeConnectionFixture.withPair { stream, loop in
			defer { signal.finish(); channelSignal.finish() }
			let router = Router(context: PeerRequestContext.self)
			router.get("/") { _, _ in
				Response(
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
			let responder = router.buildResponder()
			let logger = Logger(label: "bounded-hummingbird")
			let http = try HTTPConnectionHandler(responder: responder, logger: logger)
			try await TCPChannelBridge(limits: .init(pendingWriteBytes: 65_536)).withChannel(
				stream: stream,
				on: loop,
				setup: { channel in
					channelSignal.yield(channel)
					return http.setup(channel: channel)
				},
				body: { await http.http.handle(value: $0, logger: logger) }
			)
		} client: { stream in
			try await stream.writeAll(Array("GET / HTTP/1.1\r\nHost: streaming.ts.net\r\n\r\n".utf8))
			try await stream.finishSending()
			var notification = started.makeAsyncIterator()
			#expect(await notification.next() != nil)
			var connection = channels.makeAsyncIterator()
			let channel = try #require(await connection.next()) as! StreamChannel
			while try await channel.eventLoop.submit({ channel.state.value.inFlight == nil }).get() {
				await Task.yield()
			}
			try await channel.eventLoop.submit {
				// The paced writer keeps at most two 16 KiB chunks ahead of TCP.
				// Without a head barrier, the response head can still be queued.
				#expect(produced.withLock { $0 } == 2)
				#expect(channel.state.value.pendingBytes <= 32_768 + 256)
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
