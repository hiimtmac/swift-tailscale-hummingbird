// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import HummingbirdCore
import Logging
import MallocInterposerSwift
import NIOCore
import PlatformFoundation
import Tailscale
@testable import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Streaming HTTP bridge performance", .serialized, .timeLimit(.minutes(2)))
struct BridgeHTTPPerformanceTests {
	@Test(
		.enabled(
			if: ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_HTTP_ALLOCATIONS"] == "1"
				|| ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_HTTP_VALIDATION"] == "1"
		)
	)
	func comparison() async throws(any Error) {
		let environment = ProcessInfo.processInfo.environment
		let allocations = environment["SWIFT_TAILSCALE_BRIDGE_HTTP_ALLOCATIONS"] == "1"
		let samples = Int(environment["SWIFT_TAILSCALE_BRIDGE_SAMPLES"] ?? (allocations ? "6" : "1"))!
		precondition(samples > 0)
		for sample in 0..<samples {
			for slow in [false, true] {
				for mode in sample.isMultiple(of: 2) ? ["raw", "nio", "http"] : ["http", "nio", "raw"] {
					try await measure(
						mode: mode,
						slow: slow,
						sample: sample,
						allocations: allocations,
						clock: ContinuousClock()
					)
				}
			}
		}
	}

	private func measure(
		mode: String,
		slow: Bool,
		sample: Int,
		allocations: Bool,
		clock: some Clock<Duration>
	) async throws(any Error) {
		let length = 4_194_304
		let (ready, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
		try await BridgeConnectionFixture.withPair { stream, loop in
			defer { signal.finish() }
			if mode == "http" {
				let router = Router(context: PeerRequestContext.self)
				router.get("/") { _, _ in
					Response(
						status: .ok,
						body: .init(contentLength: length) { writer in
							for _ in 0..<(length / 16_384) {
								try await writer.write(ByteBuffer(repeating: 42, count: 16_384))
							}
							try await writer.finish(nil)
						}
					)
				}
				let responder = router.buildResponder()
				let logger = Logger(label: "http-performance")
				let http = try HTTPConnectionHandler(responder: responder, logger: logger)
				try await TCPChannelBridge(limits: .init(pendingWriteBytes: 65_536)).withChannel(
					stream: stream,
					on: loop,
					setup: { channel in
						http.setup(channel: channel).map { value in
							signal.yield(())
							return value
						}
					},
					body: { await http.http.handle(value: $0, logger: logger) }
				)
			} else {
				let header = "HTTP/1.1 200 OK\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
				if mode == "raw" {
					signal.yield(())
					while try await stream.receive() != nil {}
					try await stream.writeAll(Array(header.utf8))
					for _ in 0..<(length / 16_384) {
						try await stream.writeAll(Array(repeating: 42, count: 16_384))
					}
					try await stream.finishSending()
				} else {
					try await TCPChannelBridge(limits: .init(pendingWriteBytes: 65_536)).withChannel(
						stream: stream,
						on: loop,
						setup: { channel in
							BridgeConnectionFixture.setup(channel).map { value in
								signal.yield(()); return value
							}
						},
						body: { connection in
							try await connection.executeThenClose { inbound, writer in
								for try await _ in inbound {}
								try await writer.write(ByteBuffer(string: header))
								try await connection.channel.flushAndWaitForWrites()
								for _ in 0..<(length / 16_384) {
									try await writer.write(ByteBuffer(repeating: 42, count: 16_384))
									try await connection.channel.flushAndWaitForWrites()
								}
								writer.finish()
								try await connection.channel.closeFuture.get()
							}
						}
					)
				}
			}
		} client: { stream in
			var readiness = ready.makeAsyncIterator()
			#expect(await readiness.next() != nil)
			let request = Array("GET / HTTP/1.1\r\nHost: performance.ts.net\r\n\r\n".utf8)
			if allocations {
				MallocInterposerSwift.initialize()
				MallocInterposerSwift.hook()
			}
			let uptime = ProcessInfo.processInfo.systemUptime
			let start = clock.now
			do {
				try await stream.writeAll(request)
				try await stream.finishSending()
				var header: [UInt8] = []
				var bodyBytes = 0
				var receivedHead = false
				while let bytes = try await stream.receive(maximumLength: 16_384) {
					var offset = 0
					if !receivedHead {
						while offset < bytes.count, !receivedHead {
							header.append(bytes[offset]); offset += 1
							receivedHead = header.suffix(4).elementsEqual([13, 10, 13, 10])
							guard header.count <= 4096 else { throw NodeError.internalFailure }
						}
					}
					guard bytes[offset...].allSatisfy({ $0 == 42 }) else { throw NodeError.internalFailure }
					bodyBytes += bytes.count - offset
					if slow { try await clock.sleep(for: .milliseconds(1)) }
				}
				let elapsed = start.duration(to: clock.now)
				if allocations { MallocInterposerSwift.unhook() }
				#expect(bodyBytes == length)
				#expect(String(decoding: header, as: UTF8.self).hasPrefix("HTTP/1.1 200 OK"))
				if allocations {
					let stats = MallocInterposerSwift.getStatistics()
					#expect(stats.mallocCount > 0 && stats.mallocBytesCount > length)
					let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
					print(
						"BRIDGE_HTTP sample=\(sample) mode=\(mode) slow=\(slow) seconds=\(seconds) uptime=\(uptime) count=\(stats.mallocCount) bytes=\(stats.mallocBytesCount) payload=\(bodyBytes)"
					)
				}
			} catch {
				if allocations { MallocInterposerSwift.unhook() }
				throw error
			}
		}
	}
}
