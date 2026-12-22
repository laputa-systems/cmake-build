# x86 CMake qualification with the packaged Python repair

One-off scripts referenced in this historical record (`make-dockerfile.py`,
`docker-bounded.sh`, `python-probe.sh`) are preserved at base revision
`91dbf3e47ec7ae481c877e89e22c62cf0daf6d27`; they were not ported to XSH.

On 2026-12-04, lisa ran `python3 build.py qualify --target
x86_64-unknown-linux-musl` to completion with exit status 0. The run started at
21:30:03 UTC and finished at 22:10:13 UTC. The source tree was evidence branch
`stuf148/x86-packaged-python-evidence` at
`5dab4da9eb7e108ce4d2b476d38aa79e5532f898`, which is `23bfcba4898d` plus a
Dockerfile-only replacement of the builder's CPython source. That branch is
preserved for evidence and is not for landing.

This is the exact-runtime x86 qualification required for STUF-148. It is not
either final locked-package gate: the production builder still takes CPython
from the owned-tools image, and the archive below was injected only for this
evidence run. No production generation or release was promoted from it.

## Inputs

The Python package was built in a standalone x86_64 Linux clone of python-build
at `0e98cc34485c44292e27b0be7e3cb4c7efc97b95`, with Graviola and
rustls-graviola from `laputa-systems/graviola` revision
`af681b3c6ddcc61b2aa450040a4263d81c528cfb`:

```sh
python3 backend/docker-linux.py --phase all \
  --target x86_64-unknown-linux-musl \
  --run-dir "$PWD/.work/tmp/python-package" \
  --jobs 4 \
  --source-revision "$(git rev-parse HEAD)"
```

The archive was `experimental-no-openssl-candidate.tar.gz`, 12,840,035 bytes,
SHA-256 `2f8fe41a887da890b37fb0410fc547246b8567af8ca61da74fd5a33b42e986fe`.
Its build and qualification containers used network mode `none`, locked image
digest `sha256:d56c381f961d307a21b3ca004cf1e3910f106644aefb1f43e654c8a56c4fd395`,
and exited 0. The regression report was complete and accepted under the modern
TLS policy: 50,485 tests ran across 547 of 556 files; the raw suite's remaining
`test_ctypes`, `test_ssl` and `test_tools` failures were the accepted policy
set, with no unexpected failures. The archive report was ok. The separate
runtime probe also exited 0 with network mode `none`; it ran SHA-256, HMAC,
PBKDF2, scrypt and a TLS ClientHello from the extracted archive and reported
`Rustls 0.23.46 — rustls-graviola 0.4.0` with Graviola 0.4.5.

The archive was carried into the CMake builder through transport image
`stuf148-packaged-cpython:2f8fe41a887da890` (image ID
`sha256:233ecc533535ffedcbccc2fc0d8cdff95146a8971cd26cf9eb0bd2ea53631644`).
`make-dockerfile.py` records the Dockerfile transformation. The resulting
builder was `cmake-build-builder:d533d94a89e18374`, image ID
`sha256:46314ba4366c6e64af35292c6ed8ca2c6449b0e800e4af8782e35105432e7b63`;
the build-system fingerprint was
`d533d94a89e1837452a1d7a50c2557ebda607367082c95d7e6dfbc348da31643`.

## Python selected inside the CMake builder

`python-probe.sh` was run inside that exact builder image. It selected
`/usr/bin/python3`, resolved to `/usr/bin/python3.15`, with prefix `/usr` and:

```text
version 3.15.1 (main) [Clang 23.1.5 ] [python-build x86_64-unknown-linux-musl: OpenSSL-free TLS+hashing (RTLS/rustls-graviola), mimalloc static, ThinLTO; src 0e98cc34485c; https://github.com/laputa-systems/python-build]
ssl Rustls 0.23.46 — rustls-graviola 0.4.0 /usr/lib/python3.15/ssl.py
hashlib.sha256 _hashlib HASH
LIBDIR /usr/lib
```

These file digests inside the builder matched the same members extracted from
the digest-verified Python archive:

| Member | SHA-256 |
| --- | --- |
| `bin/python3.15` | `43352f97ea51679a40f848c686d50afd867018ce7eefe7b4684d0cfc2167be86` |
| `lib/libpython3.15.so.1.0` | `e197fee63274ae50f05b9bd5a0fcc7b2e5fe14e51ed4020d9044a4bf4454ea9b` |
| `lib/python3.15/rtls/_rustls.abi3.so` | `c1c1e17f5e33872a6c958f51f8622392e54be59a296d950ee5c6a2466ec916c3` |
| `lib/python3.15/lib-dynload/_hashlib_graviola.abi3.so` | `b5709c023967fe5eff1bad0c3c5728eb48294faf14e522bfcd352c916cd450d6` |
| `lib/python3.15/ssl.py` | `d37b11c475f0eab10495f967da132047ac5c0816258956e32fdddc7b926d9ae6` |
| `lib/python3.15/hashlib.py` | `0378e0b986a11d171ee50ee6dc94913df574ae15a58b0c606c4b60599b58a4dd` |

## Qualification result

The packaged CMake archive was
`cmake-4.4.5-x86_64-unknown-linux-musl.tar.xz`, 20,764,484 bytes, SHA-256
`2ccd2f3dd97b527987d783b7162fa930a6cd021481f985e1fe81c4664e06924a`. The
executable was 27,650,744 bytes and the unpacked tree 97,931,422 bytes; all
size budgets passed. The upstream report recorded executable SHA-256
`7c8fc28f52452290cbb7b15f2d3e2158de271f8ac7a3e8af9586549c5eb2f516`.

The run passed:

- network-boundary probes before the build and before packaging: host loopback
  connected, container gateway and loopback connects were denied, the probe
  worker stopped, and `network_mode` was `none`;
- the relocated basic suite, including the path-with-spaces CPack relocation;
- real projects: fmt (21 tests), zstd, libjpeg-turbo `tjunittest`, and LLVM with
  Clang configure/generation;
- upstream: 85 tests executed, 84 passed, with `kwsys.testDynamicLoader` also
  failing in the unmodified static-PIE baseline;
- candidate and reference graph and archive parity suites; three of four
  compared outputs differed and were recorded in the evidence checkout's
  `docs/qualification.md`;
- all 11 local HTTPS cases: CA-info, redirect, hash mismatch, untrusted and
  hostname rejection, CA file and directory selection, default verification,
  verification off/on, and HTTPS proxy behavior;
- pinned internet FetchContent download and digest verification.

The local generation store activated digest
`2ccd2f3dd97b527987d783b7162fa930a6cd021481f985e1fe81c4664e06924a` only inside
the lisa evidence checkout. That activation has no fleet effect. The artifact's
own metadata records source commit `5dab4da9eb7e108ce4d2b476d38aa79e5532f898`,
build image fingerprint `d533d94a89e1837452a1d7a50c2557ebda607367082c95d7e6dfbc348da31643`,
network `none`, network probe `passed`, rustls-graviola 0.4.0 and graviola
0.4.5 from the CMake-side pinned revision
`51f45d4c689c82ee990b4e6eb479c447f645ad6c`.

## Reproduction shape

The evidence branch already contains the transformed Dockerfile. To repeat the
injection against another base, run:

```sh
python3 docs/results/stuf148-x86-packaged-python/make-dockerfile.py \
  docker/builder.Dockerfile \
  2f8fe41a887da890b37fb0410fc547246b8567af8ca61da74fd5a33b42e986fe
```

Build the archive transport image from a directory containing the verified
archive as `cpython.tar.gz` and this two-line Dockerfile:

```dockerfile
FROM scratch
COPY cpython.tar.gz /cpython.tar.gz
```

The lisa run used a native x86_64 ctrs daemon, a private Docker configuration,
the bounded adapter preserved as `docker-bounded.sh`, at most four CPUs, 8 GiB
memory and no added swap. After fetching locked inputs, the qualification
command was exactly:

```sh
python3 build.py qualify --target x86_64-unknown-linux-musl
```

The remaining locked-package gates still require a supported production input
path for the repaired Python: either an owned-tools image that carries the new
python-build release, or a reviewed cmake-build change that pins that release
directly. Until one of those exists and is qualified on x86_64 and aarch64,
this result must not be represented as the final locked-package gate.
