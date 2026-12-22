# cmake-build

`make clean` removes the root build outputs and transient build, Rust, and phase outputs.
It preserves installed dependencies and unrelated scratch files and refuses symlinked
build directories.

Relocatable CMake 4.4.5 distribution for `x86_64-unknown-linux-musl`,
`aarch64-unknown-linux-musl`, and `aarch64-apple-darwin` (native Apple Silicon
macOS build with the Xcode SDK toolchain and Mach-O audit), built with the
pinned LLVM toolchain.

## Commands

```sh
make lint                                   # xsht check over build.xsh, scripts and tests
make test                                   # XSH test suite and portable acceptance tests
make coverage                               # XSH test suite with line coverage in .work/tmp/coverage/coverage.json
make test-native                            # prepared native audit and TLS checks (after fetch and prepare)
make fetch TARGET=x86_64-unknown-linux-musl   # also: build, package, verify (qualify), repro (reproduce), clean
sh bootstrap/buildlib-tasks build.xsh doctor --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-tasks build.xsh fetch --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-tasks build.xsh test --target x86_64-unknown-linux-musl --suite basic
sh bootstrap/buildlib-tasks build.xsh test --target x86_64-unknown-linux-musl --suite parity
sh bootstrap/buildlib-tasks build.xsh test --target x86_64-unknown-linux-musl --suite network
sh bootstrap/buildlib-tasks build.xsh test --target x86_64-unknown-linux-musl --suite projects,upstream
sh bootstrap/buildlib-tasks build.xsh package --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-tasks build.xsh qualify --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-tasks build.xsh reproduce --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-tasks build.xsh benchmark --target x86_64-unknown-linux-musl
```

`make test` needs only `make setup`. `make test-native` runs the prepared native checks and needs
`fetch` and `prepare` for the native target first; the TLS dependency gate checks the locked,
vendored Cargo graph offline without Docker.
`package` creates a candidate archive; `qualify` runs the project and upstream
suites and qualifies the extracted archive before activation. `benchmark`
requires a qualified generation, an unmodified musl baseline, and host `strace`.
It writes the measured report and checks size and memory budgets after five runs.
An unmeasured memory baseline can be established only with its recorded archive.

## Verification

- CI runs `make test` on the runner. After it prepares the x86_64 Linux phases, `make test-ci` runs
  the native checks in the builder image without network and fails if a prepared phase is missing.
- CI reuses the native build phases across edits confined to `tests/`. The full suite runs after
  native phase preparation. Changes to the build sources and native fixtures change the phase cache key.
- `tests/commands_test.xsh` exercises CLI arguments, exit codes, doctor, fetch cache
  checks and release admission. `tests/inputs_test.xsh` checks locks, acquisition, byte identity,
  safe extraction, tree digests and patch inventory.
- `tests/sandbox_test.xsh`, `tests/audit_test.xsh`, and the prepared-native `tests/native_test.xsh`
  check network, toolchain, ELF/Mach-O and dependency boundaries. `tests/phases_test.xsh` and
  `tests/benchmark_test.xsh` check build phase records, invalidation, budgets and benchmark
  admission and accounting.
- `tests/phases_test.xsh` checks archive and generation contracts. `make verify` separately
  qualifies real archives and project consumers.
- The shipped CMake, CTest, and CPack CLI contracts are exercised by the basic, project, and upstream
  qualification suites under `tests/`. Certificate trust and network behavior have their own suite.
- `build.xsh benchmark` measures declared command workloads and size and memory limits on qualified
  candidate and reference archives. Its prerequisites and baselines are in [Building and qualification](docs/building.md).
- `sources.lock.json` records the upstream artifacts and digests. The tracked license notices are under `licenses/`.

## Layout

- `Makefile` — `build`, `verify`, `lint`, `clean`, `fetch`, `package`, and `repro` map to `build.xsh` phases; `TARGET` is a Rust target triple.
- `build.xsh` — argument parsing and dispatch only.
- `scripts/targets_lib.xsh` — supported targets taken from Buildlib, plus their CPU baselines.
- `scripts/inputs_lib.xsh` — repository rules over Buildlib lock loading, content-addressed cache and safe extraction.
- `scripts/phases_lib.xsh` — input-fingerprinted phase records and generations.
- `scripts/*_lib.xsh` — sandbox, toolchain, sysroot, CMake, Rust/TLS, ELF/Mach-O audit, package,
  qualify, reproduce, benchmark and Darwin areas.
- `scripts/measure_peak.c` — Linux peak-RSS helper compiled at use with the pinned toolchain.
- `bootstrap/` — pinned Buildlib XSH bootstrap and runtime locks.
- `sources.lock.json` — upstream sources, toolchains, and reference binaries.
- `bootstrap.lock.json` — pinned Alpine and Debian image indexes, apks, and Rust components.
- `tests/` — XSH test suite and acceptance fixtures.

## Documentation

- [Roadmap and current status](docs/roadmap.md)
- [Building and qualification](docs/building.md)
- [Build measurements](docs/build-system.md)
- [CMake executable performance](docs/performance.md)
- [x86-64 memory baseline](docs/performance-baseline-x86_64.md)
- [ARM executable performance](docs/performance-aarch64.md)
- [ARM memory baseline](docs/performance-baseline-aarch64.md)
- [Earlier x86-64 performance results](docs/performance-legacy-x86_64.md)
- [Earlier ARM performance results](docs/performance-legacy-aarch64.md)
- [Rustls release-profile study](docs/performance-rust-release.md)
- [Optimization level study](docs/performance-o2.md)
- [Size-oriented optimization study](docs/performance-oz.md)
- [ThinLTO provenance probe](docs/performance-thinlto.md)
- [Section garbage collection study](docs/performance-gc.md)
- [LLVM reconfiguration CPU profile](docs/profiles/llvm-reconfigure.md)
- [Initial performance analysis](docs/performance-analysis.md)
- [Dependency inventory](docs/dependencies.md)
- [Development environment](docs/DEVELOPMENT.md)
- [Shared build library adoption](docs/buildlib-adoption.md)
- [Qualification results](docs/qualification.md)
- [CI and prereleases](docs/ci-and-releases.md)
- [Laputa integration](docs/laputa-integration.md)

## Build rules

- Every downloaded byte is pinned by sha256 and size and is verified on both
  cache read and cache write. Never lock on first fetch.
- All scratch, caches, downloads, and build trees live under `.work/`. Never
  use `/tmp` or `$TMPDIR`; export `TMPDIR=$PWD/.work/tmp` for builds.
- A phase is reused only when its input fingerprint and its output tree digest
  both match. A killed phase never leaves a completion record.
- Targets build natively on their own machine. No emulation anywhere.
- No formatters. Commits are Conventional Commits with the workstream scope.
