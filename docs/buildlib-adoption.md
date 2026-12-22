# Buildlib adoption

cmake-build uses the shared Buildlib XSH modules through the vendored bootstrap files
`bootstrap/buildlib-tasks` and `bootstrap/xsht`, pinned with their locks
`bootstrap/buildlib-tasks.lock` and `bootstrap/xsht-runtime.lock`. The bootstrap acquires the
pinned static XSH runtime and the extracted, digest-checked Buildlib module archive into the user
cache; no repository vendors those modules.

## What this repository uses from Buildlib

- `locks`: source, bootstrap and budget lock loading and verified file checks.
- `hashing`: SHA-256 of files and bytes.
- `targets`: Linux target descriptions and native target selection.
- `locks.Input`, `safe_extract.extract`, `release_assets.create_archive`, and `elf_file`: archive
  writing, safe extraction and ELF hardening checks.
- `archive`, `fs`, `process`, `json`, `net`, `hash` and the other standard XSH modules for the
  controller itself.

Repository policy remains local in `scripts/*_lib.xsh`: targets and CPU baselines, the locked
input cache, tree digests, patch inventory, phase records and generations, toolchain and sysroot
rules, ELF and Mach-O policy, package inventory, qualification drivers, budgets and benchmark
accounting. `scripts/measure_peak.c` is the Linux peak-RSS helper, compiled at use with the pinned
toolchain.

## Updating the pin

1. Update `bootstrap/buildlib-tasks.lock` with the new Buildlib release archive URL, size and
   SHA-256, and the matching module records from the Buildlib release. Update the XSH runtime
   record in the same lock and in `bootstrap/xsht-runtime.lock` when the runtime revision changes.
2. Keep all lock records on the same runtime source revision; `tests/controller_test.xsh` checks
   agreement.
3. Run `make lint` and `make test`, then a native `make build` and `make verify` to confirm the
   extracted modules and phase fingerprints.
4. Do not vendor Buildlib modules into this repository; the bootstrap provisions them from the
   verified cache for hosts and sealed containers.
