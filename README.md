# swift-tailscale-hummingbird

Serve Hummingbird 2 applications on a tailnet address. [Getting started](Sources/TailscaleHummingbird/TailscaleHummingbird.docc/HummingbirdGettingStarted.md).

## At a glance

Hummingbird's README example, moved from `127.0.0.1` onto the tailnet. The router, its routes and the `Application` stay as they are; only the server changes. Set `TS_AUTHKEY` to an [auth key](https://login.tailscale.com/admin/settings/keys) and run it. The node joins your tailnet as `hello`, and peers can open `http://hello:8080/hello`.

```diff
 import Hummingbird
+import Tailscale
+import TailscaleHummingbird
+import TailscaleServiceLifecycle

 // create router and add a single GET /hello route
 let router = Router()
 router.get("hello") { request, _ -> String in
     return "Hello"
 }
+// join the tailnet as "hello"
+let node = try TailscaleNode(configuration: .init(hostname: "hello"), authKey: NodeConfiguration.authKey())
 // create application using router
-let app = Application(
+var app = try Application(
     router: router,
-    configuration: .init(address: .hostname("127.0.0.1", port: 8080))
+    server: .tailscale(node: node, port: 8080)
 )
+// the application runs the node before its server and stops it after
+app.addServices(NodeService(node))
 // run hummingbird application
 try await app.runService()
```

`NodeService` comes from [swift-tailscale-service-lifecycle](https://github.com/hiimtmac/swift-tailscale-service-lifecycle). This is the shortest path, with no peer identity or HTTPS. `runService()` shuts down gracefully on SIGINT and SIGTERM. [Getting started](Sources/TailscaleHummingbird/TailscaleHummingbird.docc/HummingbirdGettingStarted.md) covers each of those.

[Third-party notices](THIRD-PARTY-NOTICES.md)
