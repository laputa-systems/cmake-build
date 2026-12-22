##! Install locked Rust components, vendor Rustls, and check the TLS closure.

use common
use hashing
use inputs_lib
use locks
use phases_lib
use sandbox_lib
use targets_lib
use toml
use toolchain_lib

## The pinned Graviola revision.
export const GRAVIOLA_REVISION = "51f45d4c689c82ee990b4e6eb479c447f645ad6c"

proc module_digest(name: Str) -> Result[Str, Error] {
  let root = common.root()?
  let digest = common.digest_file(root / "scripts" / name)?
  Ok(digest.sha256)
}

proc parent_n(location: Path, count: Int) -> Path {
  var current = location
  for _ in range(count) {
    current = current.parent()
  }
  current
}

proc copy_preserving(source: Path, destination: Path) -> Result[Unit, Error] {
  let info = match fs.stat(source, follow_symlinks: true) {
    Ok(value) => value
    Err(failure) => { fail f"cannot install kache wrapper: {failure.message}" }
  }
  let mode = info.mode.bit_and(0o777)
  match fs.copy_file(source, destination, overwrite: true, mode: mode) {
    Ok(_) => {}
    Err(failure) => { fail f"cannot install kache wrapper: {failure.message}" }
  }
  destination.chmod(mode)?
  Ok(())
}

## Copy the kache wrapper and its companion engine into the scratch directory.
export proc install_wrapper(source: Path, scratch: Path) -> Result[Path, Error] {
  scratch.mkdir(parents: true)?
  let wrapper = scratch / "build-kache"
  let engine = scratch / "kache-engine"
  copy_preserving(source, wrapper)?
  let resolved = match source.resolve() {
    Ok(value) => value
    Err(failure) => { fail f"cannot install kache wrapper: {failure.message}" }
  }
  let companion = resolved.parent() / "kache-engine"
  if common.is_file(companion) {
    copy_preserving(companion, engine)?
  } else {
    engine.remove(missing_ok: true)?
  }
  Ok(wrapper)
}

## The digest identity of the installed kache wrapper and engine.
export proc wrapper_identity(wrapper: Path) -> Result[Str, Error] {
  var parts: Map[Any] = {}
  parts = parts.set("client", common.digest_file(wrapper)?.sha256)
  let engine = wrapper.parent() / "kache-engine"
  if common.is_file(engine) {
    parts = parts.set("engine", common.digest_file(engine)?.sha256)
  }
  Ok(common.identity_text(common.canonical_json(parts)?))
}

## The inherited environment with Rust flag overrides removed.
export proc rust_environment() -> Result[Map[Bytes], Error] {
  var result: Map[Bytes] = {}
  for entry in env.entries()? {
    let name = entry.name.utf8()?
    if name in ["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "CARGO_BUILD_RUSTFLAGS"] {
      continue
    }
    if name.starts_with("CARGO_TARGET_") and (name.ends_with("_RUSTFLAGS") or name.ends_with("_LINKER")) {
      continue
    }
    result = result.set(name, entry.value)
  }
  Ok(result)
}

## Write the Cargo source replacement configuration for vendored crates.
export proc cargo_config(cargo_home: Path, vendored: Path) -> Result[Unit, Error] {
  let graviola_url = "https://github.com/laputa-systems/graviola"
  let directory_value = json.encode((vendored / "vendor").display())?
  let text = "[source.crates-io]\nreplace-with = \"vendored-sources\"\n"
    + f"[source.\"git+{graviola_url}?rev={GRAVIOLA_REVISION}\"]\n"
    + f"git = \"{graviola_url}\"\nrev = \"{GRAVIOLA_REVISION}\"\nreplace-with = \"vendored-sources\"\n"
    + "[source.vendored-sources]\ndirectory = " + directory_value + "\n"
  cargo_home.mkdir(parents: true)?
  (cargo_home / "config.toml").write(text)?
  Ok(())
}

## Run one external command with Rust's error and output contract.
export proc rust_run(command: List[Str], cwd: Path, env_map: Map[Bytes]) -> Result[Str, Error] {
  let result = match common.attempt(command, cwd:, env_map:, timeout_ms: 1800000) {
    Ok(value) => value
    Err(failure) => {
      if "timed out" in failure.message {
        fail f"{command[0]} exceeded its deadline"
      }
      fail f"{command[0]} could not complete: {failure.message}"
    }
  }
  if result.code != 0 {
    fail f"{command[0]} failed ({result.code}):\n{common.tail_text(result.stdout, 4000)}\n{common.tail_text(result.stderr, 4000)}"
  }
  Ok(result.stdout)
}

type InstallToolsContext = {cache: inputs_lib.Cache, components: List[locks.Input], scratch: Path}

proc install_tools_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is InstallToolsContext => value
    else => { fail "invalid install tools context" }
  }
  let temporary = common.mkdtemp("rust-install-", ctx.scratch)?
  defer temporary.remove(missing_ok: true)
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", ctx.scratch.display())
  for name in ["rustc", "cargo", "rust-std", "rust-src"] {
    var item: locks.Input? = null
    for component in ctx.components {
      if component.name == name {
        item = component
      }
    }
    if let found = item {
      let archive = inputs_lib.cache_require(ctx.cache, found)?
      let extracted = inputs_lib.safe_extract(archive, temporary / name)?
      let entries = fs.children(extracted)? |> collect()
      if entries.len() != 1 or !common.is_dir(entries[0].path) {
        fail f"{name}: expected one component directory"
      }
      let component_dir = entries[0].path
      let _ = rust_run([(component_dir / "install.sh").display(), f"--prefix={directory.display()}", "--disable-ldconfig"], component_dir, env_map)?
    }
  }
  Ok(())
}

## Install the locked Rust components as a phase.
export proc install_tools(
  cache: inputs_lib.Cache,
  components: List[locks.Input],
  root: Path,
  scratch: Path,
) -> Result[Path, Error] {
  var selected: List[locks.Input] = []
  var names: Set[Str] = set.empty()
  for item in components {
    if item.name in ["rustc", "cargo", "rust-std", "rust-src"] {
      selected += [item]
      names = names.add(item.name)
    }
  }
  if selected.len() != 4 or names.to_list().len() != 4 {
    fail "Rust component lock is incomplete or duplicated"
  }
  scratch.mkdir(parents: true)?
  let phases = phases_lib.PhaseCache(root: root / "phases")
  var inputs: Map[Str] = {}
  for item in selected {
    inputs = inputs.set(item.name, item.sha256)
  }
  inputs = inputs.set("implementation", module_digest("rust_lib.xsh")?)
  let context = InstallToolsContext(cache:, components: selected, scratch:)
  let action: phases_lib.PhaseAction = install_tools_action
  let result = phases_lib.phase_run(phases, "tools", inputs, context, action)?
  Ok(result.directory)
}

type VendorContext = {cache: inputs_lib.Cache, source: locks.Input, patch: Path, root: Path, scratch: Path, tools: Path}

proc vendor_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is VendorContext => value
    else => { fail "invalid vendor context" }
  }
  let archive = inputs_lib.cache_require(ctx.cache, ctx.source)?
  let extracted = inputs_lib.safe_extract(archive, directory / "source")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "rustls-ffi: expected one source directory"
  }
  let project = entries[0].path
  var env_map = rust_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", ctx.scratch.display())
  env_map = common.environment_set(env_map, "CARGO_HOME", (ctx.root / "cargo").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  env_map = common.environment_set(env_map, "RUSTC", (ctx.tools / "bin/rustc").display())
  let inherited_path = common.environment_text(env_map, "PATH")
  let tools_bin = (ctx.tools / "bin").display()
  env_map = common.environment_set(env_map, "PATH", f"{tools_bin}:{inherited_path}")
  let _ = rust_run(["patch", "--batch", "-p1", "-i", ctx.patch.display()], project, env_map)?
  let _ = rust_run([
    (ctx.tools / "bin/cargo").display(), "vendor", "--locked", "--sync",
    (ctx.tools / "lib/rustlib/src/rust/library/Cargo.toml").display(), (directory / "vendor").display(),
  ], project, env_map)?
  Ok(())
}

## Vendor the patched Rustls sources as a phase.
export proc vendor(
  cache: inputs_lib.Cache,
  components: List[locks.Input],
  source: locks.Input,
  patch: Path,
  root: Path,
  scratch: Path,
) -> Result[Path, Error] {
  let tools = install_tools(cache, components, root, scratch)?
  let phases = phases_lib.PhaseCache(root: root / "phases")
  let tool_record = match json.decode((tools / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail f"{tools}: missing or invalid phase record" }
  }
  let tool_digest = match tool_record.get("output_digest") ?? null {
    text is Str => text
    else => { fail f"{tools}: missing or invalid phase record" }
  }
  var vendor_inputs: Map[Str] = {}
  vendor_inputs = vendor_inputs.set("tools", tool_digest)
  vendor_inputs = vendor_inputs.set("source", source.sha256)
  vendor_inputs = vendor_inputs.set("patch", common.digest_file(patch)?.sha256)
  vendor_inputs = vendor_inputs.set("implementation", module_digest("rust_lib.xsh")?)
  let context = VendorContext(cache:, source:, patch:, root:, scratch:, tools:)
  let action: phases_lib.PhaseAction = vendor_action
  let result = phases_lib.phase_run(phases, "vendor", vendor_inputs, context, action)?
  let state = if result.reused { "reused" } else { "vendored" }
  print f"Rust sources {state} at {result.directory}"
  Ok(result.directory)
}

## The recorded output digest of a completed phase, verified against its tree.
export proc phase_digest(directory: Path) -> Result[Str, Error] {
  let text = match (directory / "phase.json").read_text() {
    Ok(value) => value
    Err(_) => { fail f"{directory}: missing or invalid phase record" }
  }
  let record = match json.decode(text) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail f"{directory}: missing or invalid phase record" }
  }
  let expected = match record.get("output_digest") ?? null {
    text_value is Str => text_value
    else => { fail f"{directory}: missing or invalid phase record" }
  }
  if common.exists(directory / "state.json") {
    fail f"{directory}: phase output does not match its record"
  }
  if common.tree_digest(directory, exclude: ["phase.json", "state.json"])? != expected {
    fail f"{directory}: phase output does not match its record"
  }
  Ok(expected)
}

type StaticContext = {
  tools: Path, vendored: Path, target: targets_lib.Target, tc: Path, sysroot: Path,
  kache: Path, scratch: Path,
}

proc static_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is StaticContext => value
    else => { fail "invalid static library context" }
  }
  let projects = fs.children(ctx.vendored / "source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let project = directory / "source"
  let _ = fs.copy_tree(projects[0].path, project, follow_symlinks: true)?
  let cargo_home = directory / "cargo"
  cargo_home.mkdir()?
  cargo_config(cargo_home, ctx.vendored)?
  let host_libs = directory / "host-libs"
  host_libs.mkdir()?
  let host_runtime = p"/usr/lib/libgcc_s.so.1"
  if !common.is_file(host_runtime) {
    fail f"missing host procedural-macro runtime {host_runtime}"
  }
  fs.symlink(host_runtime, host_libs / "libgcc_s.so")?
  var env_map = rust_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", ctx.scratch.display())
  env_map = common.environment_set(env_map, "CARGO_HOME", cargo_home.display())
  env_map = common.environment_set(env_map, "CARGO_TARGET_DIR", (directory / "target").display())
  env_map = common.environment_set(env_map, "XDG_CACHE_HOME", (ctx.scratch / "kache-cache").display())
  env_map = common.environment_set(env_map, "XDG_CONFIG_HOME", (ctx.scratch / "kache-config").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", ctx.kache.display())
  env_map = common.environment_set(env_map, "RUSTC", (ctx.tools / "bin/rustc").display())
  env_map = common.environment_set(env_map, "LIBRARY_PATH", host_libs.display())
  let inherited_path = common.environment_text(env_map, "PATH")
  let tools_bin = (ctx.tools / "bin").display()
  let tc_bin = (ctx.tc / "bin").display()
  env_map = common.environment_set(env_map, "PATH", f"{tools_bin}:{tc_bin}:{inherited_path}")
  let normalized = ctx.target.triple.upper().replace("-", with: "_")
  let linker_name = f"CARGO_TARGET_{normalized}_LINKER"
  env_map = common.environment_set(env_map, linker_name, (ctx.tc / "bin/clang").display())
  let cpu_flags = ctx.target.cpu_rustflags.join(separator: " ")
  let tc_lib = (ctx.tc / "lib").display()
  let rustflags = f"--remap-path-prefix=/proc/self/cwd=/workspace {cpu_flags} -C link-arg=--sysroot={ctx.sysroot.display()} -C link-arg=-fuse-ld=lld -L native={tc_lib}"
  env_map = common.environment_set(env_map, "RUSTFLAGS", rustflags)
  let _ = rust_run([
    (ctx.tools / "bin/cargo").display(), "build", "--release", "--offline", "--frozen",
    "--target", ctx.target.triple, "-Zbuild-std=std,panic_unwind",
    "-Zbuild-std-features=panic-unwind,backtrace,llvm-libunwind",
    "--no-default-features", "--features", "graviola",
  ], project, env_map)?
  let archive = directory / "target" / ctx.target.triple / "release/librustls_ffi.a"
  if !common.is_file(archive) {
    fail "Rustls static archive was not produced"
  }
  let symbols = rust_run([(ctx.tc / "bin/llvm-nm").display(), "-g", archive.display()], directory, env_map)?
  for line in symbols.split(separator: "\n") {
    let fields = line.fields()
    if fields.len() > 0 {
      let last = fields[fields.len() - 1]
      if last.starts_with("SSL_") or last.starts_with("OPENSSL_") {
        fail "Rustls static archive contains OpenSSL symbols"
      }
    }
  }
  Ok(())
}

## Build the Rustls static library inside a sealed container.
export proc build_static(
  root: Path,
  prepared: Path,
  target: targets_lib.Target,
  kache: Path,
  scratch: Path,
) -> Result[Path, Error] {
  if !sandbox_lib.in_container() or !sandbox_lib.only_loopback() {
    fail "Rustls build requires a sealed container with only loopback networking"
  }
  let tools = root / "phases/tools"
  let vendored = root / "phases/vendor"
  let tc = prepared / "toolchain"
  let sysroot = prepared / "sysroot"
  var env_map = common.current_environment()?
  let inherited_path = common.environment_text(env_map, "PATH")
  let tc_bin = (tc / "bin").display()
  env_map = common.environment_set(env_map, "PATH", f"{tc_bin}:{inherited_path}")
  let _ = toolchain_lib.verify(tc, target, environ: env_map)?
  var inputs: Map[Str] = {}
  inputs = inputs.set("tools", phase_digest(tools)?)
  inputs = inputs.set("vendor", phase_digest(vendored)?)
  inputs = inputs.set("prepare", phase_digest(prepared)?)
  inputs = inputs.set("image", sandbox_lib.locked_image_fingerprint(common.root()?, target)?)
  inputs = inputs.set("kache", wrapper_identity(kache)?)
  inputs = inputs.set("implementation", module_digest("rust_lib.xsh")?)
  let phases = phases_lib.PhaseCache(root: root / "phases")
  let context = StaticContext(tools:, vendored:, target:, tc:, sysroot:, kache:, scratch:)
  let action: phases_lib.PhaseAction = static_action
  let result = phases_lib.phase_run(phases, "staticlib", inputs, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"Rustls static library {state} at {result.directory}"
  Ok(result.directory / "target" / target.triple / "release/librustls_ffi.a")
}

## Check a cargo tree for the required, forbidden and pinned TLS packages.
export proc check_tree(tree: Str) -> Result[Unit, Error] {
  var packages: Set[Str] = set.empty()
  var lines: List[Str] = []
  for line in tree.split(separator: "\n") {
    if line.trim() == "" {
      continue
    }
    lines += [line.trim()]
    let fields = line.fields()
    if fields.len() > 0 {
      packages = packages.add(fields[0])
    }
  }
  let required = ["rustls-ffi", "rustls-graviola", "graviola"]
  let forbidden = ["ring", "aws-lc-rs", "aws-lc-sys", "openssl", "openssl-sys", "native-tls"]
  var missing: List[Str] = []
  for name in required {
    if !(name in packages) {
      missing += [name]
    }
  }
  var present: List[Str] = []
  for name in forbidden {
    if name in packages {
      present += [name]
    }
  }
  let expected_source = f"https://github.com/laputa-systems/graviola?rev={GRAVIOLA_REVISION}#{GRAVIOLA_REVISION[0..8]}"
  var unpinned: List[Str] = []
  for pair in [{package: "rustls-graviola", version: "0.4.0"}, {package: "graviola", version: "0.4.5"}] {
    let expected = f"{pair.package} v{pair.version} ({expected_source})"
    var rows: List[Str] = []
    for line in lines {
      let head = line.split(separator: " ", maxsplit: 1)[0]
      if head == pair.package {
        rows += [line]
      }
    }
    var bad = rows.len() == 0
    for row in rows {
      if row != expected and row != expected + " (*)" {
        bad = true
      }
    }
    if bad {
      unpinned += [pair.package]
    }
  }
  if missing.len() > 0 or present.len() > 0 or unpinned.len() > 0 {
    fail f"TLS dependency closure: missing {common.listed(missing |> sort |> collect())}, forbidden {common.listed(present |> sort |> collect())}, unpinned {common.listed(unpinned |> sort |> collect())}"
  }
  Ok(())
}

## Check the dependency closure of a Rustls Cargo manifest.
export proc check_dependencies(
  cargo: Path,
  manifest: Path,
  target: Str,
  env_map: Map[Bytes],
  launcher: List[Str] = [],
) -> Result[Unit, Error] {
  let cargo_resolved = match cargo.resolve() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let manifest_resolved = match manifest.resolve() {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  var command: List[Str] = launcher
  command += [
    cargo_resolved.display(), "tree", "--manifest-path", manifest_resolved.display(), "--locked",
    "--offline", "--no-default-features", "--features", "graviola", "--target", target,
    "-e", "normal", "--prefix", "none", "--format", "{p}",
  ]
  let output = rust_run(command, manifest_resolved.parent(), env_map)?
  check_tree(output)
}

## Check a vendored Rustls source tree with the installed tools.
export proc check_vendored(vendored: Path, tools: Path, target: Str, scratch: Path) -> Result[Unit, Error] {
  let projects = fs.children(vendored / "source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let temporary = common.mkdtemp("cargo-check-", scratch)?
  defer temporary.remove(missing_ok: true)
  cargo_config(temporary, vendored)?
  var env_map = rust_environment()?
  env_map = common.environment_set(env_map, "CARGO_HOME", temporary.display())
  env_map = common.environment_set(env_map, "TMPDIR", scratch.display())
  env_map = common.environment_set(env_map, "RUSTC", (tools / "rustc").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  let inherited_path = common.environment_text(env_map, "PATH")
  env_map = common.environment_set(env_map, "PATH", f"{tools.display()}:{inherited_path}")
  check_dependencies(tools / "cargo", projects[0].path / "Cargo.toml", target, env_map)
}

## Check the host-vendored Rustls closure across targets with locked host runtimes.
export proc check_host_vendored(
  root: Path,
  native: targets_lib.Target,
  components: List[locks.Input],
  source: locks.Input,
  patch: Path,
  cache: inputs_lib.Cache,
  targets_list: List[Str],
  scratch: Path,
) -> Result[Unit, Error] {
  let tools = root / "phases/tools"
  let vendored = root / "phases/vendor"
  var names: Map[locks.Input] = {}
  for item in components {
    names = names.set(item.name, item)
  }
  let runtimes = ["libgcc", "libstdc++", "fleet-alpine-runtime"]
  var required = ["rustc", "cargo", "rust-std", "rust-src", "musl"]
  required += runtimes
  for name in required {
    if !(name in names) {
      fail "bootstrap lock lacks or duplicates a Rust or host runtime component"
    }
    var count = 0
    for item in components {
      if item.name == name {
        count += 1
      }
    }
    if count != 1 {
      fail "bootstrap lock lacks or duplicates a Rust or host runtime component"
    }
  }
  let source_item = source
  let _ = inputs_lib.cache_require(cache, source_item)?
  for name in ["rustc", "cargo", "rust-std", "rust-src"] {
    let _ = inputs_lib.cache_require(cache, names.get(name)?)?
  }
  let implementation = module_digest("rust_lib.xsh")?
  var tool_inputs: Map[Str] = {}
  for name in ["rustc", "cargo", "rust-std", "rust-src"] {
    tool_inputs = tool_inputs.set(name, names.get(name)?.sha256)
  }
  tool_inputs = tool_inputs.set("implementation", implementation)
  let tool_digest = phase_digest(tools)?
  let _ = phase_digest(vendored)?
  let phase_cache = phases_lib.PhaseCache(root: root / "phases")
  var vendor_inputs: Map[Str] = {}
  vendor_inputs = vendor_inputs.set("tools", tool_digest)
  vendor_inputs = vendor_inputs.set("source", source.sha256)
  vendor_inputs = vendor_inputs.set("patch", common.digest_file(patch)?.sha256)
  vendor_inputs = vendor_inputs.set("implementation", implementation)
  for pair in [{directory: tools, inputs: tool_inputs}, {directory: vendored, inputs: vendor_inputs}] {
    let record = match json.decode((pair.directory / "phase.json").read_text()?) {
      Ok(value) => value.require(Map[Any])?
      Err(_) => { fail f"{pair.directory}: inputs changed; run fetch" }
    }
    let recorded_inputs = match record.get("inputs") ?? null {
      fields is Map[Any] => fields
      else => { fail f"{pair.directory}: inputs changed; run fetch" }
    }
    var expected: Map[Any] = {}
    for entry in pair.inputs {
      expected = expected.set(entry.key, entry.value)
    }
    let recorded_fingerprint = match record.get("fingerprint") ?? null {
      text is Str => text
      else => ""
    }
    let fingerprint = phases_lib.phase_fingerprint(phase_cache, pair.directory.name(), pair.inputs)?
    if (json.encode(recorded_inputs) ?? "") != (json.encode(expected) ?? "") or recorded_fingerprint != fingerprint {
      fail f"{pair.directory}: inputs changed; run fetch"
    }
  }
  let projects = fs.children(vendored / "source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let temporary = common.mkdtemp("cargo-host-check-", scratch)?
  defer temporary.remove(missing_ok: true)
  let musl_extracted = inputs_lib.safe_extract(inputs_lib.cache_require(cache, names.get("musl")?)?, temporary / "musl")?
  let loader = musl_extracted / native.musl_loader[1..native.musl_loader.byte_len()]
  if !common.is_file(loader) {
    fail "locked musl package does not contain its loader"
  }
  var library_paths: List[Str] = []
  for name in runtimes {
    let extracted = inputs_lib.safe_extract(
      inputs_lib.cache_require(cache, names.get(name)?)?, temporary / name, subtree: Path("usr/lib"),
    )?
    library_paths += [(extracted / "usr/lib").display()]
  }
  library_paths += [(tools / "lib").display()]
  let launcher = [loader.display(), "--library-path", library_paths.join(separator: ":")]
  let rustc = temporary / "rustc"
  var launcher_command = launcher
  launcher_command += [(tools / "bin/rustc").display()]
  rustc.write("#!/bin/sh\nexec " + common.shell_join(launcher_command) + " \"$@\"\n")?
  rustc.chmod(0o755)?
  let cargo_home = temporary / "cargo"
  cargo_home.mkdir()?
  cargo_config(cargo_home, vendored)?
  var env_map = rust_environment()?
  env_map = common.environment_remove(env_map, "LD_LIBRARY_PATH")
  env_map = common.environment_remove(env_map, "LD_PRELOAD")
  env_map = common.environment_set(env_map, "CARGO_HOME", cargo_home.display())
  env_map = common.environment_set(env_map, "TMPDIR", scratch.display())
  env_map = common.environment_set(env_map, "RUSTC", rustc.display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  for target in targets_list {
    check_dependencies(tools / "bin/cargo", projects[0].path / "Cargo.toml", target, env_map, launcher)
  }
}

proc toml_package_version(path: Path) -> Result[Str, Error] {
  let text = match path.read_text() {
    Ok(value) => value
    Err(failure) => { fail f"{path}: {failure.message}" }
  }
  let document = match toml.decode(text) {
    Ok(value) => value
    Err(failure) => { fail f"{path}: {failure.message}" }
  }
  let fields = document.require(Map[Any])?
  let package = fields.get("package")?.require(Map[Any])?
  Ok(package.get("version")?.require(Str)?)
}

type TlsBootstrapContext = {cache: inputs_lib.Cache, source: locks.Input, sysroot: Path, env_map: Map[Bytes], jobs: Int}
type TlsClientContext = {
  tc: Path, sysroot: Path, target: targets_lib.Target, archive: Path, client: Path,
  bootstrap: Path, env_map: Map[Bytes], jobs: Int,
}

proc tls_bootstrap_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is TlsBootstrapContext => value
    else => { fail "invalid TLS bootstrap context" }
  }
  let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(ctx.cache, ctx.source)?, directory / "source")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "CMake archive has an invalid layout"
  }
  let build = directory / "bootstrap"
  build.mkdir()?
  let _ = rust_run([
    (entries[0].path / "bootstrap").display(), f"--parallel={ctx.jobs}", "--no-system-libs", "--",
    "-DCMAKE_USE_OPENSSL=OFF", f"-DCMAKE_SYSROOT={ctx.sysroot.display()}",
  ], build, ctx.env_map)?
  Ok(())
}

proc tls_client_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is TlsClientContext => value
    else => { fail "invalid TLS client context" }
  }
  let entries = fs.children(ctx.bootstrap / "source")? |> collect()
  let source_root = entries[0].path
  let mini = ctx.bootstrap / "bootstrap/Bootstrap.cmk/cmake"
  let build = directory / "build"
  var flags = toolchain_lib.flags(ctx.target, ctx.sysroot)
  var includes_list: List[Str] = []
  includes_list += flags
  let src_utilities = (source_root / "Utilities").display()
  let boot_utilities = (ctx.bootstrap / "bootstrap/Utilities").display()
  includes_list += [f"-I{src_utilities}", f"-I{boot_utilities}"]
  let includes = common.shell_join(includes_list)
  let staticlib = parent_n(ctx.archive, 4)
  let rustls_version = toml_package_version(staticlib / "source/Cargo.toml")?
  let tc_clang = (ctx.tc / "bin/clang").display()
  let rustls_include = (staticlib / "source/src").display()
  let _ = rust_run([
    mini.display(), "-S", (source_root / "Utilities/cmcurl").display(), "-B", build.display(),
    "-DCMAKE_BUILD_TYPE=Debug", f"-DCMAKE_C_COMPILER={tc_clang}",
    f"-DCMAKE_SYSROOT={ctx.sysroot.display()}", "-DCMAKE_USE_OPENSSL=OFF", "-DCURL_USE_RUSTLS=ON",
    "-DCURL_USE_LIBPSL=OFF", "-DBUILD_SHARED_LIBS=OFF", "-DCURL_CA_BUNDLE=none", "-DCURL_CA_PATH=none",
    f"-DRUSTLS_VERSION={rustls_version}", f"-DRUSTLS_INCLUDE_DIR={rustls_include}",
    f"-DRUSTLS_LIBRARY={ctx.archive.display()}", f"-DCMAKE_C_FLAGS={includes}",
  ], directory, ctx.env_map)?
  let _ = rust_run(["make", f"-j{ctx.jobs}", "cmcurl"], build, ctx.env_map)?
  var link_command: List[Str] = [(ctx.tc / "bin/clang").display()]
  link_command += flags
  let curl_include = (source_root / "Utilities/cmcurl/include").display()
  let tc_lib = (ctx.tc / "lib").display()
  link_command += [
    "-static-pie", f"-I{curl_include}", ctx.client.display(),
    (build / "lib/libcmcurl.a").display(), ctx.archive.display(), f"-L{tc_lib}",
    "-lunwind", "-lm", "-ldl", "-lpthread", "-o", (directory / "client").display(),
  ]
  let _ = rust_run(link_command, directory, ctx.env_map)?
  Ok(())
}

## Build the TLS client library and executable as viewable phases.
export proc build_client(
  cache: inputs_lib.Cache,
  source: locks.Input,
  prepared: Path,
  archive: Path,
  target: targets_lib.Target,
  root: Path,
  scratch: Path,
  client: Path,
) -> Result[Path, Error] {
  let tc = prepared / "toolchain"
  let sysroot = prepared / "sysroot"
  var env_map = common.current_environment()?
  let inherited_path = common.environment_text(env_map, "PATH")
  let tc_bin = (tc / "bin").display()
  env_map = common.environment_set(env_map, "PATH", f"{tc_bin}:{inherited_path}")
  let _ = toolchain_lib.verify(tc, target, environ: env_map)?
  let phases = phases_lib.PhaseCache(root: root / "phases")
  var inputs: Map[Str] = {}
  inputs = inputs.set("prepare", phase_digest(prepared)?)
  inputs = inputs.set("source", source.sha256)
  inputs = inputs.set("image", sandbox_lib.locked_image_fingerprint(common.root()?, target)?)
  inputs = inputs.set("toolchain", module_digest("toolchain_lib.xsh")?)
  inputs = inputs.set("implementation", module_digest("rust_lib.xsh")?)
  var base_env = env_map
  for entry in toolchain_lib.environment(tc, target) {
    base_env = common.environment_set(base_env, entry.key, entry.value)
  }
  base_env = common.environment_set(base_env, "TMPDIR", scratch.display())
  base_env = common.environment_set(base_env, "CFLAGS", common.shell_join(toolchain_lib.flags(target, sysroot)))
  base_env = common.environment_set(base_env, "CXXFLAGS", common.shell_join(toolchain_lib.cxx_flags(target, sysroot)))
  base_env = common.environment_set(base_env, "LDFLAGS", common.shell_join(toolchain_lib.flags(target, sysroot)))
  let jobs = if cpu.count() > 0 { cpu.count() } else { 1 }
  let bootstrap_context = TlsBootstrapContext(cache:, source:, sysroot:, env_map: base_env, jobs:)
  let bootstrap_action: phases_lib.PhaseAction = tls_bootstrap_action
  let boot = phases_lib.phase_run(phases, "tls-bootstrap", inputs, bootstrap_context, bootstrap_action)?
  let boot_digest = phase_digest(boot.directory)?
  var curl_inputs: Map[Str] = {}
  curl_inputs = curl_inputs.set("bootstrap", boot_digest)
  curl_inputs = curl_inputs.set("rustls", phase_digest(parent_n(archive, 4))?)
  curl_inputs = curl_inputs.set("image", inputs.get("image") ?? "")
  curl_inputs = curl_inputs.set("client", common.digest_file(client)?.sha256)
  curl_inputs = curl_inputs.set("implementation", inputs.get("implementation") ?? "")
  let curl_context = TlsClientContext(
    tc:, sysroot:, target:, archive:, client:, bootstrap: boot.directory, env_map: base_env, jobs:,
  )
  let curl_action: phases_lib.PhaseAction = tls_client_action
  let result = phases_lib.phase_run(phases, "tls-client", curl_inputs, curl_context, curl_action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"TLS client {state} at {result.directory}"
  Ok(result.directory / "client")
}
