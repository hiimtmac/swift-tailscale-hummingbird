# Serving Hummingbird on a tailnet

How the adapter owns connections, paces response bodies and adds TLS around an unchanged Hummingbird responder.

## Overview

Hummingbird is built on SwiftNIO channels. A tailnet node does not hand out NIO socket channels: its userspace TCP stack yields a noncopyable `TCPStream` that is valid only inside the scope that accepted it. The `TailscaleNIO` channel bridge (`TCPChannelBridge`) closes the gap. It wraps a borrowed stream in a NIO channel, installs the protocol pipeline before any input is delivered, and runs two pumps that move bytes between the stream and the channel. When the scope ends the pumps are cancelled and joined before the stream is released, so no NIO object can outlive the socket.

``HTTPConnectionHandler`` builds Hummingbird's public HTTP/1.1 child-channel pipeline on that channel around any `HTTPResponder`. ``HTTPServer`` adds a tailnet listener and a fixed number of accept workers in a throwing task group.

## Ownership and shutdown

- The caller runs and owns the node and the NIO event-loop group. Neither type starts or stops them.
- ``HTTPServer/run(node:on:onListening:)`` owns the listener and every accepted connection. Cancelling it stops acceptance, cancels the connection workers and joins them before the listener is released.
- A failing connection is logged at debug level and isolated. A listener failure, or a failure to clean up, ends `run` with an error instead of retrying a failed accept forever.
- A connection with no request in progress for `idleTimeout` (60 seconds by default) is closed, so idle or slow peers cannot hold every connection slot. Pass `idleTimeout: nil` to keep a connection until the peer closes it or the server is cancelled.
- The adapter uses Hummingbird's child-channel API, not `Application.run()`. Application services, startup and shutdown hooks and the automatic `Date` and `Server` headers are not invoked; add the middleware you need explicitly. Each request still gets its own ID, as with `Application.run()`: the handler adds `hb.request.id` to a copy of its logger, so `context.id` works, and binds that logger as `Logger.current` while the request is served. `context.id` reads that metadata, so the logger's handler must keep metadata (swift-log's no-op handler discards it).

HTTP/2 and HTTP upgrades are outside this adapter's scope.

## Response pacing

The bridge bounds the bytes it holds for each connection (64 KiB by default, through the `limits` argument). A response body larger than that would otherwise fail the write. An internal `PacedResponseBodyWriter` wrapper paces the body instead:

1. Each body buffer is split into chunks of at most 16 KiB (half the bridge limit when the limit is smaller).
2. A chunk is handed to Hummingbird's writer, and only then does the writer wait for the *previous* chunk's TCP write completion.
3. `finish` waits for the last chunk and then for every queued write.

At most two chunks are ahead of TCP, so a returned `write` has at most one chunk still queued and a returned `finish` means every byte has entered the local TCP stack. That is not a remote acknowledgement: if the connection fails just afterwards, the last chunk may not arrive, as with any buffered writer. Waiting for every chunk before producing the next one cost one event-loop round trip per chunk and limited one sustained response to about 161 MiB/s on a direct path; the two-chunk pipeline measured 196 MiB/s with 16% less CPU.

The response head is flushed without a completion wait so the body producer can start immediately. A response cancelled at exactly that moment, for example by server shutdown, may deliver nothing; one cancelled later delivers its head and then EOF.

These bounds cover transport storage only. A producer that already owns a large body keeps that buffer while its chunks are sent, and applications must bound their own request collection and queues.

## TLS

``HTTPConnectionHandler/init(responder:logger:limits:idleTimeout:transportSecurity:)`` takes a `TransportSecurity<TLSConfiguration>` from `TailscaleHTTPS` (import it to use the TLS cases): `.plaintext` (the default), `.custom(configuration)` for fixed NIOSSL credentials, or `.managed(certificate)` for a running `ManagedCertificate` the node acquires and renews. One value selects one mode, so conflicting choices cannot be expressed. A custom configuration that NIOSSL rejects throws ``HTTPConnectionHandler/ConfigurationError/tls(_:)``. With a managed certificate, ``HTTPServer/run(node:on:onListening:)`` waits for the first certificate before listening and throws a certificate failure as its body failure.

Client trust and hostname checks are the client's responsibility. On the server side the adapter keeps three behaviors that a plain bridge would lose:

- The channel exposes synchronous options, so NIOSSL can see that the bridge supports remote half-closure. A client that half-closes after sending its request still receives the full response.
- When the application closes, a handler above TLS turns remote half-closure off, so NIOSSL completes its shutdown on the client's `close_notify` instead of reporting an unclean shutdown. The bridge's close still delivers the final encrypted alert, like a socket close.
- A failed handshake or cancellation closes at once. Scope cleanup bypasses protocol handlers that could otherwise wait for a peer that stopped reading, and no close waits on the peer.
