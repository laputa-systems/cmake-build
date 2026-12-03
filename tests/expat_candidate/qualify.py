"""Reproduce the Expat/Rustls CMake static-library link and XML consumer gate."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import resource
import select
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path
from string import Template

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

import build
from buildsys import sandbox, toolchain
from buildsys.inputs import load_bootstrap, load_sources
from buildsys.targets import target

DONOR_REVISION = "ba46312c72485ad706c6fb65f08f3965165acd58"
PATCH_SHA256 = "23492d55b5fafa631ac0ce557511086b7da351970269f3193af40bc4e55c0bec"
RUSTLS_REVISION = "0.15.7"
MAX_ADDRESS_SPACE = 6 * 1024 * 1024 * 1024
RUST_BUILD_STD = [
    "-Zbuild-std=std,panic_unwind",
    "-Zbuild-std-features=panic-unwind,backtrace,llvm-libunwind",
]


class CandidateError(Exception):
    pass


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _run(
    command: list[str],
    *,
    cwd: Path,
    env: dict[str, str],
    log: Path,
    expected_failure: bool = False,
    limit_resources: bool = True,
) -> subprocess.CompletedProcess[str]:
    """Run one bounded command, stream output, and retain its transcript."""

    log.parent.mkdir(parents=True, exist_ok=True)

    def limits() -> None:
        if limit_resources:
            resource.setrlimit(
                resource.RLIMIT_AS, (MAX_ADDRESS_SPACE, MAX_ADDRESS_SPACE)
            )
            os.nice(15)
            os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})

    print(f"$ {' '.join(command)}", flush=True)
    started = time.monotonic()
    with log.open("w") as output:
        process = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=False,
            start_new_session=True,
            # The qualification controller is single-threaded; this is the
            # child-only resource boundary used for each compiler process.
            preexec_fn=limits if limit_resources else None,  # noqa: PLW1509
        )
        if process.stdout is None:
            raise CandidateError("could not capture child process output")
        output_fd = process.stdout.fileno()
        os.set_blocking(output_fd, False)
        stream_closed = False
        try:
            deadline = started + 4 * 60 * 60
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired(command, 4 * 60 * 60)
                ready, _, _ = select.select([process.stdout], [], [], min(0.2, remaining))
                if ready:
                    chunk = os.read(output_fd, 64 * 1024)
                    if chunk:
                        decoded = chunk.decode(errors="replace")
                        output.write(decoded)
                        output.flush()
                        print(decoded, end="", flush=True)
                    else:
                        stream_closed = True
                returncode = process.poll()
                if returncode is not None and stream_closed:
                    break
            returncode = process.wait()
        except BaseException:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            raise
    result = subprocess.CompletedProcess(command, returncode, "", log.read_text())
    elapsed = time.monotonic() - started
    print(f"exit {returncode} after {elapsed:.1f}s; log: {log}", flush=True)
    if expected_failure:
        return result
    if result.returncode:
        raise CandidateError(f"{command[0]} failed ({returncode}); see {log}")
    return result


def _rust_env(
    *,
    target_name: str,
    run_root: Path,
    rust_root: Path,
    prepared: Path,
) -> dict[str, str]:
    tools = rust_root / "phases/tools"
    vendor = rust_root / "phases/vendor/vendor"
    sysroot = prepared / "sysroot"
    native_toolchain = prepared / "toolchain"
    if not vendor.is_dir() or not tools.joinpath("bin/cargo").is_file():
        raise CandidateError("missing prepared Rust tools or vendored source phase")
    cargo_home = run_root / "cargo-home"
    cargo_home.mkdir(parents=True)
    config = f"""[source.crates-io]
replace-with = "vendored-sources"
[source.vendored-sources]
directory = {json.dumps(str(vendor))}
"""
    (cargo_home / "config.toml").write_text(config)
    host_libraries = run_root / "host-libraries"
    host_libraries.mkdir()
    host_runtime = Path("/usr/lib/libgcc_s.so.1")
    if not host_runtime.is_file():
        raise CandidateError(f"missing procedural-macro runtime {host_runtime}")
    (host_libraries / "libgcc_s.so").symlink_to(host_runtime)
    target_key = target_name.upper().replace("-", "_")
    inherited = {
        key: value
        for key, value in os.environ.items()
        if key not in {"RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "CARGO_BUILD_RUSTFLAGS"}
        and not (key.startswith("CARGO_TARGET_") and key.endswith(("_RUSTFLAGS", "_LINKER")))
    }
    inherited.update(
        {
            "CARGO_HOME": str(cargo_home),
            "CARGO_TARGET_DIR": str(run_root / "target"),
            "LIBRARY_PATH": str(host_libraries),
            "RUSTC": str(tools / "bin/rustc"),
            "RUSTC_WRAPPER": "",
            "TMPDIR": str(run_root / "tmp"),
            "PATH": os.pathsep.join(
                [str(tools / "bin"), str(native_toolchain / "bin"), os.environ.get("PATH", "")]
            ),
            f"CARGO_TARGET_{target_key}_LINKER": str(native_toolchain / "bin/clang"),
            "RUSTFLAGS": (
                f"--remap-path-prefix=/proc/self/cwd=/workspace "
                f"-C link-arg=--sysroot={sysroot} -C link-arg=-fuse-ld=lld "
                f"-L native={native_toolchain / 'lib'}"
            ),
        }
    )
    return inherited


def _cargo_build(
    *,
    cargo: Path,
    manifest: Path,
    target_name: str,
    root: Path,
    env: dict[str, str],
    log: Path,
    package: str | None = None,
) -> Path:
    command = [
        str(cargo),
        "build",
        "--release",
        "--offline",
        "--locked",
        "--manifest-path",
        str(manifest),
        "--target",
        target_name,
        *RUST_BUILD_STD,
    ]
    if package:
        command.extend(["--package", package])
    _run(command, cwd=root, env=env, log=log)
    name = "libexpat_capi.a" if package else "libfnd9_rust_aggregate.a"
    return Path(env["CARGO_TARGET_DIR"]) / target_name / "release" / name


def _prepare_standalone_expat(source: Path, destination: Path) -> Path:
    """Trim test-only workspace members absent from the offline vendor phase."""

    shutil.copytree(source, destination)
    manifest_path = destination / "Cargo.toml"
    manifest = manifest_path.read_text()
    members = re.sub(
        r'(?m)^members = \[[^\n]*\]$',
        'members = ["crates/expat", "crates/expat-capi"]',
        manifest,
        count=1,
    )
    default_members = re.sub(
        r'(?m)^default-members = \[[^\n]*\]$',
        'default-members = ["crates/expat-capi"]',
        members,
        count=1,
    )
    if members == manifest or default_members == members:
        raise CandidateError("could not isolate the Expat API crates from the donor workspace")
    manifest_path.write_text(default_members)

    expat_manifest = destination / "crates/expat/Cargo.toml"
    expat_text = expat_manifest.read_text()
    test_dependency = '\n[dev-dependencies]\nproptest = "1"\n'
    if test_dependency not in expat_text:
        raise CandidateError("donor Expat test dependency layout changed; review standalone recipe")
    expat_manifest.write_text(expat_text.replace(test_dependency, "\n", 1))

    lock = '''version = 4

[[package]]
name = "expat"
version = "0.1.0-beta.2"

[[package]]
name = "expat-capi"
version = "0.0.1"
dependencies = [
 "expat",
]
'''
    (destination / "Cargo.lock").write_text(lock)
    return manifest_path


def _configure_cmake(
    *,
    source: Path,
    destination: Path,
    bootstrap: Path,
    prepared: Path,
    rustls_source: Path,
    rustls_version: str,
    expat_include: Path,
    expat_archive: Path,
    rustls_archive: Path,
    env: dict[str, str],
    log: Path,
) -> None:
    tc = prepared / "toolchain"
    standard_libraries = f"-L{tc / 'lib'} -lunwind -ldl -lm -lpthread"
    evidence = destination.parent / "link-evidence.cmake"
    evidence.write_text(
        "function(cmake_candidate_link_evidence)\n"
        "  foreach(tool cmake ctest cpack)\n"
        '    target_link_options(${tool} PRIVATE "LINKER:--gc-sections" '
        '"LINKER:-Map,${CMAKE_BINARY_DIR}/${tool}.map" '
        '"LINKER:--why-extract=${CMAKE_BINARY_DIR}/${tool}.extract")\n'
        "  endforeach()\n"
        "endfunction()\n"
        "if(CMAKE_SOURCE_DIR STREQUAL PROJECT_SOURCE_DIR)\n"
        "  cmake_language(DEFER CALL cmake_candidate_link_evidence)\n"
        "endif()\n"
    )
    version = next(
        (item.version for item in load_sources(ROOT / "sources.lock.json") if item.name == "cmake-source"),
        None,
    )
    if version is None:
        raise CandidateError("source lock lacks CMake")
    release_c_flags = f"-O3 -DNDEBUG -ffile-prefix-map={source}=/usr/src/cmake"
    command = [
        "/usr/bin/cmake",
        "-G",
        "Ninja",
        "-S",
        str(source),
        "-B",
        str(destination),
        f"-DCMAKE_MAKE_PROGRAM={bootstrap / 'ninja-build/ninja'}",
        f"-DCMAKE_TOOLCHAIN_FILE={bootstrap / 'toolchain.cmake'}",
        f"-DCMAKE_PROJECT_INCLUDE={evidence}",
        "-DCMAKE_BUILD_TYPE=Release",
        f"-DCMAKE_C_FLAGS_RELEASE={release_c_flags}",
        f"-DCMAKE_CXX_FLAGS_RELEASE={release_c_flags}",
        "-DBUILD_CursesDialog=OFF",
        "-DBUILD_QtDialog=OFF",
        "-DCMAKE_USE_SYSTEM_LIBRARIES=OFF",
        "-DCMake_ENABLE_DEBUGGER=ON",
        "-DCMAKE_USE_OPENSSL=OFF",
        "-DCURL_USE_RUSTLS=ON",
        "-DCURL_USE_LIBPSL=OFF",
        "-DCURL_CA_BUNDLE=none",
        "-DCURL_CA_PATH=none",
        f"-DRUSTLS_VERSION={rustls_version}",
        f"-DRUSTLS_INCLUDE_DIR={rustls_source / 'src'}",
        f"-DRUSTLS_LIBRARY={rustls_archive}",
        "-DCMAKE_USE_SYSTEM_LIBRARY_EXPAT=ON",
        "-DCMAKE_USE_SYSTEM_EXPAT=ON",
        f"-DEXPAT_INCLUDE_DIR={expat_include}",
        f"-DEXPAT_LIBRARY={expat_archive}",
        f"-DCMAKE_C_STANDARD_LIBRARIES={standard_libraries}",
        f"-DCMAKE_CXX_STANDARD_LIBRARIES={standard_libraries}",
    ]
    command.extend(
        f"-DSPHINX_{name}=OFF"
        for name in (
            "INFO",
            "MAN",
            "HTML",
            "SINGLEHTML",
            "LINKCHECK",
            "QTHELP",
            "LATEXPDF",
            "TEXT",
            "INCLUDE_IN_ALL",
        )
    )
    _run(command, cwd=destination.parent, env=env, log=log, limit_resources=False)
    cache = (destination / "CMakeCache.txt").read_text()
    expected = {
        "CMAKE_USE_SYSTEM_EXPAT:BOOL=ON",
        f"EXPAT_LIBRARY:UNINITIALIZED={expat_archive}",
        f"RUSTLS_LIBRARY:FILEPATH={rustls_archive}",
    }
    missing = expected - set(cache.splitlines())
    if missing:
        raise CandidateError(f"candidate CMake cache lost expected provider settings: {sorted(missing)}")


def _defined_symbols(nm: Path, archive: Path) -> set[str]:
    result = subprocess.run(
        [str(nm), "-g", "--defined-only", str(archive)],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )
    if result.returncode:
        raise CandidateError(f"{nm} failed for {archive}: {result.stderr.strip()}")
    return {
        fields[-1]
        for line in result.stdout.splitlines()
        if (fields := line.split()) and fields[-1].startswith("XML_")
    }


def _inside(args: argparse.Namespace) -> None:
    description = target(args.target)
    if description.is_macos or build._NATIVE != description:
        raise CandidateError("candidate qualification must run natively on the selected Linux target")
    if not sandbox.in_container() or {name for _, name in socket.if_nameindex()} != {"lo"}:
        raise CandidateError("candidate qualification requires the sealed network-isolated builder")
    phase_root = Path(args.phase_root).resolve()
    donor_source = Path(args.expat_source)
    patch = Path(args.patch)
    if _sha256(patch) != PATCH_SHA256:
        raise CandidateError(f"buffer patch digest does not match the pinned value {PATCH_SHA256}")
    if args.donor_revision != DONOR_REVISION:
        raise CandidateError(f"host did not verify donor revision {DONOR_REVISION}")
    revision = args.donor_revision

    build_root = phase_root / ".work/build" / description.triple
    prepare = build_root / "phases/prepare"
    bootstrap = build_root / "phases/bootstrap"
    cmake_phase = build_root / "phases/cmake"
    rust_root = phase_root / ".work/rust" / description.triple
    rust_static = rust_root / "phases/staticlib"
    rust_source = rust_static / "source"
    rustls_archive = rust_static / "target" / description.triple / "release/librustls_ffi.a"
    vendor = rust_root / "phases/vendor/vendor"
    required = (prepare, bootstrap, cmake_phase / "source", rust_source, rustls_archive, vendor)
    missing = [str(path) for path in required if not path.exists()]
    if missing:
        raise CandidateError(f"run the regular qualification build first; missing {missing}")

    temporary_root = ROOT / ".work/tmp"
    temporary_root.mkdir(parents=True, exist_ok=True)
    run_root = Path(
        tempfile.mkdtemp(prefix=f"expat-cmake-{description.triple}-", dir=temporary_root)
    )
    (run_root / "tmp").mkdir()
    donor = run_root / "donor"
    shutil.copytree(donor_source, donor)

    cargo_target_dir = ROOT / ".work/tmp" / f"expat-cmake-cargo-target-{description.triple}"
    cargo_target_dir.mkdir(parents=True, exist_ok=True)
    rust_env = _rust_env(
        target_name=description.triple,
        run_root=run_root,
        rust_root=rust_root,
        prepared=prepare,
    )
    rust_env["CARGO_TARGET_DIR"] = str(cargo_target_dir)
    cargo = rust_root / "phases/tools/bin/cargo"
    separate_source = run_root / "separate-donor"
    separate_manifest = _prepare_standalone_expat(donor, separate_source)
    separate_env = dict(rust_env)
    separate_archive = _cargo_build(
        cargo=cargo,
        manifest=separate_manifest,
        target_name=description.triple,
        root=separate_source,
        env=separate_env,
        log=run_root / "separate-cargo.log",
        package="expat-capi",
    )

    aggregate = run_root / "aggregate"
    aggregate.mkdir()
    aggregate_manifest = Template(
        (ROOT / "tests/expat_candidate/aggregate/Cargo.toml.in").read_text()
    ).substitute(
        EXPAT_CAPI_PATH=json.dumps(str(donor / "crates/expat-capi")),
        RUSTLS_SOURCE_PATH=json.dumps(str(rust_source)),
    )
    (aggregate / "Cargo.toml").write_text(aggregate_manifest)
    shutil.copyfile(
        ROOT / "tests/expat_candidate/aggregate/Cargo.lock", aggregate / "Cargo.lock"
    )
    shutil.copytree(ROOT / "tests/expat_candidate/aggregate/src", aggregate / "src")
    aggregate_env = dict(rust_env)
    aggregate_archive = _cargo_build(
        cargo=cargo,
        manifest=aggregate / "Cargo.toml",
        target_name=description.triple,
        root=aggregate,
        env=aggregate_env,
        log=run_root / "aggregate-cargo.log",
    )

    native_source = cmake_phase / "source"
    candidate_build = run_root / "cmake-build"
    prepared_toolchain = prepare / "toolchain"
    environment = {
        **os.environ,
        **toolchain.environment(prepared_toolchain, description),
        "TMPDIR": str(run_root / "tmp"),
    }
    if not any(item.name == "cmake-source" for item in load_sources(ROOT / "sources.lock.json")):
        raise CandidateError("source lock lacks CMake")
    rustls_version = next(
        item.version for item in load_sources(ROOT / "sources.lock.json") if item.name == "rustls-ffi-source"
    )
    if rustls_version != RUSTLS_REVISION:
        raise CandidateError(f"candidate lock expects rustls-ffi {RUSTLS_REVISION}, got {rustls_version}")
    expat_headers = donor / "crates/expat-oracle/vendor/expat/lib"
    if not (expat_headers / "expat.h").is_file() or not (expat_headers / "expat_external.h").is_file():
        raise CandidateError("patched donor source lacks the locked C API headers")

    _configure_cmake(
        source=native_source,
        destination=candidate_build,
        bootstrap=bootstrap,
        prepared=prepare,
        rustls_source=rust_source,
        rustls_version=rustls_version,
        expat_include=expat_headers,
        expat_archive=separate_archive,
        rustls_archive=rustls_archive,
        env=environment,
        log=run_root / "cmake-split-configure.log",
    )
    ninja = bootstrap / "ninja-build/ninja"
    split_link = _run(
        [str(ninja), "-C", str(candidate_build), "-j1", "CMakeLibTests"],
        cwd=run_root,
        env=environment,
        log=run_root / "cmake-split-link.log",
        expected_failure=True,
    )
    if split_link.returncode == 0 or "duplicate symbol: __rustc::__rdl_alloc_error_handler" not in split_link.stdout:
        raise CandidateError(
            "separate Rust staticlibs did not reproduce the expected allocator-handler collision; "
            f"see {run_root / 'cmake-split-link.log'}"
        )

    _configure_cmake(
        source=native_source,
        destination=candidate_build,
        bootstrap=bootstrap,
        prepared=prepare,
        rustls_source=rust_source,
        rustls_version=rustls_version,
        expat_include=expat_headers,
        expat_archive=aggregate_archive,
        rustls_archive=aggregate_archive,
        env=environment,
        log=run_root / "cmake-aggregate-configure.log",
    )
    _run(
        [str(ninja), "-C", str(candidate_build), "-j1", "CMakeLibTests", "ctest", "cmake", "cpack"],
        cwd=run_root,
        env=environment,
        log=run_root / "cmake-aggregate-build.log",
    )

    nm = prepared_toolchain / "bin/llvm-nm"
    bundled_archive = (
        cmake_phase / "build/Utilities/cmexpat/libcmexpat.a"
    )
    bundled_xml = _defined_symbols(nm, bundled_archive)
    candidate_xml = _defined_symbols(nm, aggregate_archive)
    missing_xml = sorted(bundled_xml - candidate_xml)
    if missing_xml:
        raise CandidateError(f"aggregate is missing CMake cmexpat symbols: {missing_xml}")
    allocator = subprocess.run(
        [str(nm), "-g", "--defined-only", str(aggregate_archive)],
        capture_output=True,
        text=True,
        check=True,
        timeout=120,
    ).stdout
    allocator_definitions = [
        line for line in allocator.splitlines() if "__rdl_alloc_error_handler" in line
    ]
    if len(allocator_definitions) != 1:
        raise CandidateError(
            f"aggregate must contain one allocator error handler; found {len(allocator_definitions)}"
        )

    ctest = candidate_build / "bin/ctest"
    xml_test = _run(
        [
            str(ctest),
            "--test-dir",
            str(candidate_build),
            "-R",
            "^CMakeLib.testXMLParser$",
            "--output-on-failure",
            "--output-junit",
            str(run_root / "cmake-xml-junit.xml"),
        ],
        cwd=candidate_build,
        env=environment,
        log=run_root / "ctest-xml.log",
        limit_resources=False,
    )
    if "100% tests passed" not in xml_test.stdout:
        raise CandidateError("CMakeLib.testXMLParser did not pass")

    cpack_tests = _run(
        [
            str(ctest),
            "--test-dir",
            str(candidate_build),
            "-R",
            r"^RunCMake\.CPack_(TGZ|ZIP)$",
            "--output-on-failure",
        ],
        cwd=candidate_build,
        env=environment,
        log=run_root / "ctest-cpack.log",
        limit_resources=False,
    )
    if "100% tests passed" not in cpack_tests.stdout:
        raise CandidateError("the CPack TGZ/ZIP CTest consumers did not pass")

    cpack_consumer = run_root / "cpack-consumer"
    cpack_source = cpack_consumer / "source"
    cpack_build = cpack_consumer / "build"
    cpack_source.mkdir(parents=True)
    (cpack_source / "README.txt").write_text("FND9 CPack candidate fixture\n")
    (cpack_source / "CMakeLists.txt").write_text(
        "cmake_minimum_required(VERSION 3.27)\n"
        "project(expat_candidate_cpack NONE)\n"
        "install(FILES README.txt DESTINATION share/doc)\n"
        "set(CPACK_GENERATOR TGZ)\n"
        'set(CPACK_PACKAGE_NAME "expat-cmake-candidate")\n'
        'set(CPACK_PACKAGE_VERSION "1.0.0")\n'
        "include(CPack)\n"
    )
    candidate_cmake = candidate_build / "bin/cmake"
    candidate_cpack = candidate_build / "bin/cpack"
    _run(
        [str(candidate_cmake), "-S", str(cpack_source), "-B", str(cpack_build)],
        cwd=cpack_consumer,
        env=environment,
        log=run_root / "cmake-cpack-configure.log",
        limit_resources=False,
    )
    _run(
        [str(candidate_cpack), "--config", str(cpack_build / "CPackConfig.cmake")],
        cwd=cpack_build,
        env=environment,
        log=run_root / "cpack-consumer.log",
        limit_resources=False,
    )
    packages = sorted(cpack_build.glob("*.tar.gz"))
    if len(packages) != 1:
        raise CandidateError(f"CPack produced {len(packages)} TGZ files, expected one")
    with tarfile.open(packages[0], "r:gz") as archive:
        if not any(name.endswith("/share/doc/README.txt") for name in archive.getnames()):
            raise CandidateError("CPack TGZ is missing the installed README fixture")

    report = {
        "target": description.triple,
        "donor_revision": revision,
        "buffer_patch_sha256": PATCH_SHA256,
        "rustls_version": rustls_version,
        "rustc": subprocess.run(
            [str(rust_root / "phases/tools/bin/rustc"), "-Vv"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.splitlines()[0],
        "separate_archive_link": "reproduced duplicate __rdl_alloc_error_handler failure",
        "aggregate_xml_symbols": len(candidate_xml),
        "bundled_xml_symbols": len(bundled_xml),
        "aggregate_missing_bundled_symbols": missing_xml,
        "allocator_handler_definitions": len(allocator_definitions),
        "cmake_xml_test": "passed",
        "cpack_ctest": "TGZ and ZIP passed",
        "cpack_fixture": str(packages[0]),
        "evidence": str(run_root),
    }
    (run_root / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2), flush=True)


def _host(args: argparse.Namespace) -> None:
    description = target(args.target)
    if description.is_macos or build._NATIVE != description:
        raise CandidateError("candidate qualification must run on its native Linux architecture")
    phase_root = Path(args.phase_root).resolve()
    source = Path(args.expat_source).resolve()
    patch = Path(args.patch).resolve()
    if not source.is_dir() or not patch.is_file():
        raise CandidateError("the donor source and buffer patch paths must exist")
    revision = subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=source, capture_output=True, text=True, check=True
    ).stdout.strip()
    dirty = subprocess.run(
        ["git", "status", "--porcelain", "--untracked-files=all"],
        cwd=source,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    if revision != DONOR_REVISION or dirty:
        raise CandidateError(f"donor must be clean at {DONOR_REVISION}; got {revision}")
    if _sha256(patch) != PATCH_SHA256:
        raise CandidateError(f"buffer patch must have sha256 {PATCH_SHA256}")
    staging_root = ROOT / ".work/tmp"
    staging_root.mkdir(parents=True, exist_ok=True)
    staged_donor = Path(tempfile.mkdtemp(prefix="expat-cmake-input-", dir=staging_root)) / "expat-parity"
    shutil.copytree(source, staged_donor, ignore=shutil.ignore_patterns(".git"))
    patch_check = subprocess.run(
        ["git", "apply", "--check", str(patch)],
        cwd=staged_donor,
        capture_output=True,
        text=True,
        check=False,
    )
    if patch_check.returncode:
        raise CandidateError(f"pinned patch no longer applies to donor: {patch_check.stderr.strip()}")
    subprocess.run(["git", "apply", str(patch)], cwd=staged_donor, check=True)
    required = (
        phase_root / ".work/build" / description.triple / "phases/cmake",
        phase_root / ".work/build" / description.triple / "phases/prepare",
        phase_root / ".work/build" / description.triple / "phases/bootstrap",
        phase_root / ".work/rust" / description.triple / "phases/staticlib",
        phase_root / ".work/rust" / description.triple / "phases/vendor",
    )
    if any(not path.is_dir() for path in required):
        raise CandidateError("run `build.py build --qualification-build` before this candidate gate")
    lock = load_bootstrap(ROOT / "bootstrap.lock.json")
    image = sandbox.image_tag(lock, description, ROOT / "docker/builder.Dockerfile")
    result = sandbox.run_sealed(
        image,
        [
            "python3",
            "/candidate/tests/expat_candidate/qualify.py",
            "--target",
            description.triple,
            "--in-container",
            "--expat-source",
            "/inputs/expat-parity",
            "--patch",
            "/inputs/expat-parity-pymem-buffer.patch",
            "--phase-root",
            "/src",
            "--donor-revision",
            revision,
        ],
        target=description,
        mounts=[
            (ROOT, "/candidate"),
            (staged_donor, "/inputs/expat-parity"),
            (patch, "/inputs/expat-parity-pymem-buffer.patch"),
            (phase_root, "/src"),
        ],
        read_only=frozenset(
            {"/inputs/expat-parity", "/inputs/expat-parity-pymem-buffer.patch", "/src"}
        ),
        env={"TMPDIR": "/candidate/.work/tmp", "PYTHONPATH": "/candidate"},
        timeout=4 * 60 * 60,
    )
    print(result.stdout, end="")
    if result.returncode:
        print(result.stderr, file=sys.stderr)
        raise CandidateError(f"sealed candidate qualification failed ({result.returncode})")


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", required=True)
    parser.add_argument("--expat-source", required=True)
    parser.add_argument(
        "--patch",
        default=str(ROOT / "tests/expat_candidate/fixtures/expat-parity-pymem-buffer.patch"),
    )
    parser.add_argument("--phase-root", default=str(ROOT))
    parser.add_argument("--donor-revision", default="", help=argparse.SUPPRESS)
    parser.add_argument("--in-container", action="store_true", help=argparse.SUPPRESS)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.in_container:
            _inside(args)
        else:
            _host(args)
    except (CandidateError, OSError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
