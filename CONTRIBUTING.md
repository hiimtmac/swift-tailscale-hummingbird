# Contributing to swift-tailscale-hummingbird

This package is part of the swift-tailscale family and follows the core [contributing guide](https://github.com/hiimtmac/swift-tailscale/blob/main/CONTRIBUTING.md): its scope rules, one concept per pull request, reference-behavior and difference rules, and the Swift language and safety rules. Read it before opening a pull request.

## Set up a checkout

The `Makefile` includes the shared targets from a `swift-tailscale` checkout beside this one (`../swift-tailscale`; override with `CORE=…`):

```sh
git clone https://github.com/hiimtmac/swift-tailscale.git ../swift-tailscale
make help
```

## Required checks

```sh
make build test   # debug build and tests
make lint
```

Sibling `swift-tailscale` packages resolve from GitHub `main`. To build a change that spans packages, clone the others beside this one and `export TAILSCALE_LOCAL_DEPS=1`, which selects those checkouts.

Select sanitizer and release runs (`make test-asan test-tsan test-release`) by the core [required checks](https://github.com/hiimtmac/swift-tailscale/blob/main/CONTRIBUTING.md#required-checks).

Say in the pull request what you ran. Changes that need a matching core change land together with it.

## Licensing and security

Contributions are accepted under the package's [BSD-3-Clause license](LICENSE). Report vulnerabilities privately through the repository's **Security** tab (**Report a vulnerability**), not in public issues.
