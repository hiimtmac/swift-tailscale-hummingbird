# Agent and contributor rules

This file is the short form of this package's rules for coding agents and contributors. Also read [CONTRIBUTING.md](CONTRIBUTING.md) and the core [contributing guide](https://github.com/hiimtmac/swift-tailscale/blob/main/CONTRIBUTING.md).

## Package

`TailscaleHummingbird` serves Hummingbird 2 routes on a tailnet address.

`Sources/` holds the adapter, `Tests/` its Swift Testing suites, `Benchmarks/` its measurements, and `Validation/HummingbirdHello` an external-consumer package. It depends on [swift-tailscale](https://github.com/hiimtmac/swift-tailscale) for the node and shared transport; keep behavior that every adapter needs in core, not here.

## Package-specific rules

- Graceful shutdown cancels in-flight requests, as Hummingbird does; keep the documented shutdown and TLS behavior consistent with the DocC articles.

## Ask before

- adding `unsafe` code, a dependency, or a public API change;
- introducing a behavior that differs from the reference or the framework's own conventions without a demonstrated need;
- changing a reviewed provider or fork pin;
- weakening a language setting, a benchmark guard or baseline, or a test assertion;
- skipping a required check.

## Swift rules

The core [coding policy](https://github.com/hiimtmac/swift-tailscale/blob/main/docs/CODING.md) is binding here too; this is its short form.

- Swift 6 language mode, complete concurrency checking, strict memory safety and the `Lifetimes` experimental feature; Swift 6.4 minimum. Never use `@unchecked Sendable`, `nonisolated(unsafe)`, `@preconcurrency`, unsafe lifetime overrides, `unsafeFlags` or diagnostic-silencing flags. Fix the design; if that seems impossible, stop and ask.
- No `unsafe` code without maintainer agreement and a measured need.
- Structured concurrency: child tasks in task groups, no unstructured `Task {}` or `Task.detached` except at a documented top-level entry point, no Dispatch, completion handlers or Combine. Timers, timeouts and retries take an injected `Clock`; public convenience entry points supply `ContinuousClock`.
- Prefer `NIOAsyncChannel` over futures; await futures with `get()` or `getAbandoningOnCancel()`, never `wait()`.
- `Mutex` and `Atomic` for synchronization; `Span`/`RawSpan` and `InlineArray` over unsafe pointers, `Data` and temporary arrays for bytes.
- Typed throws. Untyped `throws` only where the framework's protocol or closure requires it. Propagate errors to the owner; a tolerated failure uses `do`/`catch` with the reason, or `try?` with the reason in a comment above it when the catch would hold only that comment. Preserve the original error through cleanup.
- Swift-native public API: async/await, `AsyncSequence`, typed throws, initializers with defaults, cooperative cancellation; no builder chains or `Result` returns. Public names must not collide with the framework's own types; qualify an ambiguous name as `Module::Name`, never `Module.Name`.
- Import Foundation as `PlatformFoundation` and the C library as `PlatformLibc` (products of `swift-tailscale`), not `Foundation`, `FoundationEssentials`, `Glibc` or `Darwin`.
- Logging follows swift-log library practice: never construct `Logger(label:)`; accept `logger: Logger = .current` and log at `info` or below.
- Prefer instance methods and extensions with a natural receiver; one substantive type per file; each parameter of a multi-parameter declaration on its own line. `swift format` owns layout.
- Swift Testing only (`@Test`, `#expect`), not XCTest. Timing-dependent tests use a manual clock.
- Every Swift file except manifests, generated sources and DocC examples starts with the `// Copyright (c) Tailscale Inc & AUTHORS` / `// SPDX-License-Identifier: BSD-3-Clause` header. Ported code keeps its original notices, and upstream license texts go in `THIRD-PARTY-NOTICES.md`.
- Dependencies are pinned in `Package.swift`: forks by exact revision, other packages by reviewed ranges. A library's lockfile never reaches its consumers, so the package tracks no `Package.resolved`.
- Sibling `swift-tailscale` packages are `.sibling("…")` requirements on their GitHub `main`; `TAILSCALE_LOCAL_DEPS=1` builds the checkouts beside this one instead.

## Checks

The `Makefile` includes the shared targets from a `swift-tailscale` checkout beside this one (`../swift-tailscale`; override with `CORE=…`). For every code change:

```sh
make build
make test     # narrow with FILTER=... while iterating, but finish with the full run
make lint     # swift format lint --strict
```

Add `make test-release` for code changes, `make test-asan` for buffer, parser and hostile-input code, and `make test-tsan` for actors, tasks, locks and shared state ([required checks](https://github.com/hiimtmac/swift-tailscale/blob/main/CONTRIBUTING.md#required-checks)). A filter that selects no tests is not a pass; report exactly what ran, and keep failed results rather than rerunning until green. A change that needs a matching core change lands together with it.

## Documentation

Public documents describe the current design and why it was chosen: no task numbers, approval dates or work history. Keep DocC articles next to the code they describe and links working from a fresh clone.
