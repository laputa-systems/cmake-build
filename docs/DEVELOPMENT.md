# Development environment

cmake-build runs its controller on the pinned XSH runtime with the pinned Buildlib XSH modules,
provisioned by the vendored [buildlib bootstrap](https://github.com/laputa-systems/buildlib/blob/main/docs/bootstrap.md).
No distribution Python, `uv`, `pip`, or CPython is required for the documented `make` gates.

```sh
sh bootstrap/buildlib-tasks build.xsh doctor --target x86_64-unknown-linux-musl
sh bootstrap/xsht test
```

Verified hosts: Apple Silicon macOS 27+ and Linux arm64/x86_64 (Ubuntu 24.04, Ubuntu 26.04,
Debian 13). `bootstrap/buildlib-tasks` and `bootstrap/xsht` acquire the pinned static XSH runtime
and extracted Buildlib modules into the user cache, verified by size and SHA-256.

## One-command setup

```sh
make setup          # or: sh scripts/setup-dev
make lint test
```

`scripts/setup-dev` is idempotent. It installs the distribution packages below on a verified
Linux distribution, installs the locked `jaq` from `sources.lock.json` (via the XSH controller),
and checks that the bootstrap resolves. It fails clearly on an unverified distribution.

| Package (Linux) | Consumer |
| --- | --- |
| `curl`, `ca-certificates` | bootstrap runtime/module acquisition and `build.xsh fetch` |
| `tar`, `xz-utils` | archive extraction |
| `git` | release provenance, the reproduction test |
| `make` | the documented `make` gates |

`make lint` runs `xsht check` over the controller, scripts and tests. `make test` runs the
portable XSH tests and fixture acceptance checks. `make test-native` runs the prepared native ELF
audit and the Rustls dependency gate over the vendored Cargo graph; for musl targets the host check
runs Cargo with the locked musl loader. It reads Cargo's shared libraries from the locked Alpine
packages and the same fleet Alpine layer used by the builder. Prepare the native target with Docker
before running the check:

```sh
make fetch                                   # vendors the native Rustls graph
sh bootstrap/buildlib-tasks build.xsh prepare --target x86_64-unknown-linux-musl
make test-native
```

Without that preparation it fails on the missing toolchain or cache object; it never skips in
`make test-native`. CI runs `make test` on the runner, then `make test-ci` runs the same native
checks in the builder image after the native build, because the runner has no musl loader for the
prepared toolchain.

## Optional tools

- A native toolchain matching `bootstrap.lock.json`, Docker, and `kache` are required for
  `make build|verify|repro|test-native`; none are needed for `make lint test` once `make setup` has
  installed the bootstrap cache and `jaq`.
- macOS host commands that configure upstream LLVM use the Xcode command-line tools' `python3`
  as the upstream `Python3_EXECUTABLE` input; see [dependencies](dependencies.md).

See [buildlib-adoption.md](buildlib-adoption.md) for how the bootstrap and shared helpers are used,
and [building.md](building.md) for the locked build chain.
