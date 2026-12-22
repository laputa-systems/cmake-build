##! Sealed containers, toolchain verification, sysroot checks, Rust environment and kache.

use archive
use common
use inputs_lib
use locks
use rust_lib
use sandbox_lib
use support
use targets_lib
use toolchain_lib

const FAKE_DOCKER = r"""#!/bin/sh
dir=${0%/*}
{
  printf 'BEGIN\n'
  for arg in "$@"; do printf 'ARG=%s\n' "$arg"; done
} >> "$dir/log"
command=$1
if [ "$command" = create ]; then
  previous=""
  for argument in "$@"; do
    if [ "$previous" = "--network" ]; then printf '%s' "$argument" > "$dir/mode"; fi
    previous=$argument
  done
fi
code=0
if [ -f "$dir/$command.code" ]; then code=$(cat "$dir/$command.code"); fi
case "$command" in
  create)
    if [ "$code" != 0 ]; then printf 'cannot create\n' >&2; exit "$code"; fi
    printf 'container-id\n'
    ;;
  inspect)
    if [ "$code" != 0 ]; then printf 'cannot inspect\n' >&2; exit "$code"; fi
    mode=$(cat "$dir/inspect_mode" 2>/dev/null || cat "$dir/mode" 2>/dev/null || printf none)
    printf '[{"HostConfig":{"NetworkMode":"%s"},"NetworkSettings":{"Networks":{}}}]' "$mode"
    ;;
  start)
    if [ "$code" != 0 ]; then printf 'child error\n' >&2; exit "$code"; fi
    printf 'child output\n'
    ;;
  rm)
    if [ "$code" != 0 ]; then printf 'cannot remove\n' >&2; exit "$code"; fi
    ;;
  cp)
    if [ "$code" != 0 ]; then printf 'copy failed\n' >&2; exit "$code"; fi
    ;;
  run)
    if [ "$code" != 0 ]; then printf 'cargo output\n'; printf 'cargo stderr\n' >&2; exit "$code"; fi
    printf 'cargo output\n'
    ;;
  pull)
    if [ "$code" != 0 ]; then printf 'fixture failure\n' >&2; exit "$code"; fi
    ;;
  image)
    if [ "$code" != 0 ]; then printf 'image unavailable\n' >&2; exit "$code"; fi
    printf 'sha256:fixture\n'
    ;;
  network)
    if [ "$code" != 0 ]; then printf 'network failure\n' >&2; exit "$code"; fi
    printf '172.20.0.1\n'
    ;;
esac
exit 0
"""

proc make_fake_docker(scratch: Path) -> Result[Path, Error] {
  let bin_dir = scratch / "bin"
  bin_dir.mkdir(parents: true)?
  let docker = bin_dir / "docker"
  docker.write(FAKE_DOCKER)?
  docker.chmod(0o755)?
  Ok(bin_dir)
}

proc invocations(log_path: Path) -> Result[List[List[Str]], Error] {
  var result: List[List[Str]] = []
  if !common.is_file(log_path) {
    return Ok(result)
  }
  var current: List[Str] = []
  for line in log_path.read_text()?.lines() {
    if line == "BEGIN" {
      if current.len() > 0 {
        result += [current]
      }
      current = []
    } else if line.starts_with("ARG=") {
      current += [line.byte_slice(4)]
    }
  }
  if current.len() > 0 {
    result += [current]
  }
  Ok(result)
}

proc include_arg(command: List[Str], expected: Str) -> Bool {
  for item in command {
    if item == expected {
      return true
    }
  }
  false
}

proc contains_arg(command: List[Str], needle: Str) -> Bool {
  for item in command {
    if needle in item {
      return true
    }
  }
  false
}

proc fake_toolchain(root: Path, clang_version: Str = toolchain_lib.CLANG_VERSION,
                    lld_version: Str = f"{toolchain_lib.LLD_VERSION} (compatible with GNU linkers)") -> Result[Path, Error] {
  (root / "bin").mkdir(parents: true)?
  for name in toolchain_lib.TOOLS {
    let path = root / "bin" / name
    var text = "#!/bin/sh\nexit 0\n"
    if name == "clang" {
      text = f"#!/bin/sh\necho \"{clang_version}\"\n"
    } else if name == "ld.lld" {
      text = f"#!/bin/sh\necho \"{lld_version}\"\n"
    }
    path.write(text)?
    path.chmod(0o755)?
  }
  Ok(root)
}

proc elf_header(machine: Int, order: Int = 1) -> Bytes {
  let prefix = bytes.from_ints([127, 69, 76, 70, 2, order, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])?
  let validation = if order == 1 { bytes.pack_le(machine, 2)? } else { bytes.pack_be(machine, 2)? }
  bytes.concat([prefix, validation])
}

test sealed_container_arguments_and_cleanup { |ctx|
  let scratch = support.scratch(ctx, "sandbox")?
  let bin_dir = make_fake_docker(scratch)?
  let log = bin_dir / "log"
  let repo = support.repo_root()?
  let path_env = common.environment_text(common.current_environment()?, "PATH")
  let module_path = (repo / "scripts").display()
  let inputs = scratch / "inputs"
  let output = scratch / "output"
  inputs.mkdir()?
  output.mkdir()?
  let mounts = [sandbox_lib.Mount(host: inputs, container: "/inputs"), sandbox_lib.Mount(host: output, container: "/output")]
  let env_list = [sandbox_lib.EnvVar(name: "MODE", value: "fixture")]
  let arm = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  let result = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_sealed("locked-image", ["/opt/xsh/xsh", "/suite/run.xsh"], arm, mounts, env_list,
      workdir: "/output", timeout_sec: 23, read_only: ["/inputs"])?
  }?
  assert result.returncode == 0, f"{result.returncode}"
  assert result.stdout == "child output\n", result.stdout
  assert result.network_mode == "none", result.network_mode
  let calls = invocations(log)?
  assert calls.len() == 4, f"docker calls {calls.len()}"
  let create = calls[0]
  assert create[0] == "create", create[0]
  assert include_arg(create, "--network") and include_arg(create, "none"), "network none"
  assert include_arg(create, "--platform") and include_arg(create, "linux/arm64"), "platform"
  assert include_arg(create, "--user"), "user"
  assert include_arg(create, "--workdir") and include_arg(create, "/output"), "workdir"
  assert contains_arg(create, f"{inputs.display()}:/inputs:ro"), "read-only mount"
  assert contains_arg(create, f"{output.display()}:/output:rw"), "writable mount"
  assert include_arg(create, "/opt/xsh/xsh:ro") or contains_arg(create, "/opt/xsh/xsh:ro"), "runtime mount"
  assert contains_arg(create, "/opt/buildlib:ro"), "library mount"
  assert include_arg(create, "MODE=fixture"), "fixture env"
  assert include_arg(create, "XSH_MODULE_PATH=/opt/buildlib"), "module path env"
  assert create[create.len() - 3] == "locked-image", "image"
  assert calls[1][0] == "inspect" and calls[1][1] == "container-id", "inspect"
  assert calls[2][0] == "start" and include_arg(calls[2], "--attach"), "start"
  assert calls[3][0] == "rm" and calls[3][1] == "--force", "cleanup"

  let missing_read_only = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_sealed("locked-image", ["/opt/xsh/xsh"], arm, [], [], read_only: ["/missing"])
  }
  match missing_read_only {
    Ok(value) => match value {
      Ok(_) => test.fail("undeclared read-only destination accepted"),
      Err(failure) => assert "read-only destinations must be declared mounts" in failure.message, failure.message
    },
    Err(failure) => assert "read-only destinations must be declared mounts" in failure.message, failure.message
  }

  let networked = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_networked("locked-image", ["/opt/xsh/xsh"], arm, mounts, workdir: "/output", timeout_sec: 17)?
  }?
  assert networked.network_mode == "bridge", networked.network_mode
  let network_calls = invocations(log)?
  assert include_arg(network_calls[4], "bridge"), "bridge network"
  assert network_calls[5][0] == "inspect"
}

test sealed_container_failures_and_network_mismatch { |ctx|
  let scratch = support.scratch(ctx, "sandbox-fail")?
  let bin_dir = make_fake_docker(scratch)?
  let repo = support.repo_root()?
  let path_env = common.environment_text(common.current_environment()?, "PATH")
  let module_path = (repo / "scripts").display()
  let arm = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  (bin_dir / "create.code").write("12")?
  let created = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_sealed("locked-image", ["/opt/xsh/xsh"], arm, [])
  }
  match created {
    Ok(value) => match value {
      Ok(_) => test.fail("failed create accepted"),
      Err(failure) => assert "create none container failed (12): cannot create" in failure.message, failure.message
    },
    Err(failure) => assert "create none container failed (12): cannot create" in failure.message, failure.message
  }
  let calls = invocations(bin_dir / "log")?
  assert calls.len() == 1, f"create failure ran {calls.len()} commands"
  (bin_dir / "create.code").write("0")?
  (bin_dir / "inspect.code").write("7")?
  let inspected = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_sealed("locked-image", ["/opt/xsh/xsh"], arm, [])
  }
  match inspected {
    Ok(value) => match value {
      Ok(_) => test.fail("failed inspect accepted"),
      Err(failure) => assert "inspect container failed (7): cannot inspect" in failure.message, failure.message
    },
    Err(failure) => assert "inspect container failed (7): cannot inspect" in failure.message, failure.message
  }
  let cleanup_calls = invocations(bin_dir / "log")?
  assert cleanup_calls[cleanup_calls.len() - 1][0] == "rm", "cleanup after inspect failure"
  (bin_dir / "inspect.code").write("0")?
  (bin_dir / "inspect_mode").write("none")?
  let mismatched = env ({PATH: f"{bin_dir.display()}:{path_env}", XSH_MODULE_PATH: module_path}) {
    sandbox_lib.run_networked("locked-image", ["/opt/xsh/xsh"], arm, [])
  }
  match mismatched {
    Ok(value) => match value {
      Ok(_) => test.fail("mismatched network mode accepted"),
      Err(failure) => assert "container network mode is not bridge" in failure.message, failure.message
    },
    Err(failure) => assert "container network mode is not bridge" in failure.message, failure.message
  }
}

test image_fingerprint_and_docker_operations { |ctx|
  let repo = support.repo_root()?
  let lock = inputs_lib.load_bootstrap(repo / "bootstrap.lock.json")?
  let dockerfile = repo / "docker/builder.Dockerfile"
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  let arm = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  let x86_digest = sandbox_lib.image_fingerprint(lock, x86, dockerfile)?
  let arm_digest = sandbox_lib.image_fingerprint(lock, arm, dockerfile)?
  assert x86_digest != arm_digest, "targets differ"
  let tag = sandbox_lib.image_tag(lock, x86, dockerfile)?
  assert tag == f"cmake-build-builder:{x86_digest[0..16]}", tag
  let other_base = inputs_lib.BootstrapLock(
    builder_base: "other@sha256:fixture", reference_image: lock.reference_image,
    bootstrap_cmake_version: lock.bootstrap_cmake_version, targets: lock.targets,
  )
  assert sandbox_lib.image_fingerprint(other_base, x86, dockerfile)? != x86_digest, "base change"
  let _ = lock

  let scratch = support.scratch(ctx, "sandbox-docker")?
  let bin_dir = make_fake_docker(scratch)?
  let path_env = common.environment_text(common.current_environment()?, "PATH")
  (bin_dir / "pull.code").write("12")?
  let failed_pull = env ({PATH: f"{bin_dir.display()}:{path_env}"}) {
    sandbox_lib.pull_image(lock, x86.docker_platform)
  }
  match failed_pull {
    Ok(value) => match value {
      Ok(_) => test.fail("failed pull accepted"),
      Err(failure) => assert "pull" in failure.message and "failed (12): fixture failure" in failure.message, failure.message
    },
    Err(failure) => assert "pull" in failure.message and "failed (12): fixture failure" in failure.message, failure.message
  }
  (bin_dir / "pull.code").write("0")?
  let pulled = env ({PATH: f"{bin_dir.display()}:{path_env}"}) {
    sandbox_lib.pull_reference(lock, x86.docker_platform)
  }?
  let _ = pulled
  let pull_calls = invocations(bin_dir / "log")?
  let last = pull_calls[pull_calls.len() - 1]
  assert include_arg(last, lock.reference_image), "reference image pull"
  let copied = env ({PATH: f"{bin_dir.display()}:{path_env}"}) {
    sandbox_lib.copy_reference_runtime("locked-reference", arm, scratch / "runtime")?
  }?
  let _ = copied
  let copy_calls = invocations(bin_dir / "log")?
  var saw_python = false
  for command in copy_calls {
    if include_arg(command, "cp") and contains_arg(command, ":/usr/bin/python3") {
      saw_python = true
    }
  }
  assert saw_python, "reference runtime lacks the python3 that LLVM's configure requires"
  assert (scratch / "runtime/etc/ld-musl-aarch64.path").read_bytes()? == bytes.from_text("/opt/alpine/lib:/opt/alpine/usr/lib\n"), "loader path"
}

test toolchain_verify_flags_environment_and_install { |ctx|
  let scratch = support.scratch(ctx, "toolchain")?
  let toolchain = fake_toolchain(scratch / "tc")?
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  let arm = targets_lib.target_for_triple("aarch64-unknown-linux-musl")?
  for description in [x86, arm] {
    let search = (toolchain / "bin").display()
    var env_map: Map[Bytes] = {}
    env_map = common.environment_set(env_map, "PATH", search)
    let report = toolchain_lib.verify(toolchain, description, env_map)?
    assert report.get("clang")?.require(Str)? == toolchain_lib.CLANG_VERSION, "clang report"
    assert report.get("target")?.require(Str)? == description.triple, "target report"
  }
  let shadow = scratch / "shadow"
  shadow.mkdir()?
  (shadow / "clang").write("#!/bin/sh\nexit 0\n")?
  (shadow / "clang").chmod(0o755)?
  var shadow_env: Map[Bytes] = {}
  shadow_env = common.environment_set(shadow_env, "PATH", shadow.display())
  match toolchain_lib.verify(toolchain, x86, shadow_env) {
    Ok(_) => test.fail("shadowed clang accepted"),
    Err(failure) => assert "clang resolves outside the pinned toolchain" in failure.message, failure.message
  }
  let wrong = fake_toolchain(scratch / "wrong-tc", clang_version: "clang version 22.0.0")?
  var wrong_env: Map[Bytes] = {}
  wrong_env = common.environment_set(wrong_env, "PATH", (wrong / "bin").display())
  match toolchain_lib.verify(wrong, x86, wrong_env) {
    Ok(_) => test.fail("wrong clang version accepted"),
    Err(failure) => assert "clang version clang version 22.0.0 != clang version 23.1.5" in failure.message, failure.message
  }
  let broken = fake_toolchain(scratch / "broken-tc")?
  (broken / "bin/llvm-readelf").remove()?
  var broken_env: Map[Bytes] = {}
  broken_env = common.environment_set(broken_env, "PATH", (broken / "bin").display())
  match toolchain_lib.verify(broken, x86, broken_env) {
    Ok(_) => test.fail("missing tool accepted"),
    Err(failure) => assert "llvm-readelf: missing" in failure.message, failure.message
  }
  let sysroot = scratch / "fixture sysroot"
  let flags = toolchain_lib.flags(arm, sysroot)
  let expected_flags = [f"--target={arm.triple}", f"--sysroot={sysroot.display()}", "-march=armv8-a+crypto", "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
  assert common.json_same(flags, expected_flags), json.encode(flags)?
  assert common.json_same(toolchain_lib.cxx_flags(arm, sysroot), expected_flags + ["-stdlib=libc++"]), "cxx flags"
  let environment = toolchain_lib.environment(toolchain, arm)
  assert environment.get("CC")?.require(Str)? == (toolchain / "bin/clang").display(), "CC"
  assert environment.get("TARGET")?.require(Str)? == arm.triple, "TARGET"

  let archive_root = scratch / "archive-root"
  (archive_root / "llvm-release/bin").mkdir(parents: true)?
  (archive_root / "llvm-release/bin/clang").write("fixture compiler")?
  (archive_root / "llvm-release/README").write("fixture release")?
  let source = scratch / "llvm.tar.gz"
  let _ = archive.create(source, archive_root, [Path("llvm-release")], .Tar, compression: .Gzip)?
  let destination = scratch / "installed"
  let installed = toolchain_lib.install(source, destination)?
  assert installed == destination, "install destination"
  assert (destination / "bin/clang").read_text()? == "fixture compiler", "installed file"
  assert (destination / "README").read_text()? == "fixture release", "installed readme"
  match toolchain_lib.install(source, destination) {
    Ok(_) => test.fail("replacement install accepted"),
    Err(failure) => assert "already exists" in failure.message, failure.message
  }
  let broken_archive = scratch / "broken.tar.gz"
  broken_archive.write("not an archive")?
  let failed_destination = scratch / "failed-install"
  match toolchain_lib.install(broken_archive, failed_destination) {
    Ok(_) => test.fail("unreadable toolchain archive accepted"),
    Err(_) => {}
  }
  assert !(failed_destination.exists() ?? false), "failed install left destination"
}

test sysroot_elf_machine_and_link_trace { |ctx|
  let scratch = support.scratch(ctx, "sysroot")?
  let artifact = scratch / "arm.bin"
  artifact.write(elf_header(183, 1))?
  assert toolchain_lib.elf_machine(artifact)? == 183, "elf machine"
  let x86 = targets_lib.target_for_triple("x86_64-unknown-linux-musl")?
  match toolchain_lib.check_machine(artifact, x86) {
    Ok(_) => test.fail("wrong machine accepted"),
    Err(failure) => assert "e_machine 183 != 62" in failure.message, failure.message
  }
  artifact.write(bytes.from_text("not an elf"))?
  match toolchain_lib.elf_machine(artifact) {
    Ok(_) => test.fail("non-ELF accepted"),
    Err(failure) => assert "not an ELF" in failure.message, failure.message
  }
  artifact.write(elf_header(183, 2))?
  assert toolchain_lib.elf_machine(artifact)? == 183, "big endian machine"
  let toolchain = scratch / "tc"
  let sysroot = scratch / "sysroot"
  let work = scratch / "work"
  toolchain.mkdir()?
  sysroot.mkdir()?
  work.mkdir()?
  let loader = sysroot / x86.musl_loader[1..x86.musl_loader.byte_len()]
  loader.parent().mkdir(parents: true)?
  loader.write("loader")?
  let crti = toolchain / "lib/musl/crti.o"
  crti.parent().mkdir(parents: true)?
  crti.write("object")?
  let probe = work / "probe.o"
  probe.write("object")?
  let trace = f"{loader.display()}\n{crti.display()}\n{probe.display()}\n"
  toolchain_lib.check_link_trace(trace, toolchain, sysroot, work, x86)?
  let sysroot_object = sysroot / "usr/lib/crt1.o"
  sysroot_object.parent().mkdir(parents: true)?
  sysroot_object.write("object")?
  match toolchain_lib.check_link_trace(f"{sysroot_object.display()}\n", toolchain, sysroot, work, x86) {
    Ok(_) => test.fail("sysroot object accepted"),
    Err(failure) => assert "resolved from the sysroot" in failure.message, failure.message
  }
  let foreign = scratch / "foreign.o"
  foreign.write("object")?
  match toolchain_lib.check_link_trace(f"{loader.display()}\n{foreign.display()}\n", toolchain, sysroot, work, x86) {
    Ok(_) => test.fail("foreign object accepted"),
    Err(failure) => assert f"{foreign.display()}: resolved outside the pinned toolchain" in failure.message, failure.message
  }
  let paths = toolchain_lib.trace_paths("lld trace:\n\n  /locked/lib/crt1.o  \n /locked/lib/libc.a (entry(debug).o)\nrelative.o\n")
  assert common.json_same(paths, ["/locked/lib/crt1.o", "/locked/lib/libc.a"]), json.encode(paths)?
}

test kache_wrapper_and_rust_environment { |ctx|
  let scratch = support.scratch(ctx, "rust")?
  let installed = scratch / "installed"
  installed.mkdir()?
  let client = installed / "kache"
  client.write("client")?
  client.chmod(0o751)?
  let engine = installed / "kache-engine"
  engine.write("engine-one")?
  engine.chmod(0o755)?
  let alias = scratch / "current-kache"
  alias.symlink(to: client)?
  let destination = scratch / "scratch/copied"
  let copied = rust_lib.install_wrapper(alias, destination)?
  assert copied == destination / "build-kache", copied.display()
  assert copied.read_text()? == "client", "client bytes"
  assert fs.stat(copied, follow_symlinks: true)?.mode.bit_and(0o777) == 0o751, "client mode"
  let copied_engine = destination / "kache-engine"
  assert fs.stat(copied_engine, follow_symlinks: true)?.mode.bit_and(0o777) == 0o755, "engine mode"
  let first = rust_lib.wrapper_identity(copied)?
  let client_sha = support.file_sha256(client)?
  let engine_sha = support.file_sha256(engine)?
  var expected_map: Map[Any] = {}
  expected_map = expected_map.set("client", client_sha)
  expected_map = expected_map.set("engine", engine_sha)
  let expected = common.identity_text(json.encode(expected_map)?)
  assert first == expected, f"{first} != {expected}"
  engine.write("engine-two")?
  let _ = rust_lib.install_wrapper(alias, destination)?
  assert rust_lib.wrapper_identity(copied)? != first, "engine identity"
  engine.remove()?
  let _ = rust_lib.install_wrapper(alias, destination)?
  assert !(copied_engine.exists() ?? false), "engine removed"
  let client_only = common.identity_text(f"{{\"client\":\"{client_sha}\"}}")
  assert rust_lib.wrapper_identity(copied)? == client_only, "client-only identity"
  let single = scratch / "single-kache"
  single.write("client only")?
  let single_copied = rust_lib.install_wrapper(single, scratch / "single-dest")?
  assert single_copied.read_text()? == "client only", "single wrapper"
  let engine_present = (scratch / "single-dest/kache-engine").exists() ?? false
  assert !engine_present, "no engine"

  let inherited = env ({
    RUSTFLAGS: "flags", CARGO_ENCODED_RUSTFLAGS: "encoded", CARGO_BUILD_RUSTFLAGS: "build",
    CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS: "target flags",
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER: "target linker",
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUNNER: "target runner",
    PROJECT_RUSTFLAGS: "project flags",
  }) {
    rust_lib.rust_environment()?
  }?
  assert !("RUSTFLAGS" in inherited), "RUSTFLAGS retained"
  assert !("CARGO_ENCODED_RUSTFLAGS" in inherited), "encoded RUSTFLAGS retained"
  assert !("CARGO_BUILD_RUSTFLAGS" in inherited), "build RUSTFLAGS retained"
  assert !("CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS" in inherited), "target RUSTFLAGS retained"
  assert !("CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER" in inherited), "target linker retained"
  assert common.environment_text(inherited, "CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUNNER") == "target runner", "runner retained"
  assert common.environment_text(inherited, "PROJECT_RUSTFLAGS") == "project flags", "project var retained"

  let cargo_home = scratch / "cargo-home"
  let vendored = scratch / "vendor \"checkout\""
  rust_lib.cargo_config(cargo_home, vendored)?
  let config = (cargo_home / "config.toml").read_text()?
  assert "[source.crates-io]" in config, "crates-io source"
  assert "replace-with = \"vendored-sources\"" in config, "vendored replacement"
  assert f"git+https://github.com/laputa-systems/graviola?rev={rust_lib.GRAVIOLA_REVISION}" in config, "graviola source"
  let quoted = json.encode((vendored / "vendor").display())?
  assert f"directory = {quoted}" in config, config
}
