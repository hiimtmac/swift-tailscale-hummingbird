// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import HTTPTypes
import HummingbirdCore
import NIOCore
@_spi(AdapterSupport) import TailscaleNIO

/// Retain its HTTP writer and framing, while bounding a streaming producer to
/// two chunks ahead of TCP: each chunk is handed to the framework writer before
/// the previous chunk's completion barrier is awaited. Waiting for every chunk
/// before producing the next serialized one event-loop round trip per 16 KiB and
/// limited a single sustained response to about 160 MiB/s on a direct path.
struct PacedResponseBodyWriter<Base: ResponseBodyWriter>: ResponseBodyWriter {
	var base: Base
	let channel: any Channel
	let chunkBytes: Int
	private var pending: EventLoopFuture<Void>?

	init(
		base: Base,
		channel: any Channel,
		chunkBytes: Int = 16_384
	) {
		precondition(chunkBytes > 0)
		self.base = base
		self.channel = channel
		self.chunkBytes = chunkBytes
	}

	@concurrent
	mutating func write(_ buffer: ByteBuffer) async throws(any Error) {
		var remaining = buffer
		while remaining.readableBytes > 0 {
			let chunk = remaining.readSlice(length: min(chunkBytes, remaining.readableBytes))!
			try await base.write(chunk)
			if let pending {
				do { try await pending.get() } catch { throw ChannelBridgeFailure.transport(error) }
			}
			pending = channel.flushWriteBarrier()
		}
	}

	@concurrent
	consuming func finish(_ trailingHeaders: HTTPFields?) async throws(any Error) {
		if let pending {
			do { try await pending.get() } catch { throw ChannelBridgeFailure.transport(error) }
		}
		try await base.finish(trailingHeaders)
		try await channel.flushAndWaitForWrites()
	}
}
