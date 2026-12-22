# ARM CMake qualification, parked

One-off scripts referenced in this historical record (`docker-wrapper.py`,
`docker-wrapper-resume.py`, `qualify.py`, `resume-upstream-parity.py`) are preserved at base
revision `91dbf3e47ec7ae481c877e89e22c62cf0daf6d27`; they were not ported to XSH.

The native aarch64 Linux candidate at source commit
`6f9b5343d58ec9d8f2cac0f9997df603f6650225` has archive SHA-256
`4224a4dbaaf71d9b0700f72bac1025673cba313e9926e404fd6a3ab4bf622b1b`
and size 19,031,144 bytes. Its normal build and packaging completed on the
m1-max ARM Linux VM. The executable and unpacked sizes were 26,556,128 and
94,502,935 bytes; all size budgets passed.

The relocated basic suite and all 11 local network cases passed independently.
The conditional full run verified the 235 tracked source inputs in the saved
manifest, then passed fmt (21 tests), zstd, libjpeg-turbo and LLVM/Clang
configuration. Its upstream suite was running when the campaign was stopped;
it has no completion result. Upstream and parity later passed in a separate
resume run (below); the full locked-package qualification remains open. The local network checks used the prior locked reference image
`cmake-build-reference:1b83577-arm64` (Python 3.14.10/OpenSSL 3.5.10), so
qualification against the repaired packaged Python reference remains open too.

The runner and Docker adapter used for this conditional run are preserved here
with the manifest. The runner calls the normal qualification functions, limits
the upstream build parallelism to one, and selects the prior reference image
only for the local TLS server. The adapter maps `/src` mounts into the named
VM volume and caps child containers at one CPU and 2 GiB without added swap.
These are evidence tools, not production build changes.

The parked VM volume is `stuf148-cmake-arm-work`; the controller image was
`cmake-build-builder:1d05cfbb8083f5dd` (full fingerprint
`1d05cfbb8083f5dd2eb205ecbaf6f16424d59c78d6861cbaf87788d3d4259e88`).
The stopped controller `stuf148-cmake-arm-qualify-v2` and its upstream child
`eager_maathai` exited 137 on operator stop, with OOM false. No conclusion can
be drawn from their exit codes. Check the generation store for partial state
before resuming. The VM volume and the detached source checkout are retained
for this unfinished gate.

The conditional full x86 suite against the verified source-matched Python
overlay passed at evidence commit `a9baae716a`; the fully packaged locked
Python producer remains required for the final locked-image gate. Neither
conditional result authorizes production promotion.

## Upstream and parity resume, 2026-12-04

`resume-upstream-parity.py` reran only the unchanged `qualify.upstream` and
`qualify.parity` functions against the same candidate. It verified the 235
tracked source inputs and the candidate identity first, extracted a
digest-checked copy of the archive and did not activate a generation. The
controller `stuf148-cmake-arm-resume` used the parked builder image
`cmake-build-builder:1d05cfbb8083f5dd` on the m1-max ctrs VM, with one CPU and
512 MiB. `docker-wrapper-resume.py` keeps the parked volume mapping and caps
each child container at four CPUs and 8 GiB without added swap, the bound of
the full x86 qualification. The controller exited 0 after 2 minutes 42 seconds
(18:25:12 to 18:27:54 UTC).

- Upstream: the candidate executable SHA-256 was
  `bed4a4e22a8a3cdefa41f7a9c992e3b1347597bc778b8d8af1ec47dec06c2beb`. It
  executed 85 tests and 84 passed. `kwsys.testDynamicLoader` failed in both the
  candidate and the unmodified static-PIE baseline, as on x86.
- Parity: the candidate and reference graph and archive suites passed. Three of
  the four compared outputs differ: `ninja build/build.ninja`,
  `ninja-file-api.json` and `make-file-api.json`. These are a subset of the
  differences recorded for the parked run; the dependency-order hunk in
  `ninja-file-api.json` no longer appears.

Neither suite starts the local TLS server, so this result does not depend on
the builder's Python. The full ARM qualification against the repaired packaged
Python remains open. The stale `.candidate-*` and `upstream-qualification-*`
directories left by the operator stop are still in the VM volume.
