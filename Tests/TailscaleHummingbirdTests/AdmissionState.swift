// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

/// Async route state needs no synchronous lock. Keep the admission test's
/// counters independent of the retained Swift 6.4.1 Mutex/TSan diagnostic.
/// All concurrent requests remain active.
actor AdmissionState {
	private(set) var active = 0
	private(set) var maximum = 0
	private(set) var completed = 0

	func enter() {
		active += 1
		maximum = max(maximum, active)
	}

	func leave() {
		active -= 1
		completed += 1
	}
}
