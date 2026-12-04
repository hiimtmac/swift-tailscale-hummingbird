# Getting started with Hummingbird over Tailscale

Add the adapter to a package, bind a Hummingbird router to a tailnet address and shut it down in the right order.

## Overview

`TailscaleHummingbird` lets a Hummingbird 2 application accept HTTP/1.1 connections from tailnet peers without opening an operating-system socket. The node runs a userspace TCP stack; the adapter hands each accepted TCP stream to Hummingbird's own parser, router and response writer through the `TailscaleNIO` channel bridge. Your routes, middleware and request contexts stay ordinary Hummingbird code.

The adapter requires Swift 6.4 and a Linux or Apple 26 SDK.

## Add the dependency

Depend on `swift-tailscale-hummingbird` and select its `TailscaleHummingbird` product. The package also owns `HTTPServerService` for lifecycle composition.

```swift
.package(path: "path/to/swift-tailscale-hummingbird")
```

## Serve a router

Run the node in a sibling structured task and wait until it is authorized before binding:

```swift
import Hummingbird
import NIOCore
import Tailscale
import TailscaleHummingbird

let router = Router(context: PeerRequestContext.self)
router.get("/") { _, context in
    "Hello \(context.remoteAddress?.ipAddress ?? "unknown")"
}
let handler = try HTTPConnectionHandler(responder: router.buildResponder())
let server = HTTPServer(
    at: .init(address: try await node.ipv4Address(), port: 8080),
    handler: handler,
    maximumConnections: 64
)
try await server.run(node: node, on: eventLoops)
```

Each ``HTTPServer`` binds one address. To serve IPv4 and IPv6, run two servers that share the node, handler and event-loop group. `maximumConnections` bounds how many connections are served at once; further peers wait in the node's bounded listener backlog. The `onListening` callback of ``HTTPServer/run(node:on:onListening:)`` runs once the listener is bound.

## Identify the peer

``PeerRequestContext`` exposes the local and remote addresses of the accepted TCP stream. That address comes from the authenticated tailnet connection, so HTTP forwarding headers cannot change it. Ask the node who it belongs to with `whoIs(_:)`, whose `SocketAddress` overload comes from `TailscaleNIO`:

```swift
router.get("/") { request, context in
    guard let address = context.remoteAddress, let caller = try await node.whoIs(address) else {
        throw HTTPError(.forbidden)
    }
    return "Hello, \(caller.user.displayName)"
}
```

The answer names the device, its owner and the capabilities the tailnet policy grants it toward this node; look it up per request rather than caching it. Network access and application authorization are separate decisions; routes and middleware still decide what a peer may do. A custom context can be used instead, as long as its source is Hummingbird's `ApplicationRequestContextSource`.

## Stop the server

Cancel the task running `server.run(node:on:)`. The server stops accepting, cancels in-flight requests, joins every connection and then releases the listener. It never shuts down the node or the event-loop group; shut those down after the server task has returned. Per-connection failures are logged and do not stop the server; listener and cleanup failures are thrown to the owner.

To give a Service Lifecycle `ServiceGroup` this ownership, wrap the server in ``HTTPServerService``; see `TailscaleServiceLifecycle`. Graceful group shutdown cancels accepted requests unless you pass `gracefulShutdownTimeout:`, which lets in-flight responses finish first, as Vapor's drain does.

## Bring your own acceptance policy

``HTTPConnectionHandler/handle(stream:on:)`` serves a single stream your code already accepted. The stream is borrowed, so ownership stays with your accept loop.

## Try the example

`Validation/HummingbirdHello` is a standalone package that consumes only the public products. From a checkout:

```sh
swift run --package-path Validation/HummingbirdHello Hello
```

Set `TS_AUTHKEY` for unattended enrollment or follow the printed login URL; `TS_CONTROL_URL` selects another control server such as Headscale. The example never prints the key. The `Validation/AsyncHTTPClientFetch` client in `swift-tailscale-async-http-client` and core's `Validation/HTTP/URLSessionFetch` call it from another node.
