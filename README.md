# swift-tailscale-hummingbird

Serve Hummingbird 2 routes on a tailnet address. [Getting started](Sources/TailscaleHummingbird/TailscaleHummingbird.docc/HummingbirdGettingStarted.md).

## At a glance

Hummingbird's README example, moved from `127.0.0.1` onto the tailnet. The router and its routes stay as they are. Set `TS_AUTHKEY` to an [auth key](https://login.tailscale.com/admin/settings/keys) and run it. The node joins your tailnet as `hello`, and peers can open `http://hello:8080/hello`.

```diff
 import Hummingbird
+import NIOPosix
+import Tailscale
+import TailscaleHummingbird

 // create router and add a single GET /hello route
 let router = Router()
 router.get("hello") { request, _ -> String in
     return "Hello"
 }
-// create application using router
-let app = Application(
-    router: router,
-    configuration: .init(address: .hostname("127.0.0.1", port: 8080))
-)
-// run hummingbird application
-try await app.runService()
+// join the tailnet as "hello"
+let node = try TailscaleNode(configuration: .init(hostname: "hello"), authKey: NodeConfiguration.authKey())
+async let _ = node.run()
+// serve the router on the node's tailnet address
+let server = HTTPServer(
+    at: .init(address: try await node.ipv4Address(), port: 8080),
+    handler: try HTTPConnectionHandler(responder: router.buildResponder())
+)
+try await server.run(node: node, on: MultiThreadedEventLoopGroup.singleton)
```

This is the shortest path, with no error handling, shutdown, peer identity or HTTPS. [Getting started](Sources/TailscaleHummingbird/TailscaleHummingbird.docc/HummingbirdGettingStarted.md) covers each of those.

[Third-party notices](THIRD-PARTY-NOTICES.md)
