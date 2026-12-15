# Getting started with Hummingbird over Tailscale

Add the adapter to a package and serve a Hummingbird `Application` on a tailnet address.

## Overview

`TailscaleHummingbird` lets a Hummingbird 2 application accept HTTP/1.1 connections from tailnet peers without opening an operating-system socket. The node runs a userspace TCP stack; the adapter replaces Hummingbird's TCP server with a tailnet listener and hands each accepted TCP stream to Hummingbird's own parser, router and response writer through the `TailscaleNIO` channel bridge. Everything else is an ordinary `Application`: routes, middleware, request contexts, services, `beforeServerStarts` processes, request IDs, the `Date` and `Server` headers and `runService()`.

The adapter requires Swift 6.4 and a Linux or Apple 26 SDK.

## Add the dependency

Depend on `swift-tailscale-hummingbird` and select its `TailscaleHummingbird` product. The examples below also run the node as one of the application's services with `NodeService`, from the `TailscaleServiceLifecycle` product of `swift-tailscale-service-lifecycle`.

```swift
.package(path: "path/to/swift-tailscale-hummingbird"),
.package(path: "path/to/swift-tailscale-service-lifecycle"),
```

## Serve an application

Pass `.tailscale(node:port:)` as the application's server and add the node's service to the application:

```swift
import Hummingbird
import Tailscale
import TailscaleHummingbird
import TailscaleServiceLifecycle

let router = Router(context: PeerRequestContext.self)
router.get("/") { _, context in
    "Hello \(context.remoteAddress?.ipAddress ?? "unknown")"
}
var app = try Application(
    router: router,
    server: .tailscale(node: node, port: 8080) { endpoint in
        print("Serving http://\(endpoint.address):\(endpoint.port)/")
    }
)
app.addServices(NodeService(node))
try await app.runService()
```

`Application` runs its services before the server and stops them after it, so the node starts first and stops last. The server reads the node's tailnet addresses once the node is online and listens on each of them; `onListening` reports every bound endpoint, again after a node restart rebinds it. To listen on one endpoint, such as a port chosen by the stack, use `.tailscale(node:at:)`. `maximumConnections` bounds how many connections are served at once; further peers wait in the node's bounded listener backlog. A connection with no request in progress for the HTTP/1.1 configuration's `idleTimeout` (60 seconds by default) is closed.

The tailnet server ignores the settings of `ApplicationConfiguration` that describe an OS socket (address, backlog, address reuse, connection delegate and Network-framework TLS options), and `Application`'s `onServerRunning` is not called, because there is no listening channel. `serverName` still sets the `Server` header.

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

The answer names the device, its owner and the capabilities the tailnet policy grants it toward this node; look it up per request rather than caching it. Network access and application authorization are separate decisions; routes and middleware still decide what a peer may do. A custom context can be used instead, as with any `Application`.

## Stop the application

Graceful shutdown (for example SIGTERM with `runService()`) stops the server first: it stops accepting, cancels in-flight requests, joins every connection and releases its listeners. The application's own services, such as the node, stop after it. Pass `gracefulShutdownTimeout:` to let in-flight responses finish first: idle keep-alive connections close at once, busy ones after their current response, and connections still open when the duration ends are cancelled. Cancelling the task that runs the application stops it at once. Per-connection failures are logged and do not stop the server; listener failures end the application with an error.

## Try the example

`Validation/HummingbirdHello` is a standalone package that consumes only the public products. From a checkout:

```sh
swift run --package-path Validation/HummingbirdHello Hello
```

Set `TS_AUTHKEY` for unattended enrollment or follow the printed login URL; `TS_CONTROL_URL` selects another control server such as Headscale. The example never prints the key. The `Validation/AsyncHTTPClientFetch` client in `swift-tailscale-async-http-client` and core's `Validation/HTTP/URLSessionFetch` call it from another node.
