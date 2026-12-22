##! Build, check, package and qualify the pinned CMake distribution.

use archive
use scripts.audit_lib
use scripts.benchmark_lib
use scripts.cmake_lib
use scripts.common
use scripts.darwin_lib
use hashing
use scripts.inputs_lib
use locks
use scripts.package_lib
use scripts.phases_lib
use scripts.qualify_lib
use scripts.reproduce_lib
use scripts.rust_lib
use scripts.sandbox_lib
use scripts.targets_lib
use scripts.toolchain_lib

let root = common.root()?
let work_dir = root / ".work"
let cache_dir = work_dir / "cache"
let phases_dir = work_dir / "phases"
let build_root = work_dir / "build"
let sources_lock = root / "sources.lock.json"
let bootstrap_lock = root / "bootstrap.lock.json"
let dockerfile = root / "docker/builder.Dockerfile"
let provenance = root / "tests/fixtures/provenance/run.xsh"
let native_result = targets_lib.native_target()
let native_target: targets_lib.Target? = match native_result {
  Ok(value) => value,
  Err(_) => null,
}
let default_target = if let found = native_target {
  found.triple
} else {
  "x86_64-unknown-linux-musl"
}
let tmp_root = work_dir / "tmp"
let interrupted = fs.temp_sibling(tmp_root / "build-interrupted")?
defer common.reraise(interrupted)

on SIGINT [fs, process, error] {
  tmp_root.mkdir(parents: true)?
  common.record_signal(interrupted, "INT")?
  exit 130
}

on SIGHUP [fs, process, error] {
  tmp_root.mkdir(parents: true)?
  common.record_signal(interrupted, "HUP")?
  exit 129
}

on SIGQUIT [fs, process, error] {
  tmp_root.mkdir(parents: true)?
  common.record_signal(interrupted, "QUIT")?
  exit 131
}

on SIGTERM [fs, process, error] {
  tmp_root.mkdir(parents: true)?
  common.record_signal(interrupted, "TERM")?
  exit 143
}

proc target_root(description: targets_lib.Target) -> Path {
  build_root / description.triple
}

proc toolchain_directory(description: targets_lib.Target) -> Path {
  target_root(description) / "phases/prepare/toolchain"
}

proc controller_digest() -> Result[Str, Error] {
  var material: Map[Any] = {}
  material = material.set("build.xsh", common.digest_file(root / "build.xsh")?.sha256)
  material = material.set("scripts", common.tree_digest(root / "scripts")?)
  material = material.set("dockerfile", common.digest_file(dockerfile)?.sha256)
  material = material.set("provenance", common.tree_digest(provenance.parent())?)
  material = material.set("native_fixture", common.tree_digest(root / "tests/fixtures/native")?)
  Ok(common.identity_text(common.canonical_json(material)?))
}

proc selected_inputs(sources: List[locks.Input], description: targets_lib.Target) -> Map[locks.Input] {
  var selected: Map[locks.Input] = {}
  for item in sources {
    if item.target == "all" or item.target == description.triple {
      selected = selected.set(item.name, item)
    }
  }
  selected
}

proc native_triple() -> Str {
  if let found = native_target { found.triple } else { "" }
}

proc pinned_python() -> Result[Str, Error] {
  match common.read_json(bootstrap_lock) {
    Ok(value) => match value.require(Map[Any]) {
      Ok(lock) => {
        let host = system.uname()?
        let section = if host.sysname == "Darwin" { "host_requirements" } else { "linux_requirements" }
        let fields = match lock.get(section) ?? null {
          map_value is Map[Any] => map_value,
          else => map_empty()
        }
        match fields.get("build_python") ?? null {
          text is Str => Ok(text),
          else => Ok("")
        }
      },
      Err(_) => Ok("")
    },
    Err(_) => Ok("")
  }
}

proc map_empty() -> Map[Any] {
  var empty: Map[Any] = {}
  empty
}

proc print_report(report: Map[Any]) -> Result[Unit, Error] {
  let rendered = json.encode(report, pretty: true)?
  print $rendered
  Ok(())
}

proc run_doctor(description: targets_lib.Target) -> Result[Int, Error] {
  let host = system.uname()?
  let docker_value = if description.is_macos {
    null
  } else {
    match common.which("docker") {
      Ok(found) => found,
      Err(_) => null
    }
  }
  var report: Map[Any] = {}
  report = report.set("host", host.machine)
  report = report.set("platform", host.sysname)
  report = report.set("python", pinned_python()?)
  report = report.set("native_target", if let found = native_target { found.triple } else { null })
  report = report.set("target", description.triple)
  report = report.set("docker", docker_value)
  report = report.set("cache", cache_dir.display())
  report = report.set("phases", phases_dir.display())
  let sources_output = match inputs_lib.load_sources(sources_lock) {
    Ok(value) => Ok(value),
    Err(failure) => Err(failure)
  }
  if sources_output is Err(_) {
    let failure = match sources_output { Err(value) => value, Ok(_) => error.failure("") }
    report = report.set("locks", failure.message)
    print_report(report)?
    return Ok(1)
  }
  let sources = match sources_output { Ok(value) => value, Err(_) => [] }
  let bootstrap_output = inputs_lib.load_bootstrap(bootstrap_lock)
  if bootstrap_output is Err(_) {
    let failure = match bootstrap_output { Err(value) => value, Ok(_) => error.failure("") }
    report = report.set("locks", failure.message)
    print_report(report)?
    return Ok(1)
  }
  let bootstrap = match bootstrap_output { Ok(value) => value, Err(_) => inputs_lib.BootstrapLock(builder_base: "", reference_image: "", bootstrap_cmake_version: "", targets: {}) }
  let extras = inputs_lib.bootstrap_inputs(bootstrap, description.triple)
  var selected: List[locks.Input] = []
  for item in sources {
    if item.target == "all" or item.target == description.triple {
      selected += [item]
    }
  }
  var selected_names: List[Str] = []
  for item in selected { selected_names += [item.name] }
  var bootstrap_names: List[Str] = []
  for item in extras { bootstrap_names += [item.name] }
  var sources_report: Map[Any] = {}
  sources_report = sources_report.set("total", sources.len())
  sources_report = sources_report.set("selected", selected_names)
  sources_report = sources_report.set("bootstrap", bootstrap_names)
  report = report.set("sources", sources_report)
  let cache = inputs_lib.Cache(root: cache_dir, offline: false)
  var missing: List[Str] = []
  var all_items = selected
  all_items += extras
  for item in all_items {
    match inputs_lib.cache_require(cache, item) {
      Ok(_) => {}
      Err(_) => { missing += [item.name] }
    }
  }
  report = report.set("cache_missing", missing)
  let tc_dir = toolchain_directory(description)
  if description.is_macos {
    if common.is_dir(tc_dir) {
      match darwin_lib.verify_toolchain(tc_dir, description, work_dir / "tmp") {
        Ok(value) => { report = report.set("toolchain", value) }
        Err(failure) => {
          report = report.set("toolchain_error", failure.message)
          print_report(report)?
          return Ok(1)
        }
      }
    } else {
      report = report.set("toolchain", null)
    }
    print_report(report)?
    return Ok(0)
  }
  if common.is_dir(tc_dir) {
    match toolchain_lib.verify(tc_dir, description) {
      Ok(value) => { report = report.set("toolchain", value) }
      Err(failure) => {
        report = report.set("toolchain_error", failure.message)
        print_report(report)?
        return Ok(1)
      }
    }
  } else {
    report = report.set("toolchain", null)
  }
  print_report(report)?
  Ok(0)
}

proc fetch_one(cache: inputs_lib.Cache, item: locks.Input) -> Result[Int, Error] {
  var outcome = "cached"
  match inputs_lib.cache_require(cache, item) {
    Ok(_) => {}
    Err(_) => {
      let _ = inputs_lib.cache_fetch(cache, item)?
      outcome = "downloaded"
    }
  }
  let object = inputs_lib.cache_require(cache, item)?
  let size = item.size ?? common.digest_file(object)?.size
  print f"{item.name} {item.version} {outcome} {size} B"
  Ok(size)
}

proc run_fetch(description: targets_lib.Target, vendor_in_container: Bool) -> Result[Int, Error] {
  if vendor_in_container {
    if !sandbox_lib.in_container() or native_target == null {
      fail "Rust vendoring requires a native builder container"
    }
    let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
    let sources = inputs_lib.load_sources(sources_lock)?
    var source_item: locks.Input? = null
    for item in sources {
      if item.name == "rustls-ffi-source" { source_item = item }
    }
    let source = if let found = source_item {
      found
    } else {
      fail "source lock lacks rustls-ffi-source"
    }
    let native = native_target
    let rust_dir = work_dir / "rust" / native.triple
    let cache = inputs_lib.Cache(root: cache_dir, offline: true)
    let vendored = rust_lib.vendor(cache, inputs_lib.bootstrap_inputs(lock, native.triple), source,
      root / "patches/rustls-ffi/0001-graviola-provider.patch", rust_dir, work_dir / "tmp")?
    let _ = rust_lib.check_vendored(vendored, rust_dir / "phases/tools/bin", description.triple, work_dir / "tmp")?
    print f"TLS dependency gate passed for {description.triple}"
    return Ok(0)
  }
  let sources = inputs_lib.load_sources(sources_lock)?
  let bootstrap = inputs_lib.load_bootstrap(bootstrap_lock)?
  var all_items: List[locks.Input] = []
  for item in sources {
    if item.target == "all" or item.target == description.triple {
      all_items += [item]
    }
  }
  all_items += inputs_lib.bootstrap_inputs(bootstrap, description.triple)
  let cache = inputs_lib.Cache(root: cache_dir, offline: false)
  var total = 0
  for item in all_items {
    total += fetch_one(cache, item)?
  }
  print f"{all_items.len()} inputs, {total} B, cache {cache_dir.display()}"
  if description.is_macos {
    return Ok(0)
  }
  sandbox_lib.pull_image(bootstrap, description.docker_platform)?
  sandbox_lib.pull_reference(bootstrap, description.docker_platform)?
  print f"builder base {bootstrap.builder_base} for {description.docker_platform}"
  print f"reference base {bootstrap.reference_image} for {description.docker_platform}"
  if native_target == null {
    fail "Rust vendoring requires a supported native machine"
  }
  let native = native_target
  var rust_source: locks.Input? = null
  for item in sources {
    if item.name == "rustls-ffi-source" { rust_source = item }
  }
  if rust_source == null {
    fail "source lock lacks rustls-ffi-source"
  }
  let native_inputs = inputs_lib.bootstrap_inputs(bootstrap, native.triple)
  for item in native_inputs {
    match inputs_lib.cache_require(cache, item) {
      Ok(_) => {}
      Err(_) => { let _ = inputs_lib.cache_fetch(cache, item)? }
    }
  }
  let rust_dir = work_dir / "rust" / native.triple
  let _ = rust_lib.install_tools(cache, native_inputs, rust_dir, work_dir / "tmp")?
  if native.triple != description.triple {
    sandbox_lib.pull_image(bootstrap, native.docker_platform)?
  }
  let tag = sandbox_lib.build_image(bootstrap, native, dockerfile, cache, work_dir / "tmp/image")?
  sandbox_lib.run_fetch(tag, native, root, description.triple)?
  Ok(0)
}

type PrepareContext = {cache: inputs_lib.Cache, toolchain_input: locks.Input, musl_input: locks.Input, headers: locks.Input, description: targets_lib.Target}
type BootstrapContext = {cache: inputs_lib.Cache, cmake_item: locks.Input, samurai_item: locks.Input, ninja_item: locks.Input, tc: Path, sysroot: Path, description: targets_lib.Target, bootstrap_version: Str}
type ConfigureContext = {bootstrap_dir: Path, tc: Path, description: targets_lib.Target}
type BuildContext = {bootstrap: Path, prepared: Path, archive: Path, inventory: List[inputs_lib.Patch], description: targets_lib.Target, cmake_version: Str, rustls_version: Str, mode: Str, kache: Path, compiler_cache: Path}
type ReferenceContext = {bootstrap: Path, prepared: Path, description: targets_lib.Target, version: Str}
type StageContext = {cmake_phase: Path, target: Str, version: Str, licenses_dir: Path, notice: Path, toolchain: Path}
type QualifyContext = {target: targets_lib.Target, image: Str, size_budgets: Map[Any], version: Str}

proc prepare_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is PrepareContext => value, else => { fail "invalid prepare context" } }
  let archive_path = inputs_lib.cache_require(ctx.cache, ctx.toolchain_input)?
  let tc_dir = toolchain_lib.install(archive_path, directory / "toolchain")?
  let identity = toolchain_lib.verify(tc_dir, ctx.description)?
  common.write_json_sorted(directory / "toolchain.json", identity)?
  let musl_archive = inputs_lib.cache_require(ctx.cache, ctx.musl_input)?
  let headers_apk = inputs_lib.cache_require(ctx.cache, ctx.headers)?
  let sysroot_dir = directory / "sysroot"
  let _ = toolchain_lib.build_sysroot(musl_archive, headers_apk, tc_dir, ctx.description,
    sysroot_dir, work_dir / "tmp" / f"sysroot-{process.current_pid()?}")?
  let sysroot_report = toolchain_lib.verify_sysroot(sysroot_dir, ctx.description, tc_dir)?
  common.write_json_sorted(directory / "sysroot.json", sysroot_report)?
  let runtime = applet.current_exe()?
  let env_map = common.current_environment()?
  let command = [
    runtime.display(), provenance.display(), "--toolchain", tc_dir.display(),
    "--sysroot", sysroot_dir.display(), "--target", ctx.description.triple,
    "--work", (directory / "fixture").display(), "--output", (directory / "provenance.json").display(),
  ]
  let fixture = match common.run_capture(command, cwd: root, env_map:) {
    Ok(value) => value,
    Err(failure) => { fail f"provenance fixture failed: {failure.message}" }
  }
  if fixture.code != 0 {
    fail f"provenance fixture failed ({fixture.code}):\n{fixture.stdout}\n{fixture.stderr}"
  }
  print (fixture.stdout.trim())
  Ok(())
}

proc prepare_inside(description: targets_lib.Target) -> Result[Int, Error] {
  let _ = inputs_lib.verify_inventory(root / "patches")?
  let sources = inputs_lib.load_sources(sources_lock)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let cache = inputs_lib.Cache(root: cache_dir, offline: true)
  let selected = selected_inputs(sources, description)
  let extras = inputs_lib.bootstrap_inputs(lock, description.triple)
  let toolchain_input = selected.get(f"llvm-toolchain-{description.machine}")?
  let musl_input = selected.get("musl-source")?
  var headers: locks.Input? = null
  for item in extras {
    if item.name == "linux-headers" { headers = item }
  }
  let headers_value = if let found = headers {
    found
  } else {
    fail f"{description.triple}: lock lacks toolchain, musl, or linux-headers"
  }
  var all_items: List[locks.Input] = []
  var inputs_map: Map[Str] = {}
  inputs_map = inputs_map.set("toolchain", toolchain_input.sha256)
  inputs_map = inputs_map.set("musl", musl_input.sha256)
  inputs_map = inputs_map.set("linux-headers", headers_value.sha256)
  inputs_map = inputs_map.set("controller", controller_digest()?)
  inputs_map = inputs_map.set("image", sandbox_lib.image_fingerprint(lock, description, dockerfile)?)
  let phases = phases_lib.PhaseCache(root: target_root(description) / "phases")
  let context = PrepareContext(cache:, toolchain_input:, musl_input:, headers: headers_value, description:)
  let action: phases_lib.PhaseAction = prepare_action
  let result = phases_lib.phase_run(phases, "prepare", inputs_map, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"prepare {state} at {result.directory} ({result.fingerprint[0..16]})"
  let _ = all_items
  Ok(0)
}

proc run_prepare(description: targets_lib.Target, in_container: Bool) -> Result[Int, Error] {
  let _ = inputs_lib.verify_inventory(root / "patches")?
  if description.is_macos {
    if in_container {
      fail "macOS targets build natively; --in-container does not apply"
    }
    let sources = inputs_lib.load_sources(sources_lock)?
    let _ = darwin_lib.prepare(description, inputs_lib.Cache(root: cache_dir, offline: false), sources, root, work_dir / "tmp")?
    return Ok(0)
  }
  if in_container {
    if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
      fail "prepare requires a sealed container with only loopback networking"
    }
    return prepare_inside(description)
  }
  let host = system.uname()?
  if host.machine != description.machine {
    fail f"--target {description.triple} does not match the running machine ({host.machine}); no emulation is used"
  }
  let sources = inputs_lib.load_sources(sources_lock)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let cache = inputs_lib.Cache(root: cache_dir, offline: false)
  let selected = selected_inputs(sources, description)
  var all_items: List[locks.Input] = []
  for entry in selected { all_items += [entry.value] }
  all_items += inputs_lib.bootstrap_inputs(lock, description.triple)
  var missing: List[Str] = []
  for item in all_items {
    match inputs_lib.cache_require(cache, item) {
      Ok(_) => {}
      Err(_) => { missing += [item.name] }
    }
  }
  if missing.len() > 0 {
    let listed = missing.join(separator: ", ")
    fail f"missing locked inputs: {listed}; run `build.xsh fetch`"
  }
  let tag = sandbox_lib.build_image(lock, description, dockerfile, cache, work_dir / "tmp/image")?
  let runtime = applet.current_exe()?
  let probe = sandbox_lib.network_boundary_selftest(tag, description, work_dir / "tmp/probe", runtime, root / "scripts/net_probe.xsh")?
  let probe_ok = match probe.get("ok") ?? null { flag is Bool => flag, else => false }
  if !probe_ok {
    let encoded = json.encode(probe, pretty: true)?
    fail f"network boundary probe failed: {encoded}"
  }
  let mounts: List[sandbox_lib.Mount] = [{host: root, container: "/src"}]
  let env_vars: List[sandbox_lib.EnvVar] = [{name: "TMPDIR", value: "/src/.work/tmp"}]
  let result = sandbox_lib.run_sealed(
    tag, ["/opt/xsh/xsh", "/src/build.xsh", "prepare", "--target", description.triple, "--in-container"],
    description, mounts, env_vars, timeout_sec: 3600,
  )?
  if result.returncode != 0 {
    io.write_stdout(result.stdout)?
    eprint $result.stderr
    fail f"prepare failed inside the sealed container ({result.returncode})"
  }
  io.write_stdout(result.stdout)?
  var evidence: Map[Any] = {}
  evidence = evidence.set("image", tag)
  evidence = evidence.set("image_fingerprint", sandbox_lib.image_fingerprint(lock, description, dockerfile)?)
  evidence = evidence.set("network_mode", result.network_mode)
  evidence = evidence.set("networks", result.networks)
  evidence = evidence.set("probe", probe)
  let target_dir = target_root(description)
  target_dir.mkdir(parents: true)?
  common.write_json_sorted(target_dir / "isolation.json", evidence)?
  let rendered = json.encode(evidence, pretty: true)?
  print $rendered
  Ok(0)
}

proc bootstrap_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is BootstrapContext => value, else => { fail "invalid bootstrap context" } }
  let cmake_archive = inputs_lib.cache_require(ctx.cache, ctx.cmake_item)?
  let samurai_archive = inputs_lib.cache_require(ctx.cache, ctx.samurai_item)?
  let ninja_archive = inputs_lib.cache_require(ctx.cache, ctx.ninja_item)?
  cmake_lib.bootstrap_build(cmake_archive, samurai_archive, ninja_archive, directory, ctx.tc, ctx.sysroot, ctx.description, ctx.bootstrap_version)
}

proc configure_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is ConfigureContext => value, else => { fail "invalid configure context" } }
  cmake_lib.bootstrap_configure(ctx.bootstrap_dir, directory, ctx.tc, ctx.description)
}

proc configure_inside(description: targets_lib.Target) -> Result[Int, Error] {
  let _ = prepare_inside(description)?
  let sources = inputs_lib.load_sources(sources_lock)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let selected = selected_inputs(sources, description)
  let cache = inputs_lib.Cache(root: cache_dir, offline: true)
  let cmake_item = selected.get("cmake-source")?
  let samurai_item = selected.get("samurai-source")?
  let ninja_item = selected.get("ninja-source")?
  let phases = phases_lib.PhaseCache(root: target_root(description) / "phases")
  let prepared = target_root(description) / "phases/prepare"
  let prepare_record = match json.decode((prepared / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let prepare_digest = match prepare_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let tc = prepared / "toolchain"
  let _ = toolchain_lib.verify(tc, description)?
  let image = sandbox_lib.image_fingerprint(lock, description, dockerfile)?
  let controller = controller_digest()?
  var inputs_map: Map[Str] = {}
  inputs_map = inputs_map.set("prepare", prepare_digest)
  inputs_map = inputs_map.set("cmake", cmake_item.sha256)
  inputs_map = inputs_map.set("samurai", samurai_item.sha256)
  inputs_map = inputs_map.set("ninja", ninja_item.sha256)
  inputs_map = inputs_map.set("bootstrap_version", common.identity_text(lock.bootstrap_cmake_version))
  inputs_map = inputs_map.set("image", image)
  inputs_map = inputs_map.set("controller", controller)
  let bootstrap_context = BootstrapContext(cache:, cmake_item:, samurai_item:, ninja_item:, tc:, sysroot: prepared / "sysroot", description:, bootstrap_version: lock.bootstrap_cmake_version)
  let bootstrap_action_ref: phases_lib.PhaseAction = bootstrap_action
  let built = phases_lib.phase_run(phases, "bootstrap", inputs_map, bootstrap_context, bootstrap_action_ref)?
  let built_record = match json.decode((built.directory / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let built_digest = match built_record.get("output_digest") ?? null { text is Str => text, else => "" }
  var configure_inputs: Map[Str] = {}
  configure_inputs = configure_inputs.set("bootstrap", built_digest)
  configure_inputs = configure_inputs.set("image", image)
  configure_inputs = configure_inputs.set("controller", controller)
  let configure_context = ConfigureContext(bootstrap_dir: built.directory, tc:, description:)
  let configure_action_ref: phases_lib.PhaseAction = configure_action
  let result = phases_lib.phase_run(phases, "configure", configure_inputs, configure_context, configure_action_ref)?
  let state = if result.reused { "reused" } else { "built" }
  print f"configure {state} at {result.directory} ({result.fingerprint[0..16]})"
  Ok(0)
}

proc run_configure(description: targets_lib.Target, in_container: Bool) -> Result[Int, Error] {
  if in_container {
    if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
      fail "configure requires a sealed container with only loopback networking"
    }
    return configure_inside(description)
  }
  let _ = run_prepare(description, false)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let tag = sandbox_lib.image_tag(lock, description, dockerfile)?
  let mounts: List[sandbox_lib.Mount] = [{host: root, container: "/src"}]
  let env_vars: List[sandbox_lib.EnvVar] = [{name: "TMPDIR", value: "/src/.work/tmp"}]
  let result = sandbox_lib.run_sealed(
    tag, ["/opt/xsh/xsh", "/src/build.xsh", "configure", "--target", description.triple, "--in-container"],
    description, mounts, env_vars, timeout_sec: 3600,
  )?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    eprint $result.stderr
    fail f"configure failed inside the sealed container ({result.returncode})"
  }
  Ok(0)
}

proc cmake_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is BuildContext => value, else => { fail "invalid build context" } }
  cmake_lib.build_cmake(ctx.bootstrap, ctx.prepared, ctx.archive, ctx.inventory, directory,
    ctx.description, ctx.cmake_version, ctx.rustls_version, ctx.mode, ctx.kache, ctx.compiler_cache)
}

proc darwin_prepare_build(description: targets_lib.Target) -> Result[Map[Any], Error] {
  let sources = inputs_lib.load_sources(sources_lock)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let cache = inputs_lib.Cache(root: cache_dir, offline: true)
  let selected = selected_inputs(sources, description)
  let rustls_item = selected.get("rustls-ffi-source")?
  let prepared = darwin_lib.prepare(description, cache, sources, root, work_dir / "tmp")?
  let rustls_archive = darwin_lib.build_rustls(description, cache, lock, root, work_dir / "tmp", prepared, rustls_item)?
  let bootstrap_dir = darwin_lib.bootstrap(description, cache, sources, prepared, root)?
  let cmake_phase = darwin_lib.build_cmake(description, cache, sources, root, prepared, rustls_archive, bootstrap_dir)?
  var result: Map[Any] = {}
  result = result.set("prepared", prepared)
  result = result.set("rustls_archive", rustls_archive)
  result = result.set("bootstrap_dir", bootstrap_dir)
  result = result.set("cmake_phase", cmake_phase)
  Ok(result)
}

proc stage_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is StageContext => value, else => { fail "invalid stage context" } }
  package_lib.stage(ctx.cmake_phase, directory, ctx.target, ctx.version, ctx.licenses_dir, ctx.notice)?
  for name in ["cmake", "ctest", "cpack"] {
    audit_lib.strip_debug_elf(ctx.cmake_phase / "build/bin" / name, directory / "bin" / name,
      targets_lib.target_for_triple(ctx.target)?, ctx.toolchain)
  }
  Ok(())
}

proc darwin_stage(description: targets_lib.Target, cmake_phase: Path) -> Result[Path, Error] {
  let sources = inputs_lib.load_sources(sources_lock)?
  var version = ""
  for item in sources {
    if item.name == "cmake-source" { version = item.version }
  }
  let phases = phases_lib.PhaseCache(root: darwin_lib.phases_root(root, description))
  let cmake_record = match json.decode((cmake_phase / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let cmake_digest = match cmake_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let prepared = phases.root / "prepare"
  var inputs_map: Map[Str] = {}
  inputs_map = inputs_map.set("cmake", cmake_digest)
  inputs_map = inputs_map.set("controller", controller_digest()?)
  inputs_map = inputs_map.set("licenses", common.tree_digest(root / "licenses")?)
  inputs_map = inputs_map.set("notice", common.digest_file(root / "NOTICE")?.sha256?)
  var context: Map[Any] = {}
  context = context.set("cmake_phase", cmake_phase.display())
  context = context.set("target", description.triple)
  context = context.set("version", version)
  context = context.set("licenses_dir", (root / "licenses").display())
  context = context.set("notice", (root / "NOTICE").display())
  context = context.set("toolchain", (prepared / "toolchain").display())
  let action: phases_lib.PhaseAction = darwin_stage_action
  let result = phases_lib.phase_run(phases, "stage", inputs_map, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"stage {state} at {result.directory}"
  Ok(result.directory)
}

proc darwin_stage_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let fields = match context { value is Map[Any] => value, else => { fail "invalid stage context" } }
  let cmake_phase = Path(fields.get("cmake_phase")?.require(Str)?)
  let target = fields.get("target")?.require(Str)?
  let version = fields.get("version")?.require(Str)?
  let licenses_dir = Path(fields.get("licenses_dir")?.require(Str)?)
  let notice = Path(fields.get("notice")?.require(Str)?)
  let toolchain = Path(fields.get("toolchain")?.require(Str)?)
  package_lib.stage(cmake_phase, directory, target, version, licenses_dir, notice)?
  let description = targets_lib.target_for_triple(target)?
  for name in ["cmake", "ctest", "cpack"] {
    audit_lib.strip_debug_macho(cmake_phase / "build/bin" / name, directory / "bin" / name, description, toolchain / "bin")?
  }
  Ok(())
}

proc build_inside(description: targets_lib.Target, mode: Str) -> Result[Int, Error] {
  let _ = configure_inside(description)?
  let _ = inputs_lib.load_bootstrap(bootstrap_lock)?
  let sources = selected_inputs(inputs_lib.load_sources(sources_lock)?, description)
  if !("cmake-source" in sources) or !("rustls-ffi-source" in sources) {
    fail "source lock lacks CMake or Rustls"
  }
  let inventory = inputs_lib.verify_inventory(root / "patches")?
  let prepared = target_root(description) / "phases/prepare"
  let bootstrap_directory = target_root(description) / "phases/bootstrap"
  let archive = rust_lib.build_static(work_dir / "rust" / description.triple, prepared, description,
    work_dir / "tmp/build-kache", work_dir / "tmp")?
  let bootstrap_record = match json.decode((bootstrap_directory / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let prepare_record = match json.decode((prepared / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let rust_record = match json.decode((archive.parent().parent().parent().parent() / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let _ = rust_record
  let rust_digest = rust_lib.phase_digest(archive.parent().parent().parent().parent())?
  var patch_rows: List[Any] = []
  for item in inventory { patch_rows += [[item.name, item.sha256]] }
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  var inputs_map: Map[Str] = {}
  inputs_map = inputs_map.set("prepare", match prepare_record.get("output_digest") ?? null { text is Str => text, else => "" })
  inputs_map = inputs_map.set("bootstrap", match bootstrap_record.get("output_digest") ?? null { text is Str => text, else => "" })
  inputs_map = inputs_map.set("rustls", rust_digest)
  inputs_map = inputs_map.set("patches", common.identity_text(common.canonical_json(patch_rows)?))
  inputs_map = inputs_map.set("image", sandbox_lib.image_fingerprint(lock, description, dockerfile)?)
  inputs_map = inputs_map.set("controller", controller_digest()?)
  inputs_map = inputs_map.set("mode", common.identity_text(mode))
  if mode == "development" {
    inputs_map = inputs_map.set("compiler_cache", rust_lib.wrapper_identity(work_dir / "tmp/build-kache")?)
  }
  let phases = phases_lib.PhaseCache(root: target_root(description) / "phases")
  var cmake_version = "4.4.5"
  var found_cmake = false
  for item in inputs_lib.load_sources(sources_lock)? {
    if item.name == "cmake-source" { cmake_version = item.version; found_cmake = true }
  }
  let _ = found_cmake
  var rustls_version = "0.15.7"
  for item in inputs_lib.load_sources(sources_lock)? {
    if item.name == "rustls-ffi-source" { rustls_version = item.version }
  }
  let context = BuildContext(bootstrap: bootstrap_directory, prepared:, archive:, inventory:, description:, cmake_version:, rustls_version:, mode:, kache: work_dir / "tmp/build-kache", compiler_cache: work_dir / "compiler-cache" / description.triple)
  let action: phases_lib.PhaseAction = cmake_action
  let result = phases_lib.phase_run(phases, "cmake", inputs_map, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"cmake {state} at {result.directory} ({result.fingerprint[0..16]})"
  Ok(0)
}

proc run_build(description: targets_lib.Target, in_container: Bool, qualification_build: Bool) -> Result[Int, Error] {
  if description.is_macos {
    if in_container or qualification_build {
      fail "macOS targets build natively without container or cache options"
    }
    let _ = darwin_prepare_build(description)?
    return Ok(0)
  }
  let mode = if qualification_build { "qualification" } else { "development" }
  if in_container {
    if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
      fail "build requires a sealed container with only loopback networking"
    }
    if native_target == null or native_triple() != description.triple {
      fail f"{description.triple} does not match the running machine; no emulation is used"
    }
    return build_inside(description, mode)
  }
  let _ = run_configure(description, false)?
  let scratch = work_dir / "tmp"
  scratch.mkdir(parents: true)?
  let inherited_path = env.get_or("PATH", "")?
  let home = env.get_or("HOME", "")?
  let wrapper_text = match common.which("kache", f"{inherited_path}:{home}/.cargo/bin") {
    Ok(found) => if let value = found { value } else { fail "kache is required for Rust builds" },
    Err(failure) => { fail failure.message }
  }
  let _ = rust_lib.install_wrapper(Path(wrapper_text), scratch)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let tag = sandbox_lib.image_tag(lock, description, dockerfile)?
  var command: List[Str] = ["/opt/xsh/xsh", "/src/build.xsh", "build", "--target", description.triple, "--in-container"]
  if qualification_build {
    command += ["--qualification-build"]
  }
  let mounts: List[sandbox_lib.Mount] = [{host: root, container: "/src"}]
  let env_vars: List[sandbox_lib.EnvVar] = [{name: "TMPDIR", value: "/src/.work/tmp"}]
  let result = sandbox_lib.run_sealed(tag, command, description, mounts, env_vars, timeout_sec: 7200)?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    eprint $result.stderr
    fail f"build failed inside the sealed container ({result.returncode})"
  }
  Ok(0)
}

proc reference_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context { value is ReferenceContext => value, else => { fail "invalid reference context" } }
  cmake_lib.reference_build(ctx.bootstrap, ctx.prepared, directory, ctx.description, ctx.version)
}

proc run_test(description: targets_lib.Target, suite: Str, in_container: Bool, prepare_only: Bool) -> Result[Int, Error] {
  if description.is_macos {
    if suite != "basic" {
      fail f"suite {suite} is not implemented for {description.triple}; available: basic"
    }
    if in_container {
      fail "macOS targets test natively; --in-container does not apply"
    }
    let built = darwin_prepare_build(description)?
    let cmake_phase = match built.get("cmake_phase") ?? null {
      value is Path => value,
      else => { fail "invalid darwin build result" }
    }
    let stage_dir = darwin_stage(description, cmake_phase)?
    var version = ""
    for item in inputs_lib.load_sources(sources_lock)? {
      if item.name == "cmake-source" { version = item.version }
    }
    let report = audit_lib.verify_macho_prefix(stage_dir, description, version, null, work_dir / "tmp/verify-basic")?
    let display_version = report.get("version")?.require(Str)?
    let hello = report.get("hello")?.require(Str)?
    print f"basic suite passed: {display_version}, hello={hello}"
    return Ok(0)
  }
  let suites = ["basic", "parity", "network", "projects", "upstream"]
  let suites_text = suites.join(separator: ", ")
  let selected = suite.split(separator: ",")
  var seen: Set[Str] = set.empty()
  for name in selected {
    if !(name in suites) or name in seen {
      fail f"unsupported test suite {suite}; available: {suites_text}"
    }
    seen = seen.add(name)
  }
  if in_container {
    if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
      fail "test staging requires a sealed container with only loopback networking"
    }
    if native_target == null or native_triple() != description.triple {
      fail f"{description.triple} does not match the running machine; no emulation is used"
    }
    let _ = build_inside(description, "qualification")?
    let rust_phases = work_dir / "rust" / description.triple / "phases"
    let _ = rust_lib.check_vendored(rust_phases / "vendor", rust_phases / "tools/bin", description.triple, work_dir / "tmp")?
    let phases = phases_lib.PhaseCache(root: target_root(description) / "phases")
    if "upstream" in selected {
      let prepared = phases.root / "prepare"
      let bootstrap_directory = phases.root / "bootstrap"
      let prepare_record = match json.decode((prepared / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
      let bootstrap_record = match json.decode((bootstrap_directory / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
      var version = ""
      for item in inputs_lib.load_sources(sources_lock)? {
        if item.name == "cmake-source" { version = item.version }
      }
      let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
      var inputs_map: Map[Str] = {}
      inputs_map = inputs_map.set("prepare", match prepare_record.get("output_digest") ?? null { text is Str => text, else => "" })
      inputs_map = inputs_map.set("bootstrap", match bootstrap_record.get("output_digest") ?? null { text is Str => text, else => "" })
      inputs_map = inputs_map.set("image", sandbox_lib.image_fingerprint(lock, description, dockerfile)?)
      inputs_map = inputs_map.set("controller", controller_digest()?)
      let context = ReferenceContext(bootstrap: bootstrap_directory, prepared:, description:, version:)
      let action: phases_lib.PhaseAction = reference_action
      let result = phases_lib.phase_run(phases, "reference", inputs_map, context, action)?
      let state = if result.reused { "reused" } else { "built" }
      print f"reference {state} at {result.directory}"
    }
    let cmake_phase = phases.root / "cmake"
    let record = match json.decode((cmake_phase / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
    var version = ""
    for item in inputs_lib.load_sources(sources_lock)? {
      if item.name == "cmake-source" { version = item.version }
    }
    var license_inputs: Map[Str] = {}
    license_inputs = license_inputs.set("cmake", match record.get("output_digest") ?? null { text is Str => text, else => "" })
    license_inputs = license_inputs.set("controller", controller_digest()?)
    license_inputs = license_inputs.set("licenses", common.tree_digest(root / "licenses")?)
    license_inputs = license_inputs.set("notice", common.digest_file(root / "NOTICE")?.sha256?)
    let context = StageContext(cmake_phase:, target: description.triple, version:, licenses_dir: root / "licenses", notice: root / "NOTICE", toolchain: phases.root / "prepare/toolchain/bin")
    let action: phases_lib.PhaseAction = stage_action
    let result = phases_lib.phase_run(phases, "stage", license_inputs, context, action)?
    let state = if result.reused { "reused" } else { "built" }
    print f"stage {state} at {result.directory}"
    return Ok(0)
  }
  let _ = run_build(description, false, true)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let image = sandbox_lib.image_tag(lock, description, dockerfile)?
  var command: List[Str] = ["/opt/xsh/xsh", "/src/build.xsh", "test", "--target", description.triple, "--suite", suite, "--in-container"]
  let mounts: List[sandbox_lib.Mount] = [{host: root, container: "/src"}]
  let env_vars: List[sandbox_lib.EnvVar] = [{name: "TMPDIR", value: "/src/.work/tmp"}]
  let result = sandbox_lib.run_sealed(image, command, description, mounts, env_vars, timeout_sec: 7200)?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    fail f"staging failed inside the sealed container ({result.returncode}):\n{result.stderr}"
  }
  if !prepare_only {
    let phase = target_root(description) / "phases/stage"
    for name in selected {
      if name == "basic" { let _ = qualify_lib.basic_qualify(root, phase, image, description)? }
      if name == "parity" { let _ = qualify_lib.parity_qualify(root, phase, image, description)? }
      if name == "network" { let _ = qualify_lib.network_qualify(root, phase, image, description)? }
      if name == "projects" { let _ = qualify_lib.projects_qualify(root, phase, image, description)? }
      if name == "upstream" { let _ = qualify_lib.upstream_qualify(root, phase, image, description)? }
    }
  }
  Ok(0)
}

proc source_commit() -> Result[Str, Error] {
  let status = common.run_capture([
    "git", "status", "--porcelain", "--untracked-files=all", "--", "build.xsh", "scripts", "docker",
    "patches", "tests", "licenses", "NOTICE", "sources.lock.json", "bootstrap.lock.json", "release-budgets.json",
  ], cwd: root)?
  if status.code != 0 {
    fail f"git status failed: {status.stderr.trim()}"
  }
  if status.stdout != "" {
    fail "packaging requires committed build and qualification inputs"
  }
  let head = common.run_capture(["git", "rev-parse", "HEAD"], cwd: root)?
  if head.code != 0 {
    fail f"git rev-parse failed: {head.stderr.trim()}"
  }
  let commit = head.stdout.trim()
  if !rx"^[0-9a-f]{40}$".matches(commit) {
    fail "repository commit identity is invalid"
  }
  Ok(commit)
}

proc archive_epoch(source_archive: Path) -> Result[Int, Error] {
  let entries = match archive.list(source_archive, .Tar, compression: .Auto) {
    Ok(listing) => listing |> collect(),
    Err(failure) => { fail failure.message }
  }
  if entries.len() == 0 {
    fail "cmake source archive is empty"
  }
  Ok(entries[0].modified ?? 0)
}

proc package_inside(description: targets_lib.Target, commit: Str) -> Result[Path, Error] {
  let sources = inputs_lib.load_sources(sources_lock)?
  var source_item: locks.Input? = null
  var toolchain_item: locks.Input? = null
  for item in sources {
    if item.name == "cmake-source" { source_item = item }
    if item.name == f"llvm-toolchain-{description.machine}" { toolchain_item = item }
  }
  let source = if let found = source_item {
    found
  } else {
    fail "source lock lacks cmake-source"
  }
  let toolchain_input = if let found = toolchain_item {
    found
  } else {
    fail f"source lock lacks llvm-toolchain-{description.machine}"
  }
  let cache = inputs_lib.Cache(root: cache_dir, offline: true)
  let source_archive = inputs_lib.cache_require(cache, source)?
  let epoch = archive_epoch(source_archive)?
  let phases = target_root(description) / "phases"
  let cmake_phase = phases / "cmake"
  let cmake_record = match json.decode((cmake_phase / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let stage_phase = phases / "stage"
  let stage_record = match json.decode((stage_phase / "phase.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let cmake_digest = match cmake_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let stage_digest = match stage_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let cmake_inputs = match cmake_record.get("inputs") ?? null { map_value is Map[Any] => map_value, else => map_empty() }
  if (cmake_inputs.get("mode") ?? null) != common.identity_text("qualification") {
    fail "packaging requires an uncached qualification build"
  }
  if common.exists(cmake_phase / "state.json") or common.tree_digest(cmake_phase, exclude: ["phase.json", "state.json"])? != cmake_digest {
    fail "built CMake no longer matches its phase record"
  }
  let stage_inputs = match stage_record.get("inputs") ?? null { map_value is Map[Any] => map_value, else => map_empty() }
  if common.exists(stage_phase / "state.json") or (stage_inputs.get("cmake") ?? null) != cmake_digest
    or common.tree_digest(stage_phase, exclude: ["phase.json", "state.json"])? != stage_digest {
    fail "staged CMake no longer matches its phase record"
  }
  let isolation = match json.decode((target_root(description) / "isolation.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let probe = match isolation.get("probe") ?? null { map_value is Map[Any] => map_value, else => map_empty() }
  let probe_ok = match probe.get("ok") ?? null { flag is Bool => flag, else => false }
  if (isolation.get("network_mode") ?? null) != "none" or !probe_ok {
    fail "packaging requires successful network isolation evidence"
  }
  let inventory = inputs_lib.verify_inventory(root / "patches")?
  var patch_rows: List[Any] = []
  for item in inventory { patch_rows += [[item.name, item.sha256]] }
  let patch_identity = common.identity_text(common.canonical_json(patch_rows)?)
  let cache_lines = (cmake_phase / "build/CMakeCache.txt").read_text()?.split(separator: "\n")
  let flag_names = [
    "CMAKE_C_FLAGS", "CMAKE_C_FLAGS_RELEASE", "CMAKE_CXX_FLAGS", "CMAKE_CXX_FLAGS_RELEASE",
    "CMAKE_EXE_LINKER_FLAGS", "CMAKE_C_STANDARD_LIBRARIES", "CMAKE_CXX_STANDARD_LIBRARIES",
  ]
  var flags: Map[Any] = {}
  var present: Set[Str] = set.empty()
  for line in cache_lines {
    let colon = line.find(":")
    let equals = line.find("=")
    if colon != null and equals != null {
      let key = line.byte_slice(0, colon ?? 0)
      present = present.add(key)
      if key in flag_names {
        let parts = line.split(separator: "=", maxsplit: 1)
        flags = flags.set(key, parts[1])
      }
    }
  }
  var missing_flags = false
  for name in flag_names {
    if !(name in present) { missing_flags = true }
  }
  if missing_flags {
    fail "built CMake cache lacks effective compiler or linker flags"
  }
  let toolchain_report = match json.decode((phases / "prepare/toolchain.json").read_text()?) { Ok(value) => value.require(Map[Any])?, Err(failure) => { fail failure.message } }
  let compiler = match toolchain_report.get("clang") ?? null { text is Str => text, else => "" }
  let rust_root = work_dir / "rust" / description.triple / "phases"
  let projects = fs.children(rust_root / "vendor/source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let tools = rust_root / "tools/bin"
  let work_tmp = work_dir / "tmp"
  work_tmp.mkdir(parents: true)?
  let cargo_home = common.mkdtemp("package-cargo-", work_tmp)?
  defer cargo_home.remove(missing_ok: true)
  rust_lib.cargo_config(cargo_home, rust_root / "vendor")?
  var env_map = rust_lib.rust_environment()?
  env_map = common.environment_set(env_map, "CARGO_HOME", cargo_home.display())
  env_map = common.environment_set(env_map, "TMPDIR", work_tmp.display())
  env_map = common.environment_set(env_map, "RUSTC", (tools / "rustc").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  let inherited_path = common.environment_text(env_map, "PATH")
  env_map = common.environment_set(env_map, "PATH", f"{tools.display()}:{inherited_path}")
  let rust_closure = rust_lib.rust_run([
    (tools / "cargo").display(), "tree", "--manifest-path", (projects[0].path / "Cargo.toml").display(),
    "--locked", "--offline", "--no-default-features", "--features", "graviola",
    "--target", description.triple, "-e", "normal,build", "--prefix", "none", "--format", "{p}",
  ], projects[0].path, env_map)?
  let std_home = cargo_home / "std-home"
  std_home.mkdir()?
  var std_env = env_map
  std_env = common.environment_set(std_env, "CARGO_HOME", std_home.display())
  let std_source = rust_root / "tools/lib/rustlib/src/rust/library"
  let std_closure = rust_lib.rust_run([
    (tools / "cargo").display(), "tree", "--locked", "--offline", "-p", "std",
    "--features", "panic-unwind,backtrace,llvm-libunwind", "--target", description.triple,
    "-e", "normal,build", "--prefix", "none", "--format", "{p}",
  ], std_source, std_env)?
  cmake_lib.verify_license_closure(rust_closure, std_closure, root / "licenses")?
  let locked_sources = inputs_lib.load_sources(sources_lock)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  var build_inputs: List[Any] = []
  for item in locked_sources {
    if (item.target == "all" or item.target == description.triple) and ((item.role ?? "") == "source" or (item.role ?? "") == "build-source") {
      var entry: Map[Any] = {}
      entry = entry.set("name", item.name)
      entry = entry.set("version", item.version)
      entry = entry.set("sha256", item.sha256)
      build_inputs += [entry]
    }
  }
  for item in inputs_lib.bootstrap_inputs(lock, description.triple) {
    var entry: Map[Any] = {}
    entry = entry.set("name", item.name)
    entry = entry.set("version", item.version)
    entry = entry.set("sha256", item.sha256)
    build_inputs += [entry]
  }
  let wrapper = work_tmp / "build-kache"
  let engine = wrapper.parent() / "kache-engine"
  var wrapper_info: Map[Any] = {}
  wrapper_info = wrapper_info.set("client_sha256", common.digest_file(wrapper)?.sha256)
  wrapper_info = wrapper_info.set("engine_sha256", if common.is_file(engine) { common.digest_file(engine)?.sha256 } else { null })
  var source_meta: Map[Any] = {}
  source_meta = source_meta.set("version", source.version)
  source_meta = source_meta.set("sha256", source.sha256)
  source_meta = source_meta.set("commit", commit)
  source_meta = source_meta.set("patch_set", patch_identity)
  var target_meta: Map[Any] = {}
  target_meta = target_meta.set("triple", description.triple)
  target_meta = target_meta.set("cpu_baseline", description.cpu_baseline)
  var toolchain_meta: Map[Any] = {}
  toolchain_meta = toolchain_meta.set("version", toolchain_input.version)
  toolchain_meta = toolchain_meta.set("sha256", toolchain_input.sha256)
  toolchain_meta = toolchain_meta.set("compiler", compiler)
  var dependencies_meta: Map[Any] = {}
  dependencies_meta = dependencies_meta.set("native", (cmake_phase / "dependencies.md").read_text()?)
  dependencies_meta = dependencies_meta.set("rustls", rust_closure.split(separator: "\n"))
  dependencies_meta = dependencies_meta.set("rust_std", std_closure.split(separator: "\n"))
  dependencies_meta = dependencies_meta.set("build_inputs", build_inputs)
  var build_meta: Map[Any] = {}
  build_meta = build_meta.set("mode", "qualification")
  build_meta = build_meta.set("image", isolation.get("image_fingerprint") ?? null)
  build_meta = build_meta.set("network", "none")
  build_meta = build_meta.set("network_probe", "passed")
  build_meta = build_meta.set("rust_wrapper", wrapper_info)
  var metadata: Map[Any] = {}
  metadata = metadata.set("schema_version", 1)
  metadata = metadata.set("source", source_meta)
  metadata = metadata.set("toolchain", toolchain_meta)
  metadata = metadata.set("target", target_meta)
  metadata = metadata.set("flags", flags)
  metadata = metadata.set("dependencies", dependencies_meta)
  metadata = metadata.set("build", build_meta)
  metadata = metadata.set("elf_audit", "passed")
  let destination = work_dir / "artifacts" / description.triple / f"cmake-{source.version}-{description.triple}.tar.xz"
  package_lib.create(stage_phase, destination, metadata, epoch)?
  let _ = package_lib.inspect_package(destination)?
  let sha256 = common.sha256_file(destination)?
  var candidate: Map[Any] = {}
  candidate = candidate.set("archive", destination.name())
  candidate = candidate.set("sha256", sha256)
  candidate = candidate.set("size", fs.stat(destination, follow_symlinks: true)?.size)
  candidate = candidate.set("commit", commit)
  let temporary = destination.parent() / "candidate.json.tmp"
  common.write_json_sorted(temporary, candidate)?
  temporary.rename(to: destination.parent() / "candidate.json", overwrite: true)?
  print f"package: {destination} ({sha256})"
  Ok(destination)
}

proc run_package(description: targets_lib.Target, in_container: Bool) -> Result[Int, Error] {
  if description.is_macos {
    if in_container {
      fail "macOS targets package natively; --in-container does not apply"
    }
    let commit = source_commit()?
    let built = darwin_prepare_build(description)?
    let cmake_phase = match built.get("cmake_phase") ?? null {
      value is Path => value,
      else => { fail "invalid darwin build result" }
    }
    let stage_dir = darwin_stage(description, cmake_phase)?
    let phases = phases_lib.PhaseCache(root: darwin_lib.phases_root(root, description))
    let _ = darwin_lib.package_archive(description, root, stage_dir, cmake_phase, phases.root / "prepare", commit)?
    return Ok(0)
  }
  if in_container {
    if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
      fail "packaging requires a sealed container with only loopback networking"
    }
    if native_target == null or native_triple() != description.triple {
      fail f"{description.triple} does not match the running machine; no emulation is used"
    }
    let commit = env.get_or("CMAKE_BUILD_COMMIT", "")?
    if !rx"^[0-9a-f]{40}$".matches(commit) {
      fail "packaging requires a repository commit identity"
    }
    let _ = package_inside(description, commit)?
    return Ok(0)
  }
  let commit = source_commit()?
  let _ = run_test(description, "basic", false, false)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let image = sandbox_lib.image_tag(lock, description, dockerfile)?
  let mounts: List[sandbox_lib.Mount] = [{host: root, container: "/src"}]
  let env_vars: List[sandbox_lib.EnvVar] = [{name: "TMPDIR", value: "/src/.work/tmp"}, {name: "CMAKE_BUILD_COMMIT", value: commit}]
  let result = sandbox_lib.run_sealed(
    image, ["/opt/xsh/xsh", "/src/build.xsh", "package", "--target", description.triple, "--in-container"],
    description, mounts, env_vars, timeout_sec: 1800,
  )?
  io.write_stdout(result.stdout)?
  if result.returncode != 0 {
    fail f"packaging failed inside the sealed container ({result.returncode}):\n{result.stderr}"
  }
  Ok(0)
}

proc qualify_tree(tree: Path, context: Any) -> Result[Any, Error] {
  let ctx = match context { value is QualifyContext => value, else => { fail "invalid qualify context" } }
  let sizes = benchmark_lib.check_size(ctx.size_budgets, ctx.target.triple, tree, tree.parent() / "artifact.tar.xz")?
  print f"size budgets passed: {json.encode(sizes)?}"
  let _ = qualify_lib.projects_qualify(root, tree / "usr", ctx.image, ctx.target)?
  let _ = qualify_lib.upstream_qualify(root, tree / "usr", ctx.image, ctx.target)?
  let _ = qualify_lib.basic_qualify(root, tree / "usr", ctx.image, ctx.target)?
  let _ = qualify_lib.parity_qualify(root, tree / "usr", ctx.image, ctx.target)?
  let _ = qualify_lib.network_qualify(root, tree / "usr", ctx.image, ctx.target)?
  let report = (root / "docs/qualification.md").read_text()?
  let marker = f"## Latest upstream subset: {ctx.target.triple}"
  let marker_at = report.find(marker)
  var section = ""
  if marker_at != null {
    let rest = report.byte_slice((marker_at ?? 0) + marker.byte_len())
    let next_section = rest.find("\n## ")
    section = if next_section != null { rest.byte_slice(0, next_section ?? 0) } else { rest }
  }
  if section.trim() == "" {
    fail "upstream qualification report is missing"
  }
  var result: Map[Any] = {}
  result = result.set("basic", "passed")
  result = result.set("parity", "passed")
  result = result.set("network", "passed")
  result = result.set("projects", "passed")
  result = result.set("upstream", section.trim())
  result = result.set("sizes", sizes)
  Ok(result)
}

proc run_qualify(description: targets_lib.Target) -> Result[Int, Error] {
  if description.is_macos {
    let archive_file = darwin_lib.archive_path(root, description)?
    let record_path = archive_file.parent() / "candidate.json"
    if !common.exists(archive_file) and !common.exists(record_path) {
      let _ = run_package(description, false)?
    }
    let found = darwin_lib.candidate(root, description)?
    let record_commit = match found.record.get("commit") ?? null { text is Str => text, else => "" }
    if record_commit != source_commit()? {
      fail "candidate record does not match the repository commit"
    }
    let _ = darwin_lib.qualify(root, description)?
    return Ok(0)
  }
  let sources = inputs_lib.load_sources(sources_lock)?
  var version = ""
  for item in sources {
    if item.name == "cmake-source" { version = item.version }
  }
  let directory = work_dir / "artifacts" / description.triple
  let archive_file = directory / f"cmake-{version}-{description.triple}.tar.xz"
  let candidate_path = directory / "candidate.json"
  if !common.exists(archive_file) and !common.exists(candidate_path) {
    let _ = run_package(description, false)?
  }
  let candidate = match common.read_json(candidate_path) {
    Ok(value) => match value.require(Map[Any]) {
      Ok(fields) => fields,
      Err(_) => { fail "candidate record does not match the archive or repository commit" }
    },
    Err(failure) => { fail f"candidate record is missing or invalid: {failure.message}" }
  }
  let commit = source_commit()?
  let recorded_archive = match candidate.get("archive") ?? null { text is Str => text, else => "" }
  let recorded_commit = match candidate.get("commit") ?? null { text is Str => text, else => "" }
  let recorded_sha = match candidate.get("sha256") ?? null { text is Str => text, else => "" }
  let recorded_size = match candidate.get("size") ?? null { number is Int => number, else => -1 }
  if !common.is_file(archive_file) or recorded_archive != archive_file.name() or recorded_commit != commit
    or !rx"^[0-9a-f]{64}$".matches(recorded_sha) or recorded_size != fs.stat(archive_file, follow_symlinks: true)?.size {
    fail "candidate record does not match the archive or repository commit"
  }
  if common.sha256_file(archive_file)? != recorded_sha {
    fail "candidate archive has been modified"
  }
  let size_budgets = benchmark_lib.read_budgets(root / "release-budgets.json")?
  let _ = run_test(description, "upstream", false, true)?
  let lock = inputs_lib.load_bootstrap(bootstrap_lock)?
  let image = sandbox_lib.image_tag(lock, description, dockerfile)?
  let context = QualifyContext(target: description, image:, size_budgets:, version:)
  let action: phases_lib.QualifyAction = qualify_tree
  let generation = phases_lib.qualify_generation(work_dir / "generations" / description.triple, archive_file, recorded_sha, context, action)?
  print f"qualified generation: {generation}"
  Ok(0)
}

proc run_reproduce(description: targets_lib.Target) -> Result[Int, Error] {
  if description.is_macos {
    fail f"reproduce is not implemented for {description.triple}"
  }
  if native_target == null or native_triple() != description.triple {
    fail f"{description.triple} does not match the running machine; no emulation is used"
  }
  var version = ""
  for item in inputs_lib.load_sources(sources_lock)? {
    if item.name == "cmake-source" { version = item.version }
  }
  let differences = reproduce_lib.reproduce_run(root, description.triple, version, source_commit()?)
  if differences is Err(_) {
    let failure = match differences { Err(value) => value, Ok(_) => error.failure("") }
    fail failure.message
  }
  let list = match differences { Ok(value) => value, Err(_) => [] }
  if list.len() > 0 {
    for difference in list {
      print $difference
    }
    return Ok(1)
  }
  print "reproducibility: file trees and archive bytes are identical"
  Ok(0)
}

proc run_benchmark(description: targets_lib.Target) -> Result[Int, Error] {
  if description.is_macos {
    let _ = darwin_lib.benchmark(root, description)?
    return Ok(0)
  }
  if native_target == null or native_triple() != description.triple {
    fail f"{description.triple} does not match the running machine; no emulation is used"
  }
  let _ = benchmark_lib.benchmark_run(root, description)?
  print "benchmark report: docs/performance.md"
  Ok(0)
}

const COMMANDS = ["doctor", "fetch", "prepare", "configure", "build", "test", "package", "qualify", "reproduce", "benchmark"]

proc usage_text(command: Str) -> Str {
  if command == "" {
    "usage: build.xsh [-h] {doctor,fetch,prepare,configure,build,test,package,qualify,reproduce,benchmark} ..."
  } else if command == "doctor" or command == "qualify" or command == "reproduce" or command == "benchmark" {
    f"usage: build.xsh {command} [-h] [--target TARGET]"
  } else if command == "test" {
    "usage: build.xsh test [-h] [--target TARGET] --suite SUITE"
  } else {
    f"usage: build.xsh {command} [-h] [--target TARGET]"
  }
}

proc parser_error(command: Str, message: Str) {
  eprint (usage_text(command))
  if command == "" {
    eprint f"build.xsh: error: {message}"
  } else {
    eprint f"build.xsh {command}: error: {message}"
  }
  exit 2
}

proc print_usage() {
  print (usage_text(""))
  print "Build, check, package and qualify the pinned CMake distribution."
  print ""
  print "commands:"
  print "  doctor       check the host toolchain and locked inputs"
  print "  fetch        fetch the locked inputs and build the builder image"
  print "  prepare      prepare the native toolchain and sysroot"
  print "  configure    configure the bootstrap and target CMake"
  print "  build        build one target inside the sealed container"
  print "  test         run a qualification suite"
  print "  package      package a built target"
  print "  qualify      qualify a packaged archive"
  print "  reproduce    build twice and compare the archives"
  print "  benchmark    measure the qualified archive"
}

proc option_value(argv: List[Str], index: Int, name: Str, command: Str) -> Str {
  if index + 1 >= argv.len() {
    parser_error(command, f"argument {name}: expected one argument")
  }
  argv[index + 1]
}

proc build_main(argv: List[Str]) -> Result[Int, Error] {
  if argv.len() == 0 {
    parser_error("", "the following arguments are required: command")
  }
  let command = argv[0]
  if command == "-h" or command == "--help" {
    print_usage()
    exit 0
  }
  if !(command in COMMANDS) {
    parser_error("", f"invalid choice: {command}")
  }
  var target: Str? = null
  var suite: Str? = null
  var in_container = false
  var qualification_build = false
  var vendor_in_container = false
  var unknown: List[Str] = []
  var index = 1
  while index < argv.len() {
    let argument = argv[index]
    if argument == "-h" or argument == "--help" {
      print (usage_text(command))
      exit 0
    }
    if argument == "--target" or argument.starts_with("--target=") {
      if argument == "--target" {
        target = option_value(argv, index, "--target", command)
        index += 2
      } else {
        target = argument.byte_slice(9)
        index += 1
      }
    } else if command == "test" and (argument == "--suite" or argument.starts_with("--suite=")) {
      if argument == "--suite" {
        suite = option_value(argv, index, "--suite", command)
        index += 2
      } else {
        suite = argument.byte_slice(8)
        index += 1
      }
    } else if argument == "--in-container" and command in ["prepare", "configure", "build", "test", "package"] {
      in_container = true
      index += 1
    } else if argument == "--qualification-build" and command == "build" {
      qualification_build = true
      index += 1
    } else if argument == "--vendor-in-container" and command == "fetch" {
      vendor_in_container = true
      index += 1
    } else {
      unknown += [argument]
      index += 1
    }
  }
  if unknown.len() > 0 {
    let listed_unknown = unknown.join(separator: " ")
    parser_error(command, f"unrecognized arguments: {listed_unknown}")
  }
  if command == "test" and suite == null {
    parser_error(command, "the following arguments are required: --suite")
  }
  let chosen = if let raw = target {
    raw
  } else {
    default_target
  }
  let description = match targets_lib.target_for_triple(chosen) {
    Ok(value) => value,
    Err(failure) => { fail failure.message }
  }
  if command == "doctor" { return run_doctor(description) }
  if command == "fetch" { return run_fetch(description, vendor_in_container) }
  if command == "prepare" { return run_prepare(description, in_container) }
  if command == "configure" { return run_configure(description, in_container) }
  if command == "build" { return run_build(description, in_container, qualification_build) }
  if command == "test" { return run_test(description, suite ?? "", in_container, false) }
  if command == "package" { return run_package(description, in_container) }
  if command == "qualify" { return run_qualify(description) }
  if command == "reproduce" { return run_reproduce(description) }
  if command == "benchmark" { return run_benchmark(description) }
  fail f"unknown command: {command}"
}

match build_main(args) {
  Ok(code) => exit code,
  Err(failure) => {
    eprint f"error: {failure.message}"
    exit 2
  }
}
