// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

import Synchronization

/// One reference is shared by the responder closures; Atomic itself is noncopyable.
final class ExampleCounter: Sendable {
	private let value = Atomic<UInt>(0)

	func next() -> UInt {
		value.wrappingAdd(1, ordering: .sequentiallyConsistent).oldValue
	}
}
