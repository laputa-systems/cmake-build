##! Sealed Docker execution and the network-boundary self-test.

use common
use inputs_lib
use locks
use targets_lib

const PROBE_TARGET = "/opt/xsh/xsh"
const PROBE_SCRIPT = "/opt/xsh/net_probe.xsh"
const LIBRARY_TARGET = "/opt/buildlib"

## One bind mount from a host path to a container path.
export type Mount = {host: Path, container: Str}

## One container environment variable, kept in caller order.
export type EnvVar = {name: Str, value: Str}

type KeyedRow = {key: Str, row: List[Str]}

## The captured result of one sealed container.
export type SealedResult = {
  returncode: Int,
  stdout: Str,
  stderr: Str,
  network_mode: Str,
  networks: Any,
}

## The static runtime binary and buildlib modules mounted into containers.
export proc runtime_mounts() -> Result[List[Mount], Error] {
  let runtime = applet.current_exe()?
  let search = env.get_or("XSH_MODULE_PATH", "")?
  if search == "" {
    fail "XSH_MODULE_PATH is not set"
  }
  let library = Path(search.split(separator: ":")[0])
  Ok([
    Mount(host: runtime, container: PROBE_TARGET),
    Mount(host: library, container: LIBRARY_TARGET),
  ])
}

## True when running inside a Docker container.
export proc in_container() -> Bool {
  common.is_file(p"/.dockerenv")
}

## True when only the loopback interface is present.
export proc only_loopback() -> Bool {
  match fs.children(p"/sys/class/net") {
    Ok(children) => {
      var names: List[Str] = []
      for child in children {
        names += [child.name]
      }
      let sorted = names |> sort |> collect()
      sorted.len() == 1 and sorted[0] == "lo"
    }
    Err(_) => false
  }
}

## The docker executable on PATH.
export proc docker_path() -> Result[Str, Error] {
  match common.which("docker") {
    Ok(found) => {
      if let value = found {
        Ok(value)
      } else {
        fail "docker is not installed"
      }
    }
    Err(failure) => { fail failure.message }
  }
}

proc docker(arguments: List[Str], cwd: Path? = null, timeout_sec: Int = 600) -> Result[common.RunStatus, Error] {
  let executable = docker_path()?
  var argv = [executable]
  argv += arguments
  common.run_capture(argv, cwd:, timeout_ms: timeout_sec * 1000)
}

proc checked(result: common.RunStatus, what: Str) -> Result[common.RunStatus, Error] {
  if result.code != 0 {
    fail f"{what} failed ({result.code}): {result.stderr.trim()}"
  }
  Ok(result)
}

## Pull the locked builder base image and verify it is present.
export proc pull_image(lock: inputs_lib.BootstrapLock, platform: Str) -> Result[Unit, Error] {
  let pulled = docker(["pull", "--platform", platform, lock.builder_base])?
  let _ = checked(pulled, f"pull {lock.builder_base}")?
  let inspected = docker(["image", "inspect", "--format", "{{.Id}}", lock.builder_base])?
  let _ = checked(inspected, f"inspect {lock.builder_base}")?
  Ok(())
}

## Pull the locked reference image.
export proc pull_reference(lock: inputs_lib.BootstrapLock, platform: Str) -> Result[Unit, Error] {
  let pulled = docker(["pull", "--platform", platform, lock.reference_image])?
  let _ = checked(pulled, f"pull {lock.reference_image}")?
  Ok(())
}

proc identity_pair() -> Result[Str, Error] {
  let info = unix.id()?
  Ok(f"{info.uid}:{info.gid}")
}

## Run Rust vendoring inside a networked builder container.
export proc run_fetch(image: Str, target: targets_lib.Target, root: Path, requested: Str) -> Result[Unit, Error] {
  let pair = identity_pair()?
  let runtime = applet.current_exe()?
  let library = match runtime_mounts() {
    Ok(items) => items[1].host
    Err(failure) => { fail failure.message }
  }
  var arguments: List[Str] = [
    "run", "--rm", "--network", "bridge", "--platform", target.docker_platform,
    "--user", pair, "--workdir", "/src",
    "--volume", f"{root.display()}:/src:rw",
    "--volume", f"{runtime.display()}:{PROBE_TARGET}:ro",
    "--volume", f"{library.display()}:{LIBRARY_TARGET}:ro",
    "--env", "TMPDIR=/src/.work/tmp",
    "--env", f"XSH_MODULE_PATH={LIBRARY_TARGET}",
    image, PROBE_TARGET, "/src/build.xsh", "fetch", "--target", requested, "--vendor-in-container",
  ]
  let result = docker(arguments, timeout_sec: 1800)?
  if result.code != 0 {
    fail f"Rust vendoring failed ({result.code}):\n{result.stdout}\n{result.stderr}"
  }
  io.write_stdout(result.stdout)?
  Ok(())
}

proc lock_packages_result(lock: inputs_lib.BootstrapLock, triple: Str) -> List[locks.Input] {
  var result: List[locks.Input] = []
  for item in inputs_lib.bootstrap_inputs(lock, triple) {
    if item.target == triple {
      result += [item]
    }
  }
  result
}

## The builder image fingerprint from the lock, target and Dockerfile.
export proc image_fingerprint(lock: inputs_lib.BootstrapLock, target: targets_lib.Target, dockerfile: Path) -> Result[Str, Error] {
  var keyed: List[KeyedRow] = []
  for item in lock_packages_result(lock, target.triple) {
    if item.name.starts_with("rust") {
      continue
    }
    keyed += [{key: f"{item.name}\u{0}{item.version}\u{0}{item.sha256}", row: [item.name, item.version, item.sha256]}]
  }
  let ordered = keyed |> sort-by .key |> collect()
  var rows: List[Any] = []
  for entry in ordered {
    rows += [entry.row]
  }
  var material: Map[Any] = {}
  material = material.set("base", lock.builder_base)
  material = material.set("platform", target.docker_platform)
  material = material.set("dockerfile", common.digest_file(dockerfile)?.sha256)
  material = material.set("packages", rows)
  Ok(common.identity_text(common.canonical_json(material)?))
}

## The builder image fingerprint from the repository locks.
export proc locked_image_fingerprint(root: Path, target: targets_lib.Target) -> Result[Str, Error] {
  let lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  image_fingerprint(lock, target, root / "docker/builder.Dockerfile")
}

## The Docker tag of the builder image.
export proc image_tag(lock: inputs_lib.BootstrapLock, target: targets_lib.Target, dockerfile: Path) -> Result[Str, Error] {
  let fingerprint = image_fingerprint(lock, target, dockerfile)?
  Ok(f"cmake-build-builder:{fingerprint[0..16]}")
}

proc stage_context(
  lock: inputs_lib.BootstrapLock,
  target: targets_lib.Target,
  dockerfile: Path,
  cache: inputs_lib.Cache,
  context: Path,
) -> Result[Unit, Error] {
  context.remove(missing_ok: true)?
  (context / "apks").mkdir(parents: true)?
  let _ = fs.copy_file(dockerfile, context / "Dockerfile", overwrite: true)?
  for item in lock_packages_result(lock, target.triple) {
    let parts = item.urls[0].split(separator: "/")
    let filename = parts[parts.len() - 1]
    let source = inputs_lib.cache_require(cache, item)?
    let _ = fs.copy_file(source, context / "apks" / filename, overwrite: true)?
  }
  Ok(())
}

## Build the locked builder image if it is not already present.
export proc build_image(
  lock: inputs_lib.BootstrapLock,
  target: targets_lib.Target,
  dockerfile: Path,
  cache: inputs_lib.Cache,
  context_root: Path,
) -> Result[Str, Error] {
  let tag = image_tag(lock, target, dockerfile)?
  let existing = docker(["image", "inspect", tag])?
  if existing.code == 0 {
    return Ok(tag)
  }
  let fingerprint = image_fingerprint(lock, target, dockerfile)?
  let context = context_root / fingerprint
  stage_context(lock, target, dockerfile, cache, context)?
  let built = docker([
    "build", "--network", "none", "--platform", target.docker_platform,
    "--tag", tag, "--file", (context / "Dockerfile").display(), context.display(),
  ], timeout_sec: 1800)?
  let _ = checked(built, f"build {tag}")?
  Ok(tag)
}

proc object_map(value: Any, message: Str) -> Result[Map[Any], Error] {
  match value {
    fields is Map[Any] => Ok(fields)
    else => { fail message }
  }
}

proc inspect_field(inspection: Map[Any], section: Str, key: Str) -> Any {
  match inspection.get(section) ?? null {
    fields is Map[Any] => fields.get(key) ?? null
    else => null
  }
}

proc run_container(
  image: Str,
  command: List[Str],
  network_mode: Str,
  target: targets_lib.Target,
  mounts: List[Mount],
  env_list: List[EnvVar],
  workdir: Str,
  timeout_sec: Int,
  read_only: List[Str],
) -> Result[SealedResult, Error] {
  var destinations: List[Str] = []
  for item in mounts {
    destinations += [item.container]
  }
  for destination in read_only {
    if !(destination in destinations) {
      fail "read-only destinations must be declared mounts"
    }
  }
  let runtime_items = runtime_mounts()?
  var all_mounts = mounts
  for item in runtime_items {
    all_mounts += [item]
  }
  var read_only_all = read_only
  for item in runtime_items {
    read_only_all += [item.container]
  }
  var variables = env_list
  var has_module_path = false
  for variable in variables {
    if variable.name == "XSH_MODULE_PATH" {
      has_module_path = true
    }
  }
  if !has_module_path {
    variables += [EnvVar(name: "XSH_MODULE_PATH", value: LIBRARY_TARGET)]
  }
  let pair = identity_pair()?
  var arguments: List[Str] = [
    "create", "--network", network_mode, "--platform", target.docker_platform,
    "--user", pair, "--workdir", workdir,
  ]
  for item in all_mounts {
    let mode = if item.container in read_only_all { "ro" } else { "rw" }
    arguments += ["--volume", f"{item.host.display()}:{item.container}:{mode}"]
  }
  for variable in variables {
    arguments += ["--env", f"{variable.name}={variable.value}"]
  }
  arguments += [image]
  arguments += command
  let created = checked(docker(arguments)?, f"create {network_mode} container")?
  let container_id = created.stdout.trim()
  var removed = false
  defer {
    if !removed {
      match docker(["rm", "--force", container_id]) {
        Ok(result) => {
          if result.code != 0 {
            eprint f"container cleanup failed: failed ({result.code}): {result.stderr.trim()}"
          }
        }
        Err(failure) => { eprint f"container cleanup failed: {failure.message}" }
      }
    }
  }
  let inspected_result = checked(docker(["inspect", container_id])?, "inspect container")?
  let decoded = match json.decode(inspected_result.stdout) {
    Ok(value) => value
    Err(failure) => { fail f"inspect container returned invalid JSON: {failure.message}" }
  }
  let list = match decoded {
    items is List[Any] => items
    else => { fail "inspect container did not return a list" }
  }
  if list.len() == 0 {
    fail "inspect container returned no container"
  }
  let inspection = object_map(list[0], "inspect container returned no object")?
  let mode_value = inspect_field(inspection, "HostConfig", "NetworkMode")
  let mode_text = match mode_value {
    text is Str => text
    else => ""
  }
  if mode_text != network_mode {
    fail f"container network mode is not {network_mode}"
  }
  let started = docker(["start", "--attach", container_id], timeout_sec:)? 
  removed = true
  let _ = checked(docker(["rm", "--force", container_id])?, "remove container")?
  let networks = match inspection.get("NetworkSettings") ?? null {
    settings is Map[Any] => settings.get("Networks") ?? null
    else => null
  }
  Ok(SealedResult(
    returncode: started.code, stdout: started.stdout, stderr: started.stderr,
    network_mode: mode_text, networks: networks,
  ))
}

## Run a command in a sealed, loopback-free container.
export proc run_sealed(
  image: Str,
  command: List[Str],
  target: targets_lib.Target,
  mounts: List[Mount],
  env_list: List[EnvVar] = [],
  workdir: Str = "/src",
  timeout_sec: Int = 3600,
  read_only: List[Str] = [],
) -> Result[SealedResult, Error] {
  run_container(image, command, "none", target, mounts, env_list, workdir, timeout_sec, read_only)
}

## Run a command in a networked container.
export proc run_networked(
  image: Str,
  command: List[Str],
  target: targets_lib.Target,
  mounts: List[Mount],
  env_list: List[EnvVar] = [],
  workdir: Str = "/src",
  timeout_sec: Int = 3600,
  read_only: List[Str] = [],
) -> Result[SealedResult, Error] {
  run_container(image, command, "bridge", target, mounts, env_list, workdir, timeout_sec, read_only)
}

## Copy the Alpine runtime pieces the reference container needs.
export proc copy_reference_runtime(image: Str, target: targets_lib.Target, destination: Path) -> Result[Unit, Error] {
  destination.mkdir(parents: true)?
  (destination / "usr").mkdir()?
  (destination / "etc").mkdir()?
  let created = checked(
    docker(["create", "--network", "none", "--platform", target.docker_platform, image])?,
    "create reference runtime source",
  )?
  let container_id = created.stdout.trim()
  var removed = false
  defer {
    if !removed {
      match docker(["rm", "--force", container_id]) {
        Ok(result) => {
          if result.code != 0 {
            eprint f"container cleanup failed: failed ({result.code}): {result.stderr.trim()}"
          }
        }
        Err(failure) => { eprint f"container cleanup failed: {failure.message}" }
      }
    }
  }
  for pair in [{source: "/usr/lib", name: "usr"}, {source: "/usr/bin/python3", name: "usr/python3"}, {source: "/usr/bin/make", name: "usr/make"}, {source: "/lib", name: "lib"}] {
    let copied = checked(
      docker(["cp", "--follow-link", f"{container_id}:{pair.source}", (destination / pair.name).display()])?,
      f"copy {pair.source} from reference runtime source",
    )?
    let _ = copied
  }
  (destination / "etc" / f"ld-musl-{target.machine}.path").write("/opt/alpine/lib:/opt/alpine/usr/lib\n")?
  removed = true
  let _ = checked(docker(["rm", "--force", container_id])?, "remove reference runtime source")?
  Ok(())
}

proc host_gateway() -> Str {
  match docker(["network", "inspect", "bridge", "--format", "{{(index .IPAM.Config 0).Gateway}}"]) {
    Ok(result) => {
      let text = if result.code == 0 { result.stdout.trim() } else { "" }
      if text == "" { "172.17.0.1" } else { text }
    }
    Err(_) => "172.17.0.1"
  }
}

proc probe_output(result: common.RunStatus) -> Str {
  common.truncate(result.stdout.trim(), 120)
}

proc wait_status_code(child: ProcessHandle, timeout_ms: Int) -> Result[Int?, Error] {
  match process.wait_timeout([child], time.millis(timeout_ms)) {
    Ok(done) => {
      if let completed = done {
        let status = completed.status
        if status.exited() {
          return Ok(status.exit_code()?)
        }
        if status.signaled() {
          return Ok(128 + status.signal_number()?)
        }
        return Ok(null)
      }
      let _ = child.cancel(signal: "TERM", kill_after: 100ms)
      Ok(null)
    }
    Err(failure) => {
      let _ = child.cancel(signal: "TERM", kill_after: 100ms)
      fail failure.message
    }
  }
}

proc accept_one(listener: TcpListener, timeout: Duration) -> Result[List[Str], Error] {
  var messages: List[Str] = []
  match listener.accept(timeout:) {
    Err(_) => []
    Ok(connection) => {
      var chunks: List[Bytes] = []
      loop {
        match connection.recv(64, timeout: 3s) {
          Ok(chunk) => {
            if chunk.len() == 0 {
              break
            }
            chunks += [chunk]
          }
          Err(failure) => { fail failure.message }
        }
      }
      let _ = connection.close()
      messages += [bytes.concat(chunks).decode_lossy()]
      messages
    }
  }
}

## Self-test the sealed network boundary with a host listener and container probes.
export proc network_boundary_selftest(
  image: Str,
  target: targets_lib.Target,
  workdir: Path,
  runtime: Path,
  probe_script: Path,
) -> Result[Map[Any], Error] {
  workdir.mkdir(parents: true)?
  let listener = net.listen("0.0.0.0", 0)?
  let port = listener.port
  let gateway = host_gateway()
  var received: List[Str] = []
  var errors: List[Str] = []
  var failure: Str? = null
  var host_code: Int? = null
  var host_output: Str? = null
  var gateway_code: Int? = null
  var gateway_output: Str? = null
  var loopback_code: Int? = null
  var loopback_output: Str? = null
  let out_file = fs.tempfile()?
  let err_file = fs.tempfile()?
  let out_path = out_file.root.host_path()? / out_file.path
  let err_path = err_file.root.host_path()? / err_file.path
  let plan = process.command_argv(
    runtime.display(), [runtime.display(), probe_script.display(), "127.0.0.1", f"{port}"],
    cwd: workdir, stdout: out_path, stderr: err_path, new_session: true,
  )
  match spawn plan {
    Ok(child) => {
      match listener.accept(timeout: 5s) {
        Ok(connection) => {
          var chunks: List[Bytes] = []
          loop {
            match connection.recv(64, timeout: 3s) {
              Ok(chunk) => {
                if chunk.len() == 0 { break }
                chunks += [chunk]
              }
              Err(error_text) => {
                errors += [error_text.message]
                break
              }
            }
          }
          let _ = connection.close()
          received += [bytes.concat(chunks).decode_lossy()]
        }
        Err(error_text) => { errors += [error_text.message] }
      }
      let code = wait_status_code(child, 15000)?
      host_code = code
      host_output = common.truncate(out_path.read_text()?.trim(), 120)
    }
    Err(error_text) => { failure = error_text.message }
  }
  if failure == null {
    var arguments: List[Str] = [
      "run", "--rm", "--network", "none", "--platform", target.docker_platform,
      "--volume", f"{runtime.display()}:{PROBE_TARGET}:ro",
      "--volume", f"{probe_script.display()}:{PROBE_SCRIPT}:ro",
      image, PROBE_TARGET, PROBE_SCRIPT,
    ]
    let gateway_argv = arguments + [gateway, f"{port}"]
    match docker(gateway_argv, timeout_sec: 60) {
      Ok(result) => {
        gateway_code = result.code
        gateway_output = probe_output(result)
      }
      Err(error_text) => { failure = error_text.message }
    }
    let loopback_argv = arguments + ["127.0.0.1", f"{port}"]
    match docker(loopback_argv, timeout_sec: 60) {
      Ok(result) => {
        loopback_code = result.code
        loopback_output = probe_output(result)
      }
      Err(error_text) => { failure = error_text.message }
    }
  }
  let lingering = listener.accept(timeout: 0s)
  match lingering {
    Ok(connection) => {
      let _ = connection.close()
      errors += ["an unexpected connection reached the listener"]
    }
    Err(_) => {}
  }
  let _ = listener.close()
  let outside_ok = host_code == 3 and (host_output ?? "") == "CONNECTED"
  let gateway_denied = gateway_code == 0 and (gateway_output ?? "").starts_with("DENIED:")
  let loopback_denied = loopback_code == 0 and (loopback_output ?? "").starts_with("DENIED:")
  let received_ok = json.encode(received)? == json.encode(["cmake-build-network-probe"])?
  let ok = outside_ok and gateway_denied and loopback_denied and received_ok
    and errors.len() == 0 and failure == null
  var report: Map[Any] = {}
  report = report.set("probe", "TCP connect to a listener held by the controller")
  report = report.set("listener", f"0.0.0.0:{port}")
  report = report.set("host_gateway", gateway)
  report = report.set("host_returncode", host_code)
  report = report.set("host_output", host_output)
  report = report.set("gateway_returncode", gateway_code)
  report = report.set("gateway_output", gateway_output)
  report = report.set("loopback_returncode", loopback_code)
  report = report.set("loopback_output", loopback_output)
  report = report.set("listener_received", received)
  report = report.set("errors", errors)
  report = report.set("worker_stopped", true)
  report = report.set("ok", ok)
  report = report.set("error", failure)
  Ok(report)
}
