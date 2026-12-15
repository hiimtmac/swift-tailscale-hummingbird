// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Hummingbird
import Logging
import NIOCore
import NIOPosix
@_spi(TestSupport) import Tailscale
import TailscaleHummingbird
@_spi(TestSupport) import TailscaleTestSupport
import Testing

@Suite("Hummingbird connection admission", .timeLimit(.minutes(1)))
struct AdmissionTests {
	@Test("Three simultaneous clients share two bounded workers")
	func boundedWorkers() async throws(any Error) {
		let loops = MultiThreadedEventLoopGroup(numberOfThreads: 1)
		do {
			try await BridgeNodeFixture.withNode { node in
				let endpoint = try await SocketEndpoint(address: node.ipv4Address(), port: 8098)
				let state = AdmissionState()
				let (entered, entry) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(3))
				let (sent, sentSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(3))
				let (release, releaseSignal) = AsyncStream<Void>.makeStream()
				let (ready, readySignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
				defer { entry.finish(); sentSignal.finish(); releaseSignal.finish(); readySignal.finish() }
				let router = Router(context: PeerRequestContext.self)
				router.get("/") { _, _ in
					await state.enter()
					entry.yield(())
					for await _ in release {}
					await state.leave()
					return "served"
				}
				let application = try Application(
					router: router,
					server: .tailscale(
						node: node,
						at: endpoint,
						maximumConnections: 2,
						onListening: { _ in readySignal.yield(()) }
					),
					eventLoopGroupProvider: .shared(loops),
					logger: Logger(label: "admission")
				)
				try await withThrowingTaskGroup(of: Void.self) { group in
					defer { releaseSignal.finish(); group.cancelAll() }
					group.addTask { try await application.run() }
					var readiness = ready.makeAsyncIterator()
					#expect(await readiness.next() != nil)
					for _ in 0..<3 {
						group.addTask {
							try await node.withTCPConnection(to: endpoint) { stream in
								try await stream.writeAll(Array("GET / HTTP/1.1\r\nHost: proof\r\n\r\n".utf8))
								try await stream.finishSending()
								sentSignal.yield(())
								var response: [UInt8] = []
								while let bytes = try await stream.receive() { response.append(contentsOf: bytes) }
								#expect(String(decoding: response, as: UTF8.self).hasSuffix("served"))
							}
						}
					}
					var sentRequests = sent.makeAsyncIterator()
					for _ in 0..<3 { #expect(await sentRequests.next() != nil) }
					var entries = entered.makeAsyncIterator()
					for _ in 0..<2 { #expect(await entries.next() != nil) }
					#expect(await state.active == 2)
					releaseSignal.finish()
					// All three client scopes finish; the server remains independently alive.
					for _ in 0..<3 { try await group.next() }
					#expect(await state.maximum == 2)
					#expect(await state.completed == 3)
					group.cancelAll()
					try await group.waitForAll()
				}
				try await node.withTCPListener(at: endpoint) { _ in }
			}
		} catch {
			do {
				try await loops.shutdownGracefully()
			} catch {
				Issue.record(error)
			}
			throw error
		}
		try await loops.shutdownGracefully()
	}
}
