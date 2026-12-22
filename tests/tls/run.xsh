##! Native TLS client tests in host and sealed-container modes.

use common
use inputs_lib
use locks
use rust_lib
use sandbox_lib
use targets_lib

proc run_inside(root: Path) -> Result[Unit, Error] {
  if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
    fail "TLS tests require a sealed container with only loopback networking"
  }
  let target = targets_lib.native_target()?
  let work = root / ".work"
  let scratch = work / "tmp"
  let prepared = work / "build" / target.triple / "phases/prepare"
  let rust_root = work / "rust" / target.triple
  let cache = inputs_lib.Cache(root: work / "cache", offline: true)
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  var source_item: locks.Input? = null
  for item in sources {
    if item.name == "cmake-source" { source_item = item }
  }
  let source = if let found = source_item { found } else { fail "source lock lacks cmake-source" }
  let archive_file = rust_lib.build_static(rust_root, prepared, target, scratch / "build-kache", scratch)?
  let client = rust_lib.build_client(cache, source, prepared, archive_file, target,
    work / "build" / target.triple, scratch, root / "tests/tls/client.c")?
  let temporary = common.mkdtemp("tls-tests-", scratch)?
  defer temporary.remove(missing_ok: true)
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "TLS_CLIENT", client.display())
  env_map = common.environment_set(env_map, "TLS_FIXTURE_DIR", (temporary / "certs").display())
  let runtime = applet.current_exe()?
  let output = common.run_capture([runtime.display(), (root / "tests/tls/cases.xsh").display()], cwd: root, env_map:)?
  io.write_stdout(output.stdout)?
  if output.code != 0 {
    fail f"TLS cases failed ({output.code}):\n{output.stderr}"
  }
  Ok(())
}

proc run_host(root: Path) -> Result[Unit, Error] {
  let target = targets_lib.native_target()?
  let scratch = root / ".work/tmp"
  scratch.mkdir(parents: true)?
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", scratch.display())
  for command in ["fetch", "prepare"] {
    let output = common.run_capture(["sh", "bootstrap/buildlib-tasks", "build.xsh", command, "--target", target.triple], cwd: root, env_map:)?
    io.write_stdout(output.stdout)?
    if output.code != 0 {
      fail f"{command} failed ({output.code}):\n{output.stderr}"
    }
  }
  let path_env = common.environment_text(env_map, "PATH")
  let home = common.environment_text(env_map, "HOME")
  let kache = match common.which("kache", f"{path_env}:{home}/.cargo/bin") {
    Ok(value) => value,
    Err(_) => null
  }
  let kache_path = if let found = kache { found } else { fail "kache is required for Rust builds" }
  let _ = rust_lib.install_wrapper(Path(kache_path), scratch)?
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  let image = sandbox_lib.image_tag(lock, target, root / "docker/builder.Dockerfile")?
  let mounts = [sandbox_lib.Mount(host: root, container: "/src")]
  let env_vars = [sandbox_lib.EnvVar(name: "TMPDIR", value: "/src/.work/tmp")]
  let result = sandbox_lib.run_sealed(image, ["/opt/xsh/xsh", "/src/tests/tls/run.xsh", "--in-container"], target, mounts, env_vars, timeout_sec: 3600)?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    fail f"sealed TLS tests failed ({result.returncode}):\n{result.stderr}"
  }
  Ok(())
}

let root = common.root()?
let outcome = if args == ["--in-container"] {
  run_inside(root)
} else if args.len() == 0 {
  run_host(root)
} else {
  Err(error.failure("unexpected TLS test arguments"))
}
match outcome {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"TLS tests failed: {failure.message}"
    exit 1
  }
}
