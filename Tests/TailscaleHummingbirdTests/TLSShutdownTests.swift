// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import NIOEmbedded
import NIOTLS
@_spi(AdapterSupport) import TailscaleNIO
import TailscaleTestSupport
import Testing

@Suite("TLS shutdown ordering", .timeLimit(.minutes(1)))
struct TLSShutdownTests {
	@Test(
		"Completed TLS shutdown drains its final alert; errors still close",
		arguments: ["clean", "half-closed", "write-failure", "timeout"]
	)
	func ordering(mode: String) async throws(any Error) {
		let loop = NIOAsyncTestingEventLoop()
		let channel = NIOAsyncTestingChannel(loop: loop)
		let held = HeldTLSWrites(eventLoop: loop)
		let drain = TLSShutdownDrain(eventLoop: loop)
		do {
			try await loop.submit {
				try channel.pipeline.syncOperations.addHandlers(held, drain, TLSShutdownObserver(drain: drain))
			}.get()
			try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 443))
			let closed = loop.makePromise(of: Void.self)
			let duplicate = loop.makePromise(of: Void.self)
			try await loop.submit {
				// Match NIOSSL: write/flush close_notify, fire shutdownCompleted,
				// then close in the same turn, before the asynchronous pump runs.
				channel.writeAndFlush(ByteBuffer(bytes: [21, 3, 3]), promise: nil)
				if mode != "timeout" {
					channel.pipeline.fireUserInboundEventTriggered(TLSUserEvent.shutdownCompleted)
				}
				if mode == "half-closed" {
					channel.close(mode: .output, promise: nil)
					channel.close(mode: .output, promise: nil)
				}
				channel.close(promise: closed)
				if mode == "timeout" {
					duplicate.succeed(())
					#expect(!channel.isActive)
					#expect(held.pending.value.isEmpty)
				} else {
					channel.close(promise: duplicate)
					#expect(channel.isActive)
					#expect(held.pending.value.count == (mode == "half-closed" ? 0 : 1))
					let barrier =
						mode == "half-closed" ? held.output.value.removeFirst() : held.pending.value.removeFirst()
					if mode == "write-failure" {
						barrier.fail(IntegrationProbeError.external("write failed"))
					} else {
						barrier.succeed(())
					}
				}
			}.get()
			if mode == "write-failure" {
				for future in [closed.futureResult, duplicate.futureResult] {
					await #expect(throws: IntegrationProbeError.external("write failed")) { try await future.get() }
				}
			} else {
				try await closed.futureResult.get()
				if mode != "timeout" { try await duplicate.futureResult.get() }
			}
			try await channel.closeFuture.get()
			#expect(!channel.isActive)
			#expect(try await channel.finish(acceptAlreadyClosed: true).isClean)
		} catch {
			await loop.shutdownGracefully()
			throw error
		}
		await loop.shutdownGracefully()
	}
}

/// Hold transport completions independently of the event loop. No sleeps or
/// scheduler races are needed to reproduce the asynchronous transport ordering.
private final class HeldTLSWrites: ChannelOutboundHandler, Sendable {
	typealias OutboundIn = ByteBuffer
	let pending: NIOLoopBoundBox<[EventLoopPromise<Void>]>
	let output: NIOLoopBoundBox<[EventLoopPromise<Void>]>

	init(eventLoop: any EventLoop) {
		pending = .makeBoxSendingValue([], eventLoop: eventLoop)
		output = .makeBoxSendingValue([], eventLoop: eventLoop)
	}

	func close(
		context: ChannelHandlerContext,
		mode: CloseMode,
		promise: EventLoopPromise<Void>?
	) {
		if mode == .output {
			if !output.value.isEmpty {
				promise?.fail(ChannelError.outputClosed)
			} else if let promise {
				output.value.append(promise)
			}
		} else {
			context.close(mode: mode, promise: promise)
		}
	}

	func write(
		context: ChannelHandlerContext,
		data: NIOAny,
		promise: EventLoopPromise<Void>?
	) {
		if let promise { pending.value.append(promise) }
	}
}
