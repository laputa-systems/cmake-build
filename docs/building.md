# Building and qualification

The host needs Docker, `kache`, and `jaq`; Python comes from the vendored buildlib bootstrap.
Build a target on the matching native architecture; cross-architecture emulation is not used.
All local work, including downloaded inputs and build outputs, lives under `.work/`. Set
`TMPDIR` to `.work/tmp` before running builds.

```sh
mkdir -p .work/tmp
export TMPDIR="$PWD/.work/tmp"
make fetch TARGET=x86_64-unknown-linux-musl
sh bootstrap/buildlib-run -- build.py prepare --target x86_64-unknown-linux-musl
make test-native                             # prepared native audit and TLS checks
sh bootstrap/buildlib-run -- build.py test --target x86_64-unknown-linux-musl --suite basic
sh bootstrap/buildlib-run -- build.py test --target x86_64-unknown-linux-musl --suite parity
sh bootstrap/buildlib-run -- build.py test --target x86_64-unknown-linux-musl --suite network
sh bootstrap/buildlib-run -- build.py test --target x86_64-unknown-linux-musl --suite projects,upstream
sh bootstrap/buildlib-run -- build.py package --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-run -- build.py qualify --target x86_64-unknown-linux-musl
sh bootstrap/buildlib-run -- build.py reproduce --target x86_64-unknown-linux-musl
```

Replace the target with `aarch64-unknown-linux-musl` on an aarch64 host. The
`aarch64-apple-darwin` target builds natively on Apple Silicon macOS with the
Xcode SDK toolchain and the pinned LLVM 23.1.4 macOS ARM64 distribution; it
uses the Apple IDN resolver through ICU and runs the `basic` qualification
suite plus the Mach-O audit instead of the container suites. The
fetch step downloads pinned sources, toolchains, and test inputs and verifies
their size and SHA-256 on both download and reuse. See [DEVELOPMENT.md](DEVELOPMENT.md) for the
one-command setup and the interpreter the bootstrap selects. The build runs in the pinned
Alpine container with networking disabled. The network suite uses an isolated
local server and a separate explicit internet check.

## Shared build library

Lock loading, input fetching, target descriptions, archive writing, and the ELF
hardening check come from `laputa-buildlib`, which is standard-library-only. It
is pinned twice, to the same wheel: `pyproject.toml` and `uv.lock` for `make
lint`, and the `buildlib-wheel` input in `sources.lock.json` for everything that
runs `build.py`. A controller test keeps the two pins equal.

`make` runs the controller through the vendored `bootstrap/buildlib-run`, which
provisions the pinned CPython and the wheel. The offline fleet Alpine builder uses owned CPython and CMake. Its `bootstrap_cmake_version` lock entry
is the expected version of the installed CMake executable. The builder
and the benchmark runtime run `python3 build.py` with `PYTHONPATH=/src`, so `buildsys` admits the wheel
from `.work/cache`. It verifies the cache object by size and SHA-256 and, when it
is missing, asks the shim for its already-verified copy rather than downloading
a second one (`buildsys/buildlib_wheel.py`). `fetch` and the shim both populate
that cache. The benchmark container sees only `buildsys/`, so `benchmark` also
mounts `sources.lock.json` and a copy of the wheel at the paths the module
expects. Change the version in `pyproject.toml`, run `uv lock`, update the
`buildlib-wheel` entry from the new `uv.lock` hash and the wheel size, and
re-vendor `bootstrap/` from the new buildlib tag.

Archives are written by `buildlib.release.create_archive`, which sorts entries
by relative path. For the same stage tree and source date the archive bytes
equal those of the earlier writer; the archive file mode is now 0644 instead of
0600. Moving the pinned wheel into the build inputs changes the `build_inputs`
list in `artifact.json`, so archives built before this change do not match
earlier qualification, reproduction, or memory-baseline evidence, and the
implementation digests in phase fingerprints change.

Hosted CI keys its cache of downloaded inputs on the locks and native target.
The controller verifies every restored object against the current pin before
use. Compiled phase caches still use the full source fingerprint.

`build` enables a persistent developer C/C++ cache in `.work/compiler-cache/`.
Qualification uses a separate uncached C/C++ build phase. All completed phases
are reused only when both their input fingerprints and output tree digests
match. `package` creates a candidate archive and detached candidate record.
`qualify` checks that archive, runs the project and upstream suites, and tests
the extracted bytes before atomically selecting the qualified generation.
Requalifying an existing archive atomically replaces its result record after
validating the stored archive and tree. A failed replacement leaves the
previous result record and active generation in place.
`reproduce` creates two separate clean build roots and compares their file
trees and archive bytes.

Qualification checks executable, unpacked, and archive sizes against the
target's committed budget before activation. It runs the project suite against
the extracted archive, including its packaged `ctest`. The upstream subset uses the extracted executable in an isolated
copy of the build tree, with the upstream test resources.

`sh bootstrap/buildlib-run -- build.py benchmark --target x86_64-unknown-linux-musl` runs five
interleaved repetitions on a native Linux host with `strace` installed. It
requires an active qualified generation and the unmodified musl baseline from
the upstream suite. The command writes [performance results](performance.md)
and compares size and CMake-image peak-memory measurements with
`release-budgets.json`. RSS excludes compiler and other child processes. The
configure runs use process tracing to read the image high-water mark at exit;
startup timing uses an untraced invocation and measures RSS separately. CPU time
includes waited child processes.
The [ARM baseline report](performance-aarch64.md) records its native run.
The [Rustls profile study](performance-rust-release.md) compares the smaller
candidate with the previous x86-64 release.
Existing limits are retained. When a target's memory baseline is unmeasured,
the recorded baseline archive can establish it for review and commit.
The native baseline workflow checks that historical archive against its own
recorded size limits; release qualification continues to use the current
candidate limits.
Memory baselines must carry the current RSS scope; earlier process-tree RSS
baselines are rejected because they could include launcher memory. The recorded archive digest identifies the
memory baseline; size limits can
be tightened separately when a smaller qualified build is measured.
The local `qualify` command enforces size limits. The native qualification
workflow also requires a measured memory baseline and a passing benchmark;
its memory results are bound to the archive and budget hashes.
Memory limits compare the median initial-configuration peak RSS against the
baseline, allowing for the baseline's observed range and the candidate's
interquartile range. A rejected measurement is written to
`.work/tmp/benchmark-rejected.md` and does not replace the accepted report.

The archive contains build metadata, file hashes, and third-party notices.
Qualification results, archive size and SHA-256 are detached because they are
known only after the archive bytes exist. See [qualification](qualification.md)
for the native test results and known differences from the reference.

## Owned Expat

CMake, CTest and CPack parse XML through
[expat-parity](https://github.com/laputa-systems/expat-parity), the owned Rust
Expat, instead of CMake's bundled `Utilities/cmexpat`. The pin is the
`expat-parity-source` entry in `sources.lock.json`: the GitHub archive of commit
`a34c6fb7b836cd098e325e8139358d55e0067c0a` (SHA-256
`a2e0d029208ed29a1b4f3e1d63ffe91df6e4e9a0daa405b9d0528f89396b96d6`, 4729674
bytes), the same commit python-build links into CPython's `pyexpat`.

`fetch --vendor-in-container` vendors the producer's crates with the Rust
standard library. The Linux build compiles the `expat-capi` staticlib with the
same sealed, offline `-Zbuild-std` toolchain as Rustls; the macOS build compiles
it with the pinned toolchain. Both Rust staticlibs bundle a Rust standard
library, and the tools link both. The two copies must be the same build, or the
link fails on duplicate runtime symbols such as `rust_eh_personality`. The
producer is therefore built with Rustls's release profile, overriding only the
producer workspace's `debug = 1`, and the build fails before configure when a
`libexpat.a` member outside the `expat` and `expat_capi` crates is missing
from `librustls_ffi.a`. The archive is installed as `lib/libexpat.a` with
the producer's `expat.h` headers, and CMake is configured with
`CMAKE_USE_SYSTEM_LIBRARY_EXPAT=ON`, `EXPAT_INCLUDE_DIR` and `EXPAT_LIBRARY`
pointing at it. The per-library variable is required: CMake derives
`CMAKE_USE_SYSTEM_EXPAT` from it and would otherwise force it off from
`CMAKE_USE_SYSTEM_LIBRARIES=OFF`. `Utilities/cmexpat` is deleted from the patched source before configure, so
a fallback to the bundled library cannot compile.

`buildsys/expat.py` holds the checks, and the build fails when any of them does:

- the installed archive must define `XML_ParserCreate` alongside `expat_capi`
  symbols and none of the C Expat internals `XmlPrologStateInit`,
  `XmlInitEncoding` and `XmlParseXmlDecl`;
- the linked `cmake`, `ctest` and `cpack` images (`llvm-nm --defined-only`)
  must contain none of those internals and must define `XML_ExpatVersionInfo`;
  `ctest` and `cpack` must define `XML_ParserCreate`, and any image that does
  must also carry `expat_capi` symbols. On Linux, `cmake` itself keeps only
  `XML_ExpatVersionInfo` for its version report: its XML readers belong to the
  Xcode and Visual Studio generators, which are not compiled there, and
  `--gc-sections` drops the rest;
- on Linux, each tool's link map must extract members of `libexpat.a` and must
  not name `cmexpat`;
- the dependency inventory requires `EXPAT::EXPAT` to reach exactly `cmake`,
  `ctest` and `cpack`; a reappearing `cmexpat` target is unclassified and fails.

The producer's crate closure is license-checked with Rustls and the standard
library; its texts are under `licenses/expat-parity/`, and `artifact.json`
records the closure under `expat_parity`.

The `basic` suite runs `tests/acceptance/basic/xml_operations.py` against the
staged distribution on every target. It covers the paths that parse XML:
`cmake --version=json-v1` reporting the system Expat 2.10.0; CTest measurements
written to `Test.xml` and JUnit; `ctest_submit` reading accepted, rejected and
malformed CDash responses from a local server; Cobertura coverage, including a
malformed file's error line; and the CPack IFW generator reading a `.qrc`
resource file and patching `Updates.xml`. The `upstream` subset adds
`CMakeLib` (`testXMLParser`), `CTestCoberturaCoverage`,
`CTestJacocoCoverage` and the `ctest_submit`, `ctest_test`, `ctest_memcheck`
and `CTestCommandLine` RunCMake tests. Test, JUnit, Xcode and Visual Studio
project files and the CPack generators only write XML through `cmXMLWriter`,
which does not use Expat.

To move the pin, update the entry from the new archive's size and SHA-256,
refresh `licenses/expat-parity/` from the producer's crate closure, and run the
`basic` and `upstream` suites on each target.

## Trace a dependency fix

For a Rustls source update, pin and verify the new `rustls-ffi-source` digest in
`sources.lock.json`. The digest is an input to the Rust vendor phase. Its output
digest is an input to the Rust static-library phase, whose output digest is an
input to the CMake build phase. A changed output invalidates its dependent
phase; an identical output can be reused. The archive's `artifact.json` lists
the locked build inputs, and the detached results bind qualification to the
archive SHA-256.

For the x86-64 prerelease at commit `58313ac`, the recorded Rustls lock digest
matches the vendor input and the archive metadata. The local phase records
also connect the vendor output to the static library and the static library to
CMake. A synthetic change to the source digest changed the vendor fingerprint;
no dependency fix or replacement artifact was built in this exercise.

After a real fix, build a new candidate, run the network and other qualification
suites on its exact archive, and require native qualification for both targets.
Run clean-build reproduction before publishing the replacement. Check each new
archive digest against its detached qualification results.
