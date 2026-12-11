// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import NIOCore
import Synchronization

/// The active HTTP channels of one server, so a graceful shutdown can let
/// in-flight requests finish. Draining sends each channel Hummingbird's
/// quiesce event: an idle connection closes at once and a busy one after its
/// current response. Channels that register while draining are quiesced on
/// registration, so the still-accepting listener cannot keep the server busy.
final class ConnectionDrain: Sendable {
	private struct State {
		var channels: [ObjectIdentifier: any Channel] = [:]
		var draining = false
		var nextWaiter = 0
		var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
	}

	private let state = Mutex(State())

	/// Call on the channel's event loop once its HTTP handlers are installed.
	func register(_ channel: any Channel) {
		let draining = state.withLock { state in
			state.channels[ObjectIdentifier(channel)] = channel
			return state.draining
		}
		if draining { Self.quiesce(channel) }
	}

	/// Called when the channel closes.
	func remove(_ channel: any Channel) {
		let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
			state.channels[ObjectIdentifier(channel)] = nil
			guard state.channels.isEmpty else { return [] }
			defer { state.waiters = [:] }
			return Array(state.waiters.values)
		}
		for waiter in waiters { waiter.resume() }
	}

	/// Quiesces every active channel and every later one.
	func start() {
		let channels = state.withLock { state in
			state.draining = true
			return Array(state.channels.values)
		}
		for channel in channels { Self.quiesce(channel) }
	}

	/// Returns when no channel is active, or when the caller is cancelled.
	func waitUntilIdle() async {
		let id = state.withLock { state in
			defer { state.nextWaiter += 1 }
			return state.nextWaiter
		}
		await withTaskCancellationHandler {
			await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
				let resume = state.withLock { state in
					if state.channels.isEmpty || Task.isCancelled { return true }
					state.waiters[id] = continuation
					return false
				}
				if resume { continuation.resume() }
			}
		} onCancel: {
			state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
		}
	}

	private static func quiesce(_ channel: any Channel) {
		channel.pipeline.fireUserInboundEventTriggered(ChannelShouldQuiesceEvent())
	}
}
