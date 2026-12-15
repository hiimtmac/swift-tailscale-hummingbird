// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

/// A tailnet server configuration that cannot be used.
public enum TailnetServerConfigurationError: Error {
	/// NIOSSL rejected the custom TLS configuration.
	case tls(any Error)
}
