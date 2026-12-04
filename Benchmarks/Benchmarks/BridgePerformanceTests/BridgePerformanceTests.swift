// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Benchmark
import MallocInterposerSwift
import NIOCore
import PlatformFoundation
import Tailscale
@testable import TailscaleHummingbird
@_spi(AdapterSupport) import TailscaleNIO
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("TCP bridge allocation and timing comparison", .serialized, .timeLimit(.minutes(2)))
struct BridgePerformanceTests {
	@Test(.enabled(if: ProcessInfo.processInfo.environment["SWIFT_TAILSCALE_BRIDGE_ALLOCATIONS"] == "1"))
	func comparison() async throws(any Error) {
		// Run this test alone, serially, with the reviewed allocator interposer
		// preloaded. No counters are active in ordinary or sanitizer validation.
		MallocInterposerSwift.initialize()
		MallocInterposerSwift.hook()
		let control = Array(repeating: UInt8(17), count: 65_536)
		blackHole(control)
		MallocInterposerSwift.unhook()
		let positive = MallocInterposerSwift.getStatistics()
		#expect(positive.mallocCount > 0 && positive.mallocBytesCount >= 65_536)
		print("BRIDGE_CONTROL count=\(positive.mallocCount) bytes=\(positive.mallocBytesCount)")
		let environment = ProcessInfo.processInfo.environment
		let samples = Int(environment["SWIFT_TAILSCALE_BRIDGE_SAMPLES"] ?? "6")!
		let iterations = Int(environment["SWIFT_TAILSCALE_BRIDGE_ITERATIONS"] ?? "64")!
		let mode = environment["SWIFT_TAILSCALE_BRIDGE_MODE"]
		precondition(samples > 0 && iterations > 0 && (mode == nil || mode == "raw" || mode == "nio"))
		for sample in 0..<samples {
			for bridge in sample.isMultiple(of: 2) ? [false, true] : [true, false] {
				if let mode, (mode == "nio") != bridge { continue }
				try await measure(bridge: bridge, sample: sample, iterations: iterations)
			}
		}
	}

	private func measure(
		bridge: Bool,
		sample: Int,
		iterations: Int
	) async throws(any Error) {
		try await BridgeConnectionFixture.withPair { stream, loop in
			if bridge {
				try await TCPChannelBridge().withChannel(
					stream: stream,
					on: loop,
					setup: BridgeConnectionFixture.setup,
					body: { connection in
						try await connection.executeThenClose { inbound, writer in
							for try await buffer in inbound { try await writer.write(buffer) }
							writer.finish()
							try await connection.channel.closeFuture.get()
						}
					}
				)
			} else {
				while let bytes = try await stream.receive(maximumLength: 16_384) {
					try await stream.writeAll(bytes)
				}
				try await stream.finishSending()
			}
		} client: { stream in
			let payload = (0..<65_536).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ ($0 >> 8)) }
			for _ in 0..<4 { try await exchange(stream: stream, payload: payload) }
			let clock = ContinuousClock()
			MallocInterposerSwift.initialize()
			MallocInterposerSwift.hook()
			let startUptime = ProcessInfo.processInfo.systemUptime
			let start = clock.now
			do {
				for _ in 0..<iterations { try await exchange(stream: stream, payload: payload) }
			} catch {
				MallocInterposerSwift.unhook()
				throw error
			}
			let elapsed = start.duration(to: clock.now)
			MallocInterposerSwift.unhook()
			let stats = MallocInterposerSwift.getStatistics()
			let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
			print(
				"BRIDGE_MEASURE sample=\(sample) mode=\(bridge ? "nio" : "raw") seconds=\(seconds) uptime=\(startUptime) iterations=\(iterations) count=\(stats.mallocCount) bytes=\(stats.mallocBytesCount)"
			)
			try await stream.finishSending()
			#expect(try await stream.receive() == nil)
		}
	}

	private func exchange(
		stream: borrowing TCPStream,
		payload: [UInt8]
	) async throws(NodeError) {
		try await stream.writeAll(payload)
		var offset = 0
		while offset < payload.count {
			guard let bytes = try await stream.receive(maximumLength: payload.count - offset) else {
				throw .connectionReset
			}
			guard bytes.enumerated().allSatisfy({ $0.element == payload[offset + $0.offset] }) else {
				throw .internalFailure
			}
			offset += bytes.count
		}
	}
}
