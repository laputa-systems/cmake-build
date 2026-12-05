# Development environment

cmake-build runs its controller on a pinned Python 3.15 with the pinned
`laputa-buildlib` wheel, provisioned by the vendored
[buildlib bootstrap](https://github.com/laputa-systems/buildlib/blob/main/docs/bootstrap.md).
No distribution Python, `uv`, or `pip` is required for the documented `make` gates; the shim
downloads and verifies the interpreter and the wheel by size and SHA-256.

```sh
sh bootstrap/buildlib-run -- build.py controller-test
sh bootstrap/buildlib-run -- -c 'import sys, buildlib; print(sys.version, buildlib.__file__)'
```

Arguments after `--` go to Python. Verified hosts: Apple Silicon macOS 27+ and Linux with musl
>= 1.2.5 (Alpine, Debian 13, Ubuntu 26.04 with the `musl` package). On glibc hosts without a
compatible musl loader (Ubuntu 24.04) the shim uses a pinned `uv` binary and uv's upstream
CPython, verified by uv's metadata.

`make` runs the controller through the shim (`PYTHON ?= sh bootstrap/buildlib-run --`). The
sealed builder containers and the benchmark runtime still run `build.py` under the pinned Alpine
Python; `buildsys` admits the wheel from `.work/cache` there, so populate the cache with the shim
(or `make fetch`) before those contexts run.

## One-command setup

```sh
make setup          # or: sh scripts/setup-dev
make lint test
```

`scripts/setup-dev` is idempotent. It installs the distribution packages below on a verified
Linux distribution, installs the pinned `uv` for development tooling, syncs the locked
development dependencies, and checks that the bootstrap brings up Python and the wheel. It fails
clearly on an unverified distribution.

| Package (Linux) | Consumer |
| --- | --- |
| `curl`, `ca-certificates` | `buildlib-run`, `scripts/setup-dev`, and `build.py fetch` downloads |
| `tar`, `xz-utils` | archive extraction (`buildlib-run`, `setup-dev`, `safe_extract`) |
| `git` | release provenance, the reproduction test |
| `make` | the documented `make` gates |
| `musl` (Ubuntu 26.04, Debian 13) | the python-build interpreter branch of `buildlib-run` |

`make setup` also installs the pinned `uv` and, on Linux, the locked `jaq` from
`sources.lock.json`, verified by size and SHA-256. `make test` runs the portable controller
checks, including the project suites that read upstream JUnit reports with `jaq`; CI injects the
same locked binary.

## Portable and prepared native checks

`make test` is the portable scope: every `tests/controller/test_*.py` module except
`test_native_*`, plus the host Git reproduction test. It needs only `make setup` (and `jaq` on
macOS).

`make test-native` is the prepared native integration scope: the ELF hardening audit against
the pinned toolchain (`test_native_audit.py`) and the Rustls dependency gate over the vendored
Cargo graph (`test_native_tls.py`). For musl targets the host check runs Cargo with the locked musl
loader. It reads Cargo's shared libraries from the locked Alpine packages and the same fleet Alpine
layer used by the builder. The layer supplies the Graviola libcurl; Cargo links its Git and SSH
crypto statically. Prepare the native target with Docker before running the check:

```sh
make fetch                                   # vendors the native Rustls graph
sh bootstrap/buildlib-run -- build.py prepare   # builds the pinned toolchain and sysroot
make test-native
```

Without that preparation it fails on the missing toolchain or cache object; it never skips. CI's
`make test-ci` runs both scopes in the sealed builder after the native build.

On macOS, install the Xcode command line tools (`xcode-select --install`) for the native
toolchain and provide `jaq` on `PATH` (for example `brew install jaq`); everything else comes
from the bootstrap and `make setup`.

## Development tools

`make lint` runs Ruff and ty, pinned in `uv.lock` and installed by `make setup`. They are
development-only, not controller runtime dependencies. `make coverage` and the benchmark targets
assume the same development environment.

## Optional tools

- `perf-gate-ready` gates benchmark timings; without it the benchmark harness reports the timing
  as deferred and non-gating.
- A native toolchain matching `bootstrap.lock.json`, Docker, and `kache` are required for
  `make build|verify|repro|test-native`; none are needed for `make lint test` once `make setup` has
  installed `jaq`.

See [buildlib-adoption.md](buildlib-adoption.md) for how the bootstrap and shared helpers were
adopted, and [building.md](building.md) for the locked build chain.
