// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

@_spi(AdapterSupport) import TailscaleHTTPS
import TailscaleTestSupport
import Testing

@Suite("Hummingbird managed HTTPS renewal", .timeLimit(.minutes(1)))
struct ManagedCertificateAdapterTests {
	@Test("The adapter serves certificates before and after renewal")
	func renewal() async throws(any Error) {
		try await ManagedCertificateTestSupport.withRenewal { manager, root, renew in
			let probe = try ManagedHTTPAdapterProbe(manager: manager)
			try await manager.ready()
			try await probe.verify(root: root)
			try await renew()
			try await probe.verify(root: root)
		}
	}
}
