# Serve HTTP over a tailnet

This standalone example uses the public `TailscaleHummingbird` product to serve the Rust Axum example through ordinary Hummingbird routes on the embedded node's IPv4 address, port 8080. `/index.html` serves the original bundled page, CSS and PNG; `POST /count` returns the previous shared counter, starting at zero. The original page branding is retained for byte-for-byte reference comparison.

From this package's root:

```sh
swift run --package-path Validation/HummingbirdHello Hello
```

Set `TS_AUTHKEY` in the process environment for unattended enrollment, or follow the printed login URL. `TS_CONTROL_URL` optionally selects a Headscale server whose certificate is trusted by the platform. The example uses a fresh, ephemeral node named `hummingbird-example`; it does not require an installed Tailscale daemon. A deployed service should persist its node identity as described in [Running a node](../../../swift-tailscale/Sources/Tailscale/TailscaleSystems.docc/Articles/RunningANode.md#manage-identity).

After `Serving http://…:8080/index.html` appears, run the [AHC Fetch example](../../../swift-tailscale-async-http-client/Validation/AsyncHTTPClientFetch) from another terminal with a separate browser enrollment (or pass `--auth-key-file` to the client for unattended enrollment):

```sh
swift run --package-path ../swift-tailscale-async-http-client/Validation/AsyncHTTPClientFetch fetch tailnet \
  http://hummingbird-example:8080/index.html
```

The tailnet must permit client traffic to TCP port 8080. Use the printed numeric address or the server's full MagicDNS name if the short name is unavailable or ambiguous. An existing device connected with the official Tailscale client can also request the same URL. SIGINT/SIGTERM stop the HTTP service, cancel and join requests, then shut down the node and finally the event loops. Listener readiness is printed after binding; enrollment alone does not make the HTTP endpoint ready.

The [URLSession Fetch example](../../../swift-tailscale/Validation/HTTP/URLSessionFetch) uses this same server on Apple. Each client package contains only its own Fetch executable; neither depends on Hummingbird. The disposable-tailnet runner accepts the independently built Hello and Fetch paths.

`/bytes/:count` streams 1–1,048,576 deterministic bytes in bounded chunks for the clients' validation and performance modes. `Hello --socket` serves the same routes on OS loopback at port 8080 without enrolling a node. Clients use `fetch direct` for that comparison. The default remains embedded tailnet networking.

The library's focused tests retain server lifecycle, TLS and direct/DERP coverage; performance tooling lives in the separate [Benchmarks example](../../Benchmarks).

Missing assets return status 404 with `not found`. The root `/` is an empty 404, matching Axum's catch-all route. HTML/CSS/PNG use the reference content types; the counter deliberately returns JSON-shaped text with `text/plain; charset=utf-8`. Each process owns its counter. Concurrent requests increment it exactly once.

The optional `TailscaleServiceLifecycle` product owns the HTTP listener through `HTTPServerService`. Its `endpoint` property waits for binding; `shutdown()` withdraws readiness and joins cleanup without stopping a separately owned node or event-loop group. See [composition](../../../swift-tailscale-service-lifecycle/Sources/TailscaleServiceLifecycle/TailscaleServiceLifecycle.docc/ServerComposition.md).
