// Copyright (c) Tailscale Inc & AUTHORS
// SPDX-License-Identifier: BSD-3-Clause

public import Hummingbird
public import NIOCore

/// Request metadata whose peer address comes from the accepted TCP stream.
/// Forwarding headers do not change this address. Pass `remoteAddress` to the
/// independently owned node's `whoIs(_:)` when a route needs the caller's
/// tailnet identity.
public struct PeerRequestContext: RequestContext, RemoteAddressRequestContext {
	public var coreContext: CoreRequestContextStorage
	public let remoteAddress: SocketAddress?
	public let localAddress: SocketAddress?

	public init(source: ApplicationRequestContextSource) {
		coreContext = .init(source: source)
		remoteAddress = source.channel.remoteAddress
		localAddress = source.channel.localAddress
	}
}
