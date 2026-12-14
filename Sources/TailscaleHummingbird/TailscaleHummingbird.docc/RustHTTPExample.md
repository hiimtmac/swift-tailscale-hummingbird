# Rust HTTP example parity

The routes and responses of tailscale-rs's Axum example, reproduced on Hummingbird and checked against the pinned Rust code.

## Overview

tailscale-rs ships no HTTP framework adapter with tests. Its HTTP surface is `examples/axum/main.rs`: an Axum router served on the userspace TCP listener, which returns bundled static assets and a shared POST counter. The Rust listener passes its owned userspace stream to the framework's async I/O traits. This project keeps the same application behavior while using NIO's channel pipeline and structured task ownership; see <doc:ServingHummingbird>.

The Swift routes live in the standalone `Validation/HummingbirdHello` example (`ExampleRoutes`) together with the original `www` assets; the parity and lifecycle tests in `Tests/TailscaleHummingbirdTests` use identical copies of the routes and assets. The Vapor adapter's Hello example serves the same routes.

## Responses

| Request | Response |
| --- | --- |
| `GET /index.html` | The original HTML bytes, `text/html` |
| `GET /assets/index.css` | The original CSS bytes, `text/css` |
| `GET /assets/Tailscale_icon_reversed.png` | The original PNG bytes, `image/png` |
| Missing asset or directory | 404, body `not found`, `text/plain; charset=utf-8` |
| `GET /` | Empty 404: the Rust wildcard route does not match the root |
| `POST /count` | The *previous* value, starting with `{"count": 0}`, `text/plain; charset=utf-8` |
| `HEAD`, or a method the route does not accept | The reference status and content type with an empty body; 405 for a method mismatch |

Query strings, percent-encoded file names and parent-directory paths are part of the comparison. Paths are percent-decoded as Axum's `Path` extractor does: a malformed escape such as `%zz` stays literal (404), an encoded `/` selects a nested asset, and invalid UTF-8 such as `%FF` is a 400 with Axum's rejection text. FoundationEssentials has no bare percent decoder, so the example carries a small standard-library one rather than importing full Foundation. The route loads a fixed manifest once into immutable `ByteBuffer`s, so a request path never becomes a file-system read. A path is tried as a named asset and then as `path/index.html`; an unknown extension is served as `application/octet-stream`. MIME selection covers only the example's files; this is not a general file server.

## The counter

Rust stores the counter in `Arc<AtomicUsize>` and calls sequentially consistent `fetch_add`, returning the old value. Swift's route closures share a `Sendable` reference holding `Atomic<UInt>`, and `wrappingAdd(1, ordering: .sequentiallyConsistent).oldValue` keeps both the previous-value response and wrapping arithmetic.

```swift
let previous = counter.value.wrappingAdd(1, ordering: .sequentiallyConsistent).oldValue
```

Two fresh servers each return exactly the set 0...31 under concurrent POSTs, which shows that state is per server and that no increment is lost.

## Reference behavior

The Swift routes follow Rust exactly; there is no recorded difference. Two framework details needed explicit handling to get there:

- Hummingbird frames `HEAD` responses itself, which already matches Axum.
- Hummingbird's default error body is JSON. A small middleware restores Axum's method-mismatch and root fallbacks.

The fixture records the tailscale-rs revision it was generated from, and the SHA-256 of `main.rs`, `Cargo.lock` and each asset.

## Validation

The Swift tests compare the adapter's responses with the committed fixture `Tests/TailscaleHummingbirdTests/Fixtures/axum-responses.json`. The maintainers generate that fixture by extracting the Rust handlers and router verbatim into a separate offline Rust process, checking every resolved crate against the reference lockfile, and recording its 21 responses; the same fixture is shared with the Vapor adapter.

`--write` does not refresh the asset copies. Live acceptance runs the example listener next to the pinned Go peer over direct and forced-DERP paths, for both address families:

```sh
# From this package, with swift-tailscale checked out beside it (or CORE=<checkout>).
make interop SCENARIO=tcp-bridge ARGS='--runner <TailscaleHummingbirdTests runner> --application'
```

`--grpc-runner <runner>` adds the shared-node gRPC composition to the same fixture. `--application` cannot be combined with the timed diagnostics.
