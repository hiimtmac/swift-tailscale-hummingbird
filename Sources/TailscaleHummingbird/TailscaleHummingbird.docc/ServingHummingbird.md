# Serving Hummingbird on a tailnet

How the adapter replaces Hummingbird's TCP server, owns connections, bounds response bodies and adds TLS around an unchanged `Application`.

## Overview

Hummingbird is built on SwiftNIO channels. A tailnet node does not hand out NIO socket channels: its userspace TCP stack yields a noncopyable `TCPStream` that is valid only inside the scope that accepted it. The `TailscaleNIO` channel bridge (`TCPChannelBridge`) closes the gap. It wraps a borrowed stream in a NIO channel, installs the protocol pipeline before any input is delivered, and runs two pumps that move bytes between the stream and the channel. When the scope ends the pumps are cancelled and joined before the stream is released, so no NIO object can outlive the socket.

`Application` builds its server from an `HTTPServerBuilder`: a child channel that sets up each connection's pipeline, and a server service built from it. ``HummingbirdCore/HTTPServerBuilder/tailscale(node:port:transportSecurity:configuration:maximumConnections:limits:gracefulShutdownTimeout:onListening:)`` keeps Hummingbird's HTTP/1.1 child channel, so `Application`'s responder, request IDs, `Date` and `Server` headers and error handling run unchanged, and replaces the server with a tailnet listener and a fixed number of accept workers in a throwing task group.

## Ownership and shutdown

- The node and the NIO event-loop group belong to their owners; the server neither starts nor stops them. Add the node's service to the application, which starts its services before the server and stops them after it.
- The server owns its listeners and every accepted connection. Cancelling it stops acceptance, cancels the connection workers and joins them before the listeners are released. A node restart closes the listeners; the server listens again once the node runs.
- With a managed certificate the server waits for the first certificate before listening, so early connections are not refused; a certificate failure ends the server with that error.
- A failing connection is logged at debug level and isolated. A listener failure, or a failure to clean up, ends the server with an error instead of retrying a failed accept forever.
- A connection with no request in progress for `idleTimeout` (60 seconds by default) is closed, so idle or slow peers cannot hold every connection slot. Pass an HTTP/1.1 configuration with `idleTimeout: nil` to keep a connection until the peer closes it or the server stops.
- Graceful shutdown cancels in-flight requests at once unless `gracefulShutdownTimeout` is set. With a timeout, every connection receives Hummingbird's quiesce event: an idle keep-alive connection closes at once and a busy one after its current response. Connections accepted during the drain are closed without a response, and those still open when the timeout ends are cancelled.

HTTP/2 and HTTP upgrades are outside this adapter's scope.

## Response bodies

`Application` writes a response as an OS socket allows: a buffered body is one write, a streamed body is a series of writes that suspend while the channel is unwritable, and the connection may close in the same event-loop turn as the last write. The bridge instead bounds the bytes it holds for each connection (64 KiB by default, through the `limits` argument) and fails a write that does not fit. The adapter installs the bridge's write slicing below TLS and HTTP:

1. The channel turns unwritable one slice (`min(16.5 KiB, limit / 3)`) below the byte limit, so Hummingbird's async writer suspends a streaming producer before the bridge is full.
2. A larger write is passed on in slices while the channel is writable and the rest is held back. Slices share the response's storage, so nothing is copied.
3. A full close waits, for at most 10 seconds, until held-back bytes have entered TCP, so a body handed to the writer is not cut short by the close that follows it.

A streaming route is therefore suspended while the bridge holds about 48 KiB and the node's TCP send buffer and the peer's window are full; a buffered body is held once, by its own buffer, while it is sent. Delivery means the local TCP stack accepted the bytes, not that the peer acknowledged them. These bounds cover transport storage only; applications must bound their own request collection and queues.

## TLS

The builder's `transportSecurity` takes a `TransportSecurity<TLSConfiguration>` from `TailscaleHTTPS` (import it to use the TLS cases): `.plaintext` (the default), `.custom(configuration)` for fixed NIOSSL credentials, or `.managed(certificate)` for a running `ManagedCertificate` the node acquires and renews. One value selects one mode, so conflicting choices cannot be expressed. A custom configuration that NIOSSL rejects throws ``TailnetServerConfigurationError/tls(_:)`` when the builder is created. With a managed certificate, each handshake presents the current certificate, so renewal needs no restart.

Client trust and hostname checks are the client's responsibility. On the server side the adapter keeps three behaviors that a plain bridge would lose:

- The channel exposes synchronous options, so NIOSSL can see that the bridge supports remote half-closure. A client that half-closes after sending its request still receives the full response.
- When the application closes, a handler above TLS turns remote half-closure off, so NIOSSL completes its shutdown on the client's `close_notify` instead of reporting an unclean shutdown. The bridge's close still delivers the final encrypted alert, like a socket close.
- Cancellation closes at once: scope cleanup bypasses protocol handlers that could otherwise wait for a peer that stopped reading. A failed handshake closes through the pipeline, whose close waits at most 10 seconds for queued bytes to enter TCP.
