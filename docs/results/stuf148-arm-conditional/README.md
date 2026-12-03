# ARM CMake qualification, parked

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
it has no completion result. Full upstream, parity and full qualification remain
open. The local network checks used the prior locked reference image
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
