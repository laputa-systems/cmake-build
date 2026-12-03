# Expat CMake candidate qualification

This candidate gate checks whether the pinned Expat Rust static library can
serve CMake's XML parser while sharing one final Rust archive with the pinned
Rustls static library. It is an investigation recipe; the regular CMake build
continues to use its existing providers.

## Inputs and run

The gate expects the normal native qualification phases to have completed for
the target. It uses the pinned `chemicalpeace/expat-parity` source at
`ba46312c72485ad706c6fb65f08f3965165acd58` and applies the tracked
`tests/expat_candidate/fixtures/expat-parity-pymem-buffer.patch`. That patch is
also recorded at python-build commit
`da25b677ea604bef7efec364d58a04cad6a2ecf8`, in
`rust-cpython/tests/fixtures/expat-parity-pymem-buffer.patch`; its SHA-256 is
`23492d55b5fafa631ac0ce557511086b7da351970269f3193af40bc4e55c0bec`.
Rustls comes from the locked `0.15.7` source and archive.

On a native Linux builder with the regular qualification phase available,
clone the Expat donor at that exact revision, then run:

```sh
sh bootstrap/buildlib-run -- tests/expat_candidate/qualify.py \
  --target x86_64-unknown-linux-musl \
  --expat-source /path/to/clean/expat-parity
```

Use `aarch64-unknown-linux-musl` on a native ARM64 builder. The qualification
script refuses a cross target, a dirty or mismatched donor, a different patch,
and missing regular build phases. It mounts the source inputs and completed
phase tree read-only into the sealed network-isolated builder. New outputs are
written under `.work/tmp/expat-cmake-<target>-*`.

## Checks

The recipe first links CMake against separate Expat and Rustls archives and
requires the known duplicate `__rustc::__rdl_alloc_error_handler` failure.
It then builds a candidate aggregate archive containing both Rust libraries,
configures CMake against that archive, and verifies that its XML symbol set
covers the bundled CMake Expat archive. It builds `cmake`, `ctest`, `cpack`,
and `CMakeLibTests`, runs `CMakeLib.testXMLParser`, runs CTest's TGZ and ZIP
CPack consumers, and packages a small installed-file fixture with TGZ.

## Existing x86_64 evidence

The original split-archive CMake link failed with the duplicate allocator
handler. Building Expat and Rustls with the same pinned Rust toolchain did not
remove the collision. A single aggregate archive linked CMake, CTest,
`CMakeLibTests`, and CPack. Its 83 `XML_*` definitions covered all 67 bundled
CMake Expat definitions, with one allocator error handler. The real
`CMakeLib.testXMLParser` test passed. These results were obtained in the
Threadripper CMake consumer build using the pinned CMake 4.4.5 source and
Rustls 0.15.7. The tracked recipe is intended to reproduce the split failure
and candidate checks. Its final sealed mount layout has passed both Cargo
builds and CMake configure on x86_64, but the clean `CMakeLibTests` compile was
interrupted at 531 of 1,065 objects during campaign winddown. That run did not
reach either link result or the XML and CPack CTests. The earlier manual proof
above is separate evidence; rerun the documented recipe before treating the
tracked gate as passing. Native ARM64 qualification also remains pending.
