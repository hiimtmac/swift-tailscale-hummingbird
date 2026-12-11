# Hummingbird transport measurements

This development-only package owns the raw TCP, NIO and Hummingbird timing and allocation probes. The adapter target does not depend on the benchmark framework; these measurement targets belong to this example package.

The root Tailscale package has no benchmark dependency; its component workloads live in the separate `Benchmarks/` package. Consumers of the root package do not resolve or compile the benchmark framework. This example selects the framework explicitly for its measurement probes while retaining the production library boundary. See [the core benchmark package](../../swift-tailscale/Benchmarks/README.md).

Build with `swift test --package-path Benchmarks --no-parallel -c release` from this package's root. Ordinary tests skip the probes. Set `SWIFT_TAILSCALE_BRIDGE_HTTP_VALIDATION=1` to validate all fast/slow HTTP payloads without allocation hooks. For actual allocation measurements, use the built `swift-tailscale-hummingbird-benchmarksPackageTests.xctest`, set `SWIFT_TAILSCALE_BRIDGE_ALLOCATIONS=1` and `SWIFT_TAILSCALE_BRIDGE_HTTP_ALLOCATIONS=1`, and preload its adjacent `libMallocInterposerSwift.so`. Pass `--testing-library swift-testing --no-parallel --filter BridgePerformanceTests`. The positive allocator control must pass.

Run only one validation or measurement command at a time. The sanitizer runner recognizes this package and checks its runtime/test objects; its TSan cache is shared serially with the adapter using the same compiler and instrumentation settings. Never preload the allocation interposer for sanitizers.
