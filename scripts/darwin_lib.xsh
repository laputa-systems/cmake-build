##! Native macOS build for aarch64-apple-darwin.

use archive
use audit_lib
use benchmark_lib
use cmake_lib
use common
use hashing
use inputs_lib
use locks
use package_lib
use phases_lib
use regex
use rust_lib
use targets_lib
use time
use toolchain_lib

## The locked macOS LLVM archive root directory.
export const LLVM_ARCHIVE_ROOT = "LLVM-23.1.4-macOS-ARM64"
## The locked Apple Silicon clang version line.
export const LLVM_CLANG_VERSION = "clang version 23.1.4 (https://github.com/llvm/llvm-project 7a941dfb2877a0b8cf30323fefa85ad019e0b0f5)"
## The bootstrap CMake version on macOS.
export const BOOTSTRAP_CMAKE_VERSION = "4.4.5"

type VendorPair = {tools: Path, vendored: Path}
type RustClosure = {rustls: Str, std: Str}
type CandidateResult = {archive: Path, record: Map[Any]}

proc require_host(target: targets_lib.Target) -> Result[Unit, Error] {
  if target.executable_format != "mach-o" {
    fail f"{target.triple} is not a macOS target"
  }
  let host = system.uname()?
  if host.sysname != "Darwin" or host.machine != "arm64" {
    fail f"{target.triple} builds natively on macOS arm64 only; this host is {host.sysname} {host.machine}"
  }
  Ok(())
}

proc sdk() -> Result[Map[Any], Error] {
  let path_text = match rust_lib.rust_run(["xcrun", "--show-sdk-path"], fs.cwd()?, common.current_environment()?) {
    Ok(value) => value.trim()
    Err(failure) => { fail failure.message }
  }
  let version = match rust_lib.rust_run(["xcrun", "--show-sdk-version"], fs.cwd()?, common.current_environment()?) {
    Ok(value) => value.trim()
    Err(failure) => { fail failure.message }
  }
  if !common.is_dir(Path(path_text)) or !path_text.ends_with(".sdk") {
    fail f"xcrun reported an invalid SDK path: {path_text}"
  }
  var result: Map[Any] = {}
  result = result.set("path", path_text)
  result = result.set("version", version)
  Ok(result)
}

proc selected_llvm(relative: Str) -> Bool {
  let parts = [part for part in relative.split(separator: "/") if part != "" and part != "."]
  if parts.len() == 0 {
    return false
  }
  let names = ["clang-23", "clang", "clang++", "llvm-ar", "llvm-ranlib", "llvm-nm", "llvm-objcopy", "llvm-strip", "llvm-readobj"]
  if parts.len() == 2 and parts[0] == "bin" and parts[1] in names {
    return true
  }
  if relative == "lib/libLTO.dylib" {
    return true
  }
  parts[0] == "lib" and parts.len() > 1 and parts[1] == "clang"
}

proc install_llvm(archive_path: Path, destination: Path) -> Result[Path, Error] {
  if common.exists(destination) {
    fail f"{destination}: already exists"
  }
  let staging = destination.parent() / f".{destination.name()}.extract"
  staging.remove(missing_ok: true)?
  defer staging.remove(missing_ok: true)
  let entries = match archive.list(archive_path, .Tar, compression: .Xz) {
    Ok(listing) => listing |> collect()
    Err(failure) => { fail f"{archive_path}: {failure.message}" }
  }
  var members: List[Path] = []
  for entry in entries {
    let text = entry.path.display()
    let parts = text.split(separator: "/")
    if text.starts_with("/") or ".." in parts {
      fail f"unsafe LLVM archive member: {text}"
    }
    if parts.len() == 0 or parts[0] != LLVM_ARCHIVE_ROOT {
      continue
    }
    let relative = parts[1..parts.len()].join(separator: "/")
    match entry.kind {
      archive.EntryKind.Symlink => {
        let link_path = entry.link_name ?? Path("")
        let link = link_path.display()
        if link.starts_with("/") or ".." in link.split(separator: "/") {
          fail f"unsafe LLVM symlink: {text} -> {link}"
        }
      }
      archive.EntryKind.Directory => {}
      archive.EntryKind.File => {}
      else => { fail f"unsupported LLVM archive member: {text}" }
    }
    if relative == "" or !selected_llvm(relative) {
      continue
    }
    members += [entry.path]
  }
  staging.mkdir(parents: true)?
  match archive.extract(archive_path, staging, .Tar, compression: .Xz, members:, strip_components: 1,
                        collision: .Replace, links: .Contained, special: .Refuse, modes: .Plain) {
    Ok(_) => {}
    Err(failure) => { fail f"{archive_path}: {failure.message}" }
  }
  if !common.is_file(staging / "bin/clang-23") {
    fail f"{archive_path}: unexpected LLVM layout"
  }
  staging.rename(to: destination)?
  Ok(destination)
}

## Verify the installed macOS LLVM toolchain and SDK probe.
export proc verify_toolchain(toolchain: Path, target: targets_lib.Target, scratch: Path) -> Result[Map[Any], Error] {
  let binaries = toolchain / "bin"
  if !common.is_dir(binaries) {
    fail f"{toolchain}: missing bin directory"
  }
  let names = ["clang", "clang++", "llvm-ar", "llvm-ranlib", "llvm-nm", "llvm-objcopy", "llvm-strip", "llvm-readobj"]
  let env_map = common.current_environment()?
  for name in names {
    let path = binaries / name
    if !common.exists(path) {
      fail f"{path}: missing"
    }
    let resolved = match path.resolve() {
      Ok(value) => value
      Err(failure) => { fail failure.message }
    }
    let base = match toolchain.resolve() {
      Ok(value) => value
      Err(failure) => { fail failure.message }
    }
    let base_text = base.display()
    let inside_tree = resolved == base or resolved.display().starts_with(base_text + "/")
    if !inside_tree {
      fail f"{path}: resolves outside {toolchain} ({resolved})"
    }
    if !common.is_executable(path) {
      fail f"{path}: not executable"
    }
  }
  for name in ["clang", "clang++"] {
    let output = rust_lib.rust_run([(binaries / name).display(), "--version"], toolchain, env_map)?
    let lines = output.split(separator: "\n")
    let first = if lines.len() > 0 { lines[0] } else { "missing" }
    if first != LLVM_CLANG_VERSION {
      fail f"{name} version {first} != {LLVM_CLANG_VERSION}"
    }
  }
  let sdk_root = sdk()?
  let sdk_path = match sdk_root.get("path") ?? null {
    text is Str => text
    else => ""
  }
  let sdk_version = match sdk_root.get("version") ?? null {
    text is Str => text
    else => ""
  }
  scratch.mkdir(parents: true)?
  let probe = common.mkdtemp("tc-probe-", scratch)?
  defer probe.remove(missing_ok: true)
  let source = probe / "probe.cpp"
  source.write("#include <filesystem>\n#include <cstdio>\nint main() { std::printf(\"%s\\n\", std::filesystem::current_path().c_str()); return 0; }\n")?
  let executable = probe / "probe"
  let _ = rust_lib.rust_run([
    (binaries / "clang++").display(), "-isysroot", sdk_path, "-std=c++17", "-O2",
    source.display(), "-o", executable.display(),
  ], probe, env_map)?
  let output = rust_lib.rust_run([executable.display()], probe, env_map)?.trim()
  if output != probe.display() {
    fail f"toolchain probe printed {output}"
  }
  var tools_map: Map[Any] = {}
  for name in names {
    let resolved = match (binaries / name).resolve() {
      Ok(value) => value
      Err(_) => binaries / name
    }
    tools_map = tools_map.set(name, resolved.display())
  }
  var report: Map[Any] = {}
  report = report.set("release", LLVM_ARCHIVE_ROOT)
  report = report.set("clang", LLVM_CLANG_VERSION)
  report = report.set("target", target.triple)
  report = report.set("sdk_path", sdk_path)
  report = report.set("sdk_version", sdk_version)
  report = report.set("tools", tools_map)
  Ok(report)
}

## The compiler environment for the macOS LLVM toolchain.
export pure environment(toolchain: Path) -> Map[Str] {
  let binaries = toolchain / "bin"
  var result: Map[Str] = {}
  result = result.set("CC", (binaries / "clang").display())
  result = result.set("CXX", (binaries / "clang++").display())
  result = result.set("AR", (binaries / "llvm-ar").display())
  result = result.set("RANLIB", (binaries / "llvm-ranlib").display())
  result = result.set("NM", (binaries / "llvm-nm").display())
  result = result.set("STRIP", (binaries / "llvm-strip").display())
  result = result.set("OBJCOPY", (binaries / "llvm-objcopy").display())
  result
}

proc toolchain_file(toolchain: Path, sdk_root: Map[Any], target: targets_lib.Target) -> Result[Str, Error] {
  let binaries = toolchain / "bin"
  let sdk_path = match sdk_root.get("path") ?? null {
    text is Str => text
    else => ""
  }
  var compile_flags_list = target.cpu_cflags
  compile_flags_list += ["-fstack-protector-strong"]
  let compile_flags = common.shell_join(compile_flags_list)
  let clang_path = (binaries / "clang").display()
  let clangxx_path = (binaries / "clang++").display()
  let ar_path = (binaries / "llvm-ar").display()
  let ranlib_path = (binaries / "llvm-ranlib").display()
  let nm_path = (binaries / "llvm-nm").display()
  let strip_path = (binaries / "llvm-strip").display()
  Ok(
    concatenate([
      f"set(CMAKE_C_COMPILER \"{clang_path}\")",
      f"set(CMAKE_CXX_COMPILER \"{clangxx_path}\")",
      f"set(CMAKE_AR \"{ar_path}\")",
      f"set(CMAKE_RANLIB \"{ranlib_path}\")",
      f"set(CMAKE_NM \"{nm_path}\")",
      f"set(CMAKE_STRIP \"{strip_path}\")",
      f"set(CMAKE_OSX_SYSROOT \"{sdk_path}\")",
      f"set(CMAKE_OSX_DEPLOYMENT_TARGET \"{target.deployment_target}\")",
      f"set(CMAKE_C_FLAGS_INIT \"{compile_flags}\")",
      f"set(CMAKE_CXX_FLAGS_INIT \"{compile_flags} -stdlib=libc++\")",
    ])
  )
}

proc concatenate(lines: List[Str]) -> Str {
  var text = ""
  for line in lines {
    text += line + "\n"
  }
  text
}

proc controller_digest(root: Path) -> Result[Str, Error] {
  var material: Map[Any] = {}
  material = material.set("build.xsh", common.digest_file(root / "build.xsh")?.sha256)
  material = material.set("scripts", common.tree_digest(root / "scripts")?)
  material = material.set("runtime", common.digest_file(root / "bootstrap/buildlib-tasks.lock")?.sha256)
  material = material.set("macho", common.digest_file(root / "scripts/audit_lib.xsh")?.sha256)
  Ok(common.identity_text(common.canonical_json(material)?))
}

## The macOS phase cache root for a target.
export proc phases_root(root: Path, target: targets_lib.Target) -> Path {
  root / ".work/build" / target.triple / "phases"
}

type PrepareContext = {cache: inputs_lib.Cache, sources: List[locks.Input], root: Path, work: Path, target: targets_lib.Target, minimum: Str}

proc prepare_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is PrepareContext => value
    else => { fail "invalid prepare context" }
  }
  var toolchain_item: locks.Input? = null
  var bootstrap_item: locks.Input? = null
  for item in ctx.sources {
    if item.target != "all" and item.target != ctx.target.triple { continue }
    if item.name == f"llvm-toolchain-{ctx.target.machine}" { toolchain_item = item }
    if item.name == "cmake-bootstrap-darwin" { bootstrap_item = item }
  }
  let toolchain_source = if let found = toolchain_item { found } else { fail f"{ctx.target.triple}: source lock lacks the LLVM toolchain or bootstrap CMake" }
  let bootstrap_source = if let found = bootstrap_item { found } else { fail f"{ctx.target.triple}: source lock lacks the LLVM toolchain or bootstrap CMake" }
  let archive_path = inputs_lib.cache_require(ctx.cache, toolchain_source)?
  let toolchain_dir = install_llvm(archive_path, directory / "toolchain")?
  let report = verify_toolchain(toolchain_dir, ctx.target, ctx.work)?
  common.write_json_sorted(directory / "toolchain.json", report)?
  let sdk_root = sdk()?
  common.write_json_sorted(directory / "sdk.json", sdk_root)?
  let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(ctx.cache, bootstrap_source)?, directory / "bootstrap-cmake")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "bootstrap CMake archive has an invalid layout"
  }
  let binary = entries[0].path / "CMake.app/Contents/bin/cmake"
  if !common.is_file(binary) {
    fail f"{binary}: missing"
  }
  let version = rust_lib.rust_run([binary.display(), "--version"], directory, common.current_environment()?)?
  let first = version.split(separator: "\n")[0]
  if first != f"cmake version {BOOTSTRAP_CMAKE_VERSION}" {
    fail f"bootstrap CMake is {first}"
  }
  var record: Map[Any] = {}
  record = record.set("path", binary.display())
  record = record.set("version", first)
  common.write_json_sorted(directory / "bootstrap-cmake.json", record)?
  Ok(())
}

## Prepare the macOS toolchain, SDK and bootstrap CMake.
export proc prepare(
  target: targets_lib.Target,
  cache: inputs_lib.Cache,
  sources: List[locks.Input],
  root: Path,
  work: Path,
) -> Result[Path, Error] {
  require_host(target)?
  var toolchain_item: locks.Input? = null
  var bootstrap_item: locks.Input? = null
  for item in sources {
    if item.target != "all" and item.target != target.triple { continue }
    if item.name == f"llvm-toolchain-{target.machine}" { toolchain_item = item }
    if item.name == "cmake-bootstrap-darwin" { bootstrap_item = item }
  }
  if toolchain_item == null or bootstrap_item == null {
    fail f"{target.triple}: source lock lacks the LLVM toolchain or bootstrap CMake"
  }
  let sdk_root = sdk()?
  let sdk_path = match sdk_root.get("path") ?? null { text is Str => text, else => "" }
  let sdk_version = match sdk_root.get("version") ?? null { text is Str => text, else => "" }
  let lock_value = match json.decode((root / "bootstrap.lock.json").read_text()?) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  let lock_fields = lock_value.require(Map[Any])?
  let macos_lock = match lock_fields.get("macos_toolchain") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  let minimum = match macos_lock.get("sdk_minimum_version") ?? null { text is Str => text, else => "" }
  if minimum != "" {
    let floor_parts = minimum.split(separator: ".")
    let found_parts = sdk_version.split(separator: ".")
    let floor_major = floor_parts[0].parse_int() ?? 0
    let floor_minor = if floor_parts.len() > 1 { floor_parts[1].parse_int() ?? 0 } else { 0 }
    let found_major = found_parts[0].parse_int() ?? 0
    let found_minor = if found_parts.len() > 1 { found_parts[1].parse_int() ?? 0 } else { 0 }
    if found_major < floor_major or (found_major == floor_major and found_minor < floor_minor) {
      fail f"SDK {sdk_version} is below the locked minimum {minimum}"
    }
  }
  let tc = if let found = toolchain_item {
    found
  } else {
    fail f"{target.triple}: source lock lacks the LLVM toolchain or bootstrap CMake"
  }
  let bs = if let found = bootstrap_item {
    found
  } else {
    fail f"{target.triple}: source lock lacks the LLVM toolchain or bootstrap CMake"
  }
  var inputs: Map[Str] = {}
  inputs = inputs.set("toolchain", tc.sha256)
  inputs = inputs.set("bootstrap-cmake", bs.sha256)
  inputs = inputs.set("sdk-version", common.identity_text(sdk_version))
  inputs = inputs.set("sdk-path", common.identity_text(sdk_path))
  inputs = inputs.set("sdk-minimum", common.identity_text(minimum))
  inputs = inputs.set("controller", controller_digest(root)?)
  let phases = phases_lib.PhaseCache(root: phases_root(root, target))
  let context = PrepareContext(cache:, sources:, root:, work:, target:, minimum:)
  let action: phases_lib.PhaseAction = prepare_action
  let result = phases_lib.phase_run(phases, "prepare", inputs, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"prepare {state} at {result.directory} ({result.fingerprint[0..16]})"
  Ok(result.directory)
}

type VendorRustlsContext = {cache: inputs_lib.Cache, source: locks.Input, patch: Path, root: Path, work: Path}

proc vendor_rustls_context(
  target: targets_lib.Target,
  cache: inputs_lib.Cache,
  lock: inputs_lib.BootstrapLock,
  root: Path,
  work: Path,
  source: locks.Input,
) -> Result[VendorPair, Error] {
  var components: List[locks.Input] = []
  var names: Set[Str] = set.empty()
  for item in inputs_lib.bootstrap_inputs(lock, target.triple) {
    if item.name in ["cargo", "rustc", "rust-std", "rust-src"] {
      components += [item]
      names = names.add(item.name)
    }
  }
  if names.to_list().len() != 4 {
    fail f"{target.triple}: bootstrap lock lacks the Rust component set"
  }
  let rust_root = root / ".work/rust" / target.triple
  let tools = rust_lib.install_tools(cache, components, rust_root, work)?
  let vendored = rust_lib.vendor(cache, components, source, root / "patches/rustls-ffi/0001-graviola-provider.patch", rust_root, work)?
  Ok(VendorPair(tools:, vendored:))
}

type DarwinRustContext = {
  tools: Path, vendored: Path, target: targets_lib.Target, rust_root: Path, work: Path,
  prepared: Path, sdk_path: Str,
}

proc darwin_rust_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is DarwinRustContext => value
    else => { fail "invalid Rustls context" }
  }
  let projects = fs.children(ctx.vendored / "source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let project = directory / "source"
  let _ = fs.copy_tree(projects[0].path, project, follow_symlinks: true)?
  let cargo_home = directory / "cargo"
  cargo_home.mkdir()?
  rust_lib.cargo_config(cargo_home, ctx.vendored)?
  let binaries = ctx.prepared / "toolchain/bin"
  var env_map = rust_lib.rust_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", ctx.work.display())
  env_map = common.environment_set(env_map, "CARGO_HOME", cargo_home.display())
  env_map = common.environment_set(env_map, "CARGO_TARGET_DIR", (directory / "target").display())
  env_map = common.environment_set(env_map, "RUSTC", (ctx.tools / "bin/rustc").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  let cpu_flags = ctx.target.cpu_rustflags.join(separator: " ")
  let rustflags = f"--remap-path-prefix={ctx.rust_root.display()}=/rust {cpu_flags}"
  env_map = common.environment_set(env_map, "RUSTFLAGS", rustflags)
  env_map = common.environment_set(env_map, "MACOSX_DEPLOYMENT_TARGET", ctx.target.deployment_target)
  env_map = common.environment_set(env_map, "SDKROOT", ctx.sdk_path)
  let inherited_path = common.environment_text(env_map, "PATH")
  let tools_bin = (ctx.tools / "bin").display()
  let binaries_text = binaries.display()
  env_map = common.environment_set(env_map, "PATH", f"{tools_bin}:{binaries_text}:{inherited_path}")
  let normalized = ctx.target.triple.upper().replace("-", with: "_")
  env_map = common.environment_set(env_map, f"CARGO_TARGET_{normalized}_LINKER", (binaries / "clang").display())
  let _ = rust_lib.rust_run([
    (ctx.tools / "bin/cargo").display(), "build", "--release", "--offline", "--frozen",
    "--target", ctx.target.triple, "--no-default-features", "--features", "graviola",
  ], project, env_map)?
  let archive_path = directory / "target" / ctx.target.triple / "release/librustls_ffi.a"
  if !common.is_file(archive_path) {
    fail "Rustls static archive was not produced"
  }
  let symbols = rust_lib.rust_run([(binaries / "llvm-nm").display(), "-g", archive_path.display()], directory, env_map)?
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

## Build the macOS Rustls static library.
export proc build_rustls(
  target: targets_lib.Target,
  cache: inputs_lib.Cache,
  lock: inputs_lib.BootstrapLock,
  root: Path,
  work: Path,
  prepared: Path,
  source: locks.Input,
) -> Result[Path, Error] {
  let vendored_pair = vendor_rustls_context(target, cache, lock, root, work, source)?
  let rust_root = root / ".work/rust" / target.triple
  var inputs: Map[Str] = {}
  inputs = inputs.set("tools", rust_lib.phase_digest(rust_root / "phases/tools")?)
  inputs = inputs.set("vendor", rust_lib.phase_digest(vendored_pair.vendored)?)
  inputs = inputs.set("prepare", rust_lib.phase_digest(prepared)?)
  inputs = inputs.set("implementation", common.digest_file(root / "scripts/rust_lib.xsh")?.sha256)
  let sdk_root = sdk()?
  let sdk_path = match sdk_root.get("path") ?? null { text is Str => text, else => "" }
  let phases = phases_lib.PhaseCache(root: rust_root / "phases")
  let context = DarwinRustContext(tools: vendored_pair.tools, vendored: vendored_pair.vendored, target:, rust_root:, work:, prepared:, sdk_path:)
  let action: phases_lib.PhaseAction = darwin_rust_action
  let result = phases_lib.phase_run(phases, "rustls", inputs, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"Rustls static library {state} at {result.directory}"
  Ok(result.directory / "target" / target.triple / "release/librustls_ffi.a")
}

type DarwinBootstrapContext = {cache: inputs_lib.Cache, ninja: locks.Input, root: Path, prepared: Path}

proc darwin_bootstrap_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is DarwinBootstrapContext => value
    else => { fail "invalid bootstrap context" }
  }
  let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(ctx.cache, ctx.ninja)?, directory / "source")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "ninja source has an invalid layout"
  }
  let bootstrap_record = match json.decode((ctx.prepared / "bootstrap-cmake.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?,
    Err(failure) => { fail failure.message }
  }
  let cmake_path = match bootstrap_record.get("path") ?? null { text is Str => text, else => "" }
  if cmake_path == "" or !common.is_file(Path(cmake_path)) {
    fail "prepared bootstrap CMake is missing"
  }
  let build = directory / "ninja-build"
  let env_map = common.current_environment()?
  let _ = rust_lib.rust_run([cmake_path, "-S", entries[0].path.display(), "-B", build.display(),
    "-DCMAKE_BUILD_TYPE=Release", "-DBUILD_TESTING=OFF"], directory, env_map)?
  let jobs = cpu.count()
  let parallel = if jobs > 0 { jobs } else { 1 }
  let _ = rust_lib.rust_run([cmake_path, "--build", build.display(), "--parallel", f"{parallel}"], directory, env_map)?
  let binary = build / "ninja"
  if !common.is_file(binary) {
    fail "ninja bootstrap did not produce a binary"
  }
  let _ = fs.copy_file(binary, directory / "ninja", overwrite: true)?
  (directory / "ninja").chmod(0o755)?
  Ok(())
}

## Build the macOS Ninja executor.
export proc bootstrap(
  target: targets_lib.Target,
  cache: inputs_lib.Cache,
  sources: List[locks.Input],
  prepared: Path,
  root: Path,
) -> Result[Path, Error] {
  var ninja_item: locks.Input? = null
  for item in sources {
    if item.name == "ninja-source" and (item.target == "all" or item.target == target.triple) {
      ninja_item = item
    }
  }
  let ninja = if let found = ninja_item { found } else { fail "source lock lacks ninja-source" }
  let prepare_record = match json.decode((prepared / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let prepare_digest = match prepare_record.get("output_digest") ?? null { text is Str => text, else => "" }
  var inputs: Map[Str] = {}
  inputs = inputs.set("prepare", prepare_digest)
  inputs = inputs.set("ninja", ninja.sha256)
  inputs = inputs.set("controller", controller_digest(root)?)
  let phases = phases_lib.PhaseCache(root: phases_root(root, target))
  let context = DarwinBootstrapContext(cache:, ninja:, root:, prepared:)
  let action: phases_lib.PhaseAction = darwin_bootstrap_action
  let result = phases_lib.phase_run(phases, "bootstrap", inputs, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"bootstrap {state} at {result.directory} ({result.fingerprint[0..16]})"
  Ok(result.directory)
}

type DarwinCmakeContext = {
  cache: inputs_lib.Cache, cmake_item: locks.Input, rustls_item: locks.Input, rustls_archive: Path,
  bootstrap_dir: Path, prepared: Path, target: targets_lib.Target, root: Path, inventory: List[inputs_lib.Patch],
  sdk_root: Map[Any],
}

proc darwin_cmake_action(directory: Path, context: Any) -> Result[Unit, Error] {
  let ctx = match context {
    value is DarwinCmakeContext => value
    else => { fail "invalid cmake context" }
  }
  let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(ctx.cache, ctx.cmake_item)?, directory / "source-input")?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() != 1 or !common.is_dir(entries[0].path) {
    fail "cmake source has an invalid layout"
  }
  let source = directory / "source"
  let _ = fs.copy_tree(entries[0].path, source, follow_symlinks: false)?
  let toolchain_dir = ctx.prepared / "toolchain"
  var env_map = common.current_environment()?
  for key in ["CFLAGS", "CXXFLAGS", "LDFLAGS", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET"] {
    env_map = common.environment_remove(env_map, key)
  }
  for entry in environment(toolchain_dir) {
    env_map = common.environment_set(env_map, entry.key, entry.value)
  }
  let sdk_path = match ctx.sdk_root.get("path") ?? null { text is Str => text, else => "" }
  env_map = common.environment_set(env_map, "SDKROOT", sdk_path)
  env_map = common.environment_set(env_map, "MACOSX_DEPLOYMENT_TARGET", ctx.target.deployment_target)
  for item in ctx.inventory {
    if item.name.starts_with("rustls-ffi/") { continue }
    let nonce = hash.sha256(random.bytes(16)?).hex()[0..12]
    let patch_file = directory / f".patch-{nonce}.patch"
    defer patch_file.remove(missing_ok: true)
    patch_file.write(item.content)?
    let _ = rust_lib.rust_run(["patch", "--batch", "--forward", "-p1", "-i", patch_file.display()], source, env_map)?
  }
  let rustls_root = parent_n(ctx.rustls_archive, 4) / "source"
  let ninja = ctx.bootstrap_dir / "ninja"
  let bootstrap_record = match json.decode((ctx.prepared / "bootstrap-cmake.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let cmake_path = match bootstrap_record.get("path") ?? null { text is Str => Path(text), else => { fail "bootstrap CMake path is missing" } }
  let file = directory / "toolchain.cmake"
  file.write(toolchain_file(toolchain_dir, ctx.sdk_root, ctx.target)?)?
  let build_tree = directory / "build"
  let source_text = source.display()
  var command: List[Str] = [
    cmake_path.display(), "-S", source_text, "-B", build_tree.display(), "-G", "Ninja",
    f"-DCMAKE_MAKE_PROGRAM={ninja.display()}", f"-DCMAKE_TOOLCHAIN_FILE={file.display()}",
    "-DCMAKE_BUILD_TYPE=Release", f"-DCMAKE_OSX_DEPLOYMENT_TARGET={ctx.target.deployment_target}",
    f"-DCMAKE_C_FLAGS_RELEASE=-O3 -DNDEBUG -ffile-prefix-map={source_text}=/usr/src/cmake",
    f"-DCMAKE_CXX_FLAGS_RELEASE=-O3 -DNDEBUG -ffile-prefix-map={source_text}=/usr/src/cmake",
    "-DBUILD_CursesDialog=OFF", "-DBUILD_QtDialog=OFF", "-DCMAKE_USE_SYSTEM_LIBRARIES=OFF",
    "-DCMake_ENABLE_DEBUGGER=ON", "-DCMAKE_USE_OPENSSL=OFF", "-DCURL_USE_RUSTLS=ON",
    "-DCURL_USE_LIBPSL=OFF", "-DCURL_CA_BUNDLE=none", "-DCURL_CA_PATH=none",
    f"-DRUSTLS_VERSION={ctx.rustls_item.version}",
    f"-DRUSTLS_INCLUDE_DIR={(rustls_root / "src").display()}",
    f"-DRUSTLS_LIBRARY={ctx.rustls_archive.display()}",
  ]
  for name in ["INFO", "MAN", "HTML", "SINGLEHTML", "LINKCHECK", "QTHELP", "LATEXPDF", "TEXT", "INCLUDE_IN_ALL"] {
    command += [f"-DSPHINX_{name}=OFF"]
  }
  let _ = rust_lib.rust_run(command, directory, env_map)?
  let count = cpu.count()
  let jobs = if count > 0 { count } else { 1 }
  let _ = rust_lib.rust_run([ninja.display(), "-C", build_tree.display(), f"-j{jobs}"], directory, env_map)?
  let executable = build_tree / "bin/cmake"
  let version_output = rust_lib.rust_run([executable.display(), "--version"], directory, env_map)?
  let first = version_output.split(separator: "\n")[0]
  if first != f"cmake version {ctx.cmake_item.version}" {
    fail f"built CMake does not report version {ctx.cmake_item.version}"
  }
  let capabilities = match json.decode(rust_lib.rust_run([executable.display(), "-E", "capabilities"], directory, env_map)?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let tls_ok = match capabilities.get("tls") ?? null { flag is Bool => flag, else => false }
  let debugger_ok = match capabilities.get("debugger") ?? null { flag is Bool => flag, else => false }
  if !tls_ok or !debugger_ok {
    fail "CMake must include TLS and the debugger"
  }
  for name in ["cmake", "ctest", "cpack"] {
    audit_lib.audit_macho(build_tree / "bin" / name, ctx.target)?
  }
  (directory / "source-version").write(ctx.cmake_item.version + "\n")?
  Ok(())
}

proc parent_n(location: Path, count: Int) -> Path {
  var current = location
  for _ in range(count) {
    current = current.parent()
  }
  current
}

## Build the macOS CMake distribution.
export proc build_cmake(
  target: targets_lib.Target,
  cache: inputs_lib.Cache,
  sources: List[locks.Input],
  root: Path,
  prepared: Path,
  rustls_archive: Path,
  bootstrap_dir: Path,
) -> Result[Path, Error] {
  var cmake_item: locks.Input? = null
  var rustls_item: locks.Input? = null
  for item in sources {
    if item.target != "all" and item.target != target.triple { continue }
    if item.name == "cmake-source" { cmake_item = item }
    if item.name == "rustls-ffi-source" { rustls_item = item }
  }
  if cmake_item == null or rustls_item == null {
    fail "source lock lacks CMake or Rustls"
  }
  let cmake_value = cmake_item
  let rustls_value = rustls_item
  let inventory = inputs_lib.verify_inventory(root / "patches")?
  let prepare_record = match json.decode((prepared / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let prepare_digest = match prepare_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let sdk_root = match json.decode((prepared / "sdk.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let phases = phases_lib.PhaseCache(root: phases_root(root, target))
  var patch_rows: List[Any] = []
  for item in inventory {
    patch_rows += [[item.name, item.sha256]]
  }
  var inputs: Map[Str] = {}
  inputs = inputs.set("prepare", prepare_digest)
  inputs = inputs.set("cmake", cmake_value.sha256)
  inputs = inputs.set("rustls", rust_lib.phase_digest(parent_n(rustls_archive, 4))?)
  inputs = inputs.set("patches", common.identity_text(common.canonical_json(patch_rows)?))
  inputs = inputs.set("controller", controller_digest(root)?)
  let context = DarwinCmakeContext(
    cache:, cmake_item: cmake_value, rustls_item: rustls_value,
    rustls_archive:, bootstrap_dir:, prepared:, target:, root:, inventory:, sdk_root:,
  )
  let action: phases_lib.PhaseAction = darwin_cmake_action
  let result = phases_lib.phase_run(phases, "cmake", inputs, context, action)?
  let state = if result.reused { "reused" } else { "built" }
  print f"cmake {state} at {result.directory} ({result.fingerprint[0..16]})"
  Ok(result.directory)
}

## Stage the macOS distribution and strip debug information.
export proc stage_distribution(
  cmake_phase: Path,
  directory: Path,
  target: targets_lib.Target,
  version: Str,
  licenses_dir: Path,
  notice: Path,
  toolchain: Path,
) -> Result[Unit, Error] {
  package_lib.stage(cmake_phase, directory, target.triple, version, licenses_dir, notice)?
  for name in ["cmake", "ctest", "cpack"] {
    audit_lib.strip_debug_macho(cmake_phase / "build/bin" / name, directory / "bin" / name, target, toolchain / "bin")?
  }
  Ok(())
}

proc darwin_rustls_closure(root: Path, target: targets_lib.Target) -> Result[RustClosure, Error] {
  let rust_root = root / ".work/rust" / target.triple
  let tools = rust_root / "phases/tools/bin"
  let vendored = rust_root / "phases/vendor"
  let projects = fs.children(vendored / "source")? |> collect()
  if projects.len() != 1 or !common.is_dir(projects[0].path) {
    fail "vendored Rustls source has an invalid layout"
  }
  let work = root / ".work/tmp"
  work.mkdir(parents: true)?
  let temporary = common.mkdtemp("cargo-tree-", work)?
  defer temporary.remove(missing_ok: true)
  rust_lib.cargo_config(temporary, vendored)?
  var env_map = rust_lib.rust_environment()?
  env_map = common.environment_set(env_map, "CARGO_HOME", temporary.display())
  env_map = common.environment_set(env_map, "TMPDIR", work.display())
  env_map = common.environment_set(env_map, "RUSTC", (tools / "rustc").display())
  env_map = common.environment_set(env_map, "RUSTC_WRAPPER", "")
  let inherited_path = common.environment_text(env_map, "PATH")
  env_map = common.environment_set(env_map, "PATH", f"{tools.display()}:{inherited_path}")
  let rustls_closure = rust_lib.rust_run([
    (tools / "cargo").display(), "tree", "--manifest-path", (projects[0].path / "Cargo.toml").display(),
    "--locked", "--offline", "--no-default-features", "--features", "graviola",
    "--target", target.triple, "-e", "normal,build", "--prefix", "none", "--format", "{p}",
  ], projects[0].path, env_map)?
  let std_home = temporary / "std-home"
  std_home.mkdir()?
  var std_env = env_map
  std_env = common.environment_set(std_env, "CARGO_HOME", std_home.display())
  let std_source = rust_root / "phases/tools/lib/rustlib/src/rust/library"
  let std_closure = rust_lib.rust_run([
    (tools / "cargo").display(), "tree", "--locked", "--offline", "-p", "std",
    "--features", "panic-unwind,backtrace", "--target", target.triple,
    "-e", "normal,build", "--prefix", "none", "--format", "{p}",
  ], std_source, std_env)?
  Ok(RustClosure(rustls: rustls_closure, std: std_closure))
}

## Create the macOS distribution archive and candidate record.
export proc package_archive(
  target: targets_lib.Target,
  root: Path,
  stage_phase: Path,
  cmake_phase: Path,
  prepared: Path,
  commit: Str,
) -> Result[Path, Error] {
  let sources_lock = inputs_lib.load_sources(root / "sources.lock.json")?
  let bootstrap_lock = inputs_lib.load_bootstrap(root / "bootstrap.lock.json")?
  var source_item: locks.Input? = null
  var toolchain_item: locks.Input? = null
  for item in sources_lock {
    if item.name == "cmake-source" { source_item = item }
    if item.name == f"llvm-toolchain-{target.machine}" { toolchain_item = item }
  }
  let source = if let found = source_item { found } else { fail "source lock lacks cmake-source" }
  let toolchain = if let found = toolchain_item { found } else { fail f"source lock lacks llvm-toolchain-{target.machine}" }
  let cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let source_archive = inputs_lib.cache_require(cache, source)?
  let entries = match archive.list(source_archive, .Tar, compression: .Gzip) {
    Ok(listing) => listing |> collect()
    Err(failure) => { fail f"{source_archive}: {failure.message}" }
  }
  if entries.len() == 0 {
    fail "cmake source archive is empty"
  }
  let epoch = entries[0].modified ?? 0
  let cmake_record = match json.decode((cmake_phase / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail "built CMake phase record is missing" }
  }
  let stage_record = match json.decode((stage_phase / "phase.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail "staged CMake phase record is missing" }
  }
  let cmake_digest = match cmake_record.get("output_digest") ?? null { text is Str => text, else => "" }
  let stage_digest = match stage_record.get("output_digest") ?? null { text is Str => text, else => "" }
  if common.exists(cmake_phase / "state.json") or common.tree_digest(cmake_phase, exclude: ["phase.json", "state.json"])? != cmake_digest {
    fail "built CMake no longer matches its phase record"
  }
  let stage_inputs = match stage_record.get("inputs") ?? null {
    fields is Map[Any] => fields
    else => {
      var empty: Map[Any] = {}
      empty
    }
  }
  if common.exists(stage_phase / "state.json") or (stage_inputs.get("cmake") ?? null) != cmake_digest
    or common.tree_digest(stage_phase, exclude: ["phase.json", "state.json"])? != stage_digest {
    fail "staged CMake no longer matches its phase record"
  }
  let cache_text = (cmake_phase / "build/CMakeCache.txt").read_text()?
  let cache_lines = cache_text.split(separator: "\n")
  let flag_names = [
    "CMAKE_C_FLAGS", "CMAKE_C_FLAGS_RELEASE", "CMAKE_CXX_FLAGS", "CMAKE_CXX_FLAGS_RELEASE",
    "CMAKE_EXE_LINKER_FLAGS", "CMAKE_OSX_DEPLOYMENT_TARGET", "CMAKE_OSX_SYSROOT",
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
  var missing_flags: List[Str] = []
  for name in flag_names {
    if !(name in present) {
      missing_flags += [name]
    }
  }
  if missing_flags.len() > 0 {
    let listed = missing_flags |> sort |> collect()
    let listed_text = listed.join(separator: ", ")
    fail f"built CMake cache lacks flags: {listed_text}"
  }
  let toolchain_report = match json.decode((prepared / "toolchain.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(_) => { fail "toolchain report is invalid" }
  }
  let compiler = match toolchain_report.get("clang") ?? null { text is Str => text, else => "" }
  let inventory = inputs_lib.verify_inventory(root / "patches")?
  var patch_rows: List[Any] = []
  for item in inventory {
    patch_rows += [[item.name, item.sha256]]
  }
  let patch_identity = common.identity_text(common.canonical_json(patch_rows)?)
  let closures = darwin_rustls_closure(root, target)?
  cmake_lib.verify_license_closure(closures.rustls, closures.std, root / "licenses")?
  let darwin_names = [
    "cmake-source", "rustls-ffi-source", "ninja-source", "cmake-bootstrap-darwin",
    f"llvm-toolchain-{target.machine}",
  ]
  var build_inputs: List[Any] = []
  for item in sources_lock {
    if item.name in darwin_names and (item.role ?? "") in ["source", "build-source"] {
      var entry: Map[Any] = {}
      entry = entry.set("name", item.name)
      entry = entry.set("version", item.version)
      entry = entry.set("sha256", item.sha256)
      build_inputs += [entry]
    }
  }
  for item in inputs_lib.bootstrap_inputs(bootstrap_lock, target.triple) {
    var entry: Map[Any] = {}
    entry = entry.set("name", item.name)
    entry = entry.set("version", item.version)
    entry = entry.set("sha256", item.sha256)
    build_inputs += [entry]
  }
  var source_meta: Map[Any] = {}
  source_meta = source_meta.set("version", source.version)
  source_meta = source_meta.set("sha256", source.sha256)
  source_meta = source_meta.set("commit", commit)
  source_meta = source_meta.set("patch_set", patch_identity)
  var target_meta: Map[Any] = {}
  target_meta = target_meta.set("triple", target.triple)
  target_meta = target_meta.set("cpu_baseline", target.cpu_baseline)
  target_meta = target_meta.set("deployment_target", target.deployment_target)
  var toolchain_meta: Map[Any] = {}
  toolchain_meta = toolchain_meta.set("version", toolchain.version)
  toolchain_meta = toolchain_meta.set("sha256", toolchain.sha256)
  toolchain_meta = toolchain_meta.set("compiler", compiler)
  var dependencies_meta: Map[Any] = {}
  dependencies_meta = dependencies_meta.set("native", "Mach-O audit: system libraries only, no RPATH, deployment floor enforced")
  dependencies_meta = dependencies_meta.set("rustls", closures.rustls.split(separator: "\n"))
  dependencies_meta = dependencies_meta.set("rust_std", closures.std.split(separator: "\n"))
  dependencies_meta = dependencies_meta.set("build_inputs", build_inputs)
  var build_meta: Map[Any] = {}
  build_meta = build_meta.set("mode", "qualification")
  build_meta = build_meta.set("network", "host")
  build_meta = build_meta.set("isolation", "native macOS host; fetch is the only networked step")
  var metadata: Map[Any] = {}
  metadata = metadata.set("schema_version", 1)
  metadata = metadata.set("source", source_meta)
  metadata = metadata.set("target", target_meta)
  metadata = metadata.set("toolchain", toolchain_meta)
  metadata = metadata.set("flags", flags)
  metadata = metadata.set("dependencies", dependencies_meta)
  metadata = metadata.set("build", build_meta)
  metadata = metadata.set("macho_audit", "passed")
  let destination = root / ".work/artifacts" / target.triple / f"cmake-{source.version}-{target.triple}.tar.xz"
  package_lib.create(stage_phase, destination, metadata, epoch)?
  let _ = package_lib.inspect_package(destination)?
  let sha256 = common.sha256_file(destination)?
  var candidate_record: Map[Any] = {}
  candidate_record = candidate_record.set("archive", destination.name())
  candidate_record = candidate_record.set("sha256", sha256)
  candidate_record = candidate_record.set("size", fs.stat(destination, follow_symlinks: true)?.size)
  candidate_record = candidate_record.set("commit", commit)
  common.write_json_sorted(destination.parent() / "candidate.json", candidate_record)?
  print f"package: {destination} ({sha256})"
  Ok(destination)
}

## The expected macOS archive path for an artifact version.
export proc archive_path(root: Path, target: targets_lib.Target) -> Result[Path, Error] {
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  for item in sources {
    if item.name == "cmake-source" {
      return Ok(root / ".work/artifacts" / target.triple / f"cmake-{item.version}-{target.triple}.tar.xz")
    }
  }
  fail "source lock lacks cmake-source"
}

## Read and validate a macOS candidate record.
export proc candidate(root: Path, target: targets_lib.Target) -> Result[CandidateResult, Error] {
  let archive_file = archive_path(root, target)?
  let record_path = archive_file.parent() / "candidate.json"
  let record = match json.decode(record_path.read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail f"candidate record is missing or invalid: {failure.message}" }
  }
  let archive_name = match record.get("archive") ?? null { text is Str => text, else => "" }
  let sha256 = match record.get("sha256") ?? null { text is Str => text, else => "" }
  let size = match record.get("size") ?? null { number is Int => number, else => -1 }
  if !common.is_file(archive_file) or archive_name != archive_file.name()
    or size != fs.stat(archive_file, follow_symlinks: true)?.size {
    fail "candidate record does not match the archive"
  }
  if common.sha256_file(archive_file)? != sha256 {
    fail "candidate archive has been modified"
  }
  Ok(CandidateResult(archive: archive_file, record:))
}

type DarwinQualifyContext = {root: Path, target: targets_lib.Target, version: Str}

proc darwin_qualify_action(tree: Path, context: Any) -> Result[Any, Error] {
  let ctx = match context {
    value is DarwinQualifyContext => value
    else => { fail "invalid qualify context" }
  }
  let size_budgets = benchmark_lib.read_budgets(ctx.root / "release-budgets.json")?
  let sizes = benchmark_lib.check_size(size_budgets, ctx.target.triple, tree, tree.parent() / "artifact.tar.xz")?
  print f"size budgets passed: {json.encode(sizes)?}"
  let report = audit_lib.verify_macho_prefix(tree / "usr", ctx.target, ctx.version, null, tree.parent() / "verify")?
  var result: Map[Any] = {}
  result = result.set("basic", "passed")
  result = result.set("macho_audit", "passed")
  result = result.set("hello", report.get("hello") ?? null)
  result = result.set("sizes", sizes)
  Ok(result)
}

## Qualify a macOS candidate archive into the generation store.
export proc qualify(root: Path, target: targets_lib.Target) -> Result[Path, Error] {
  require_host(target)?
  let found = candidate(root, target)?
  let archive_file = found.archive
  let sha256 = match found.record.get("sha256") ?? null { text is Str => text, else => { fail "candidate record has no sha256" } }
  var version = ""
  for item in inputs_lib.load_sources(root / "sources.lock.json")? {
    if item.name == "cmake-source" { version = item.version }
  }
  let size_budgets = benchmark_lib.read_budgets(root / "release-budgets.json")?
  let context = DarwinQualifyContext(root:, target:, version:)
  let action: phases_lib.QualifyAction = darwin_qualify_action
  let generation = phases_lib.qualify_generation(root / ".work/generations" / target.triple, archive_file, sha256, context, action)?
  print f"qualified generation: {generation}"
  Ok(generation)
}

proc measure(command: List[Str], cwd: Path, env_map: Map[Bytes]) -> Result[Map[Any], Error] {
  let before_avg = unix.load_average()?.one
  let scratch = fs.tempdir()?
  let output = scratch.host_path()? / "output"
  let started = time.monotonic()?
  let measured = match benchmark_lib.measure_process(command, cwd, env_map, output) {
    Ok(value) => value
    Err(failure) => {
      let text = match output.read_text() {
        Ok(value) => value
        Err(_) => ""
      }
      fail f"measurement failed: {command[0]}\n{common.tail_text(text, 4000)}"
    }
  }
  let elapsed = time.monotonic()?
  let duration = (elapsed - started).float() / 1000000000.0
  let after_avg = unix.load_average()?.one
  if measured.returncode != 0 {
    let text = match output.read_text() {
      Ok(value) => value
      Err(_) => ""
    }
    fail f"measurement failed ({measured.returncode}): {command[0]}\n{common.tail_text(text, 4000)}"
  }
  var record: Map[Any] = {}
  record = record.set("seconds", duration)
  record = record.set("cpu_seconds", measured.cpu_seconds)
  record = record.set("max_rss_kib", measured.max_rss_kib)
  record = record.set("exit_code", measured.returncode)
  record = record.set("load_before", before_avg)
  record = record.set("load_after", after_avg)
  Ok(record)
}

## Measure the macOS benchmark workloads against the committed budgets.
export proc benchmark(root: Path, target: targets_lib.Target, repetitions: Int = 5) -> Result[Unit, Error] {
  require_host(target)?
  if repetitions < 5 {
    fail "memory baseline requires at least five repetitions"
  }
  let active = root / ".work/generations" / target.triple / "active"
  if !common.is_symlink(active) {
    fail "qualify a candidate before benchmarking"
  }
  let resolved = match active.resolve() { Ok(value) => value, Err(failure) => { fail failure.message } }
  let generation = resolved.parent()
  let archive_file = generation / "artifact.tar.xz"
  let results = match json.decode((generation / "results.json").read_text()?) {
    Ok(value) => value.require(Map[Any])?
    Err(failure) => { fail failure.message }
  }
  let archive_sha256 = common.sha256_file(archive_file)?
  let results_sha = match results.get("archive_sha256") ?? null { text is Str => text, else => "" }
  let archive_size = fs.stat(archive_file, follow_symlinks: true)?.size
  if results_sha != archive_sha256 or (match results.get("archive_size") ?? null { number is Int => number, else => -1 }) != archive_size {
    fail "qualified archive digest or size does not match results"
  }
  let budget_path = root / "release-budgets.json"
  let budget_document = benchmark_lib.read_budgets(budget_path)?
  let budget_digest = common.sha256_file(budget_path)?
  let _ = benchmark_lib.validate_memory_source(budget_document, target.triple, archive_sha256, archive_size)?
  let extract_root = root / ".work/tmp/benchmark-tree"
  extract_root.remove(missing_ok: true)?
  let tree_root = inputs_lib.safe_extract(archive_file, extract_root)?
  let tree = tree_root / "usr"
  let cmake = tree / "bin/cmake"
  let ninja = phases_root(root, target) / "bootstrap/ninja"
  if !common.is_file(ninja) {
    fail "bootstrap phase lacks the ninja executor"
  }
  let sources = inputs_lib.load_sources(root / "sources.lock.json")?
  let input_cache = inputs_lib.Cache(root: root / ".work/cache", offline: true)
  let scratch = common.mkdtemp("darwin-bench-", root / ".work/tmp")?
  defer scratch.remove(missing_ok: true)
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "TMPDIR", scratch.display())
  let python_text = match common.which("python3") { Ok(value) => value ?? "python3", Err(_) => "python3" }
  var records: List[Map[Any]] = []
  let workloads = [
    {name: "fmt", input_name: "fmt-source", subdirectory: "", options: ["-DFMT_TEST=OFF", "-DFMT_DOC=OFF"]},
    {name: "zstd", input_name: "zstd-source", subdirectory: "build/cmake", options: ["-DZSTD_BUILD_PROGRAMS=ON", "-DZSTD_BUILD_SHARED=OFF"]},
    {name: "libjpeg-turbo", input_name: "libjpeg-turbo-source", subdirectory: "", options: ["-DWITH_SIMD=OFF", "-DENABLE_SHARED=OFF"]},
    {name: "llvm-clang", input_name: "llvm-project-source", subdirectory: "llvm", options: ["-DLLVM_ENABLE_PROJECTS=clang", f"-DPython3_EXECUTABLE={python_text}"]},
  ]
  for workload in workloads {
    var item: locks.Input? = null
    for source_item in sources {
      if source_item.name == workload.input_name { item = source_item }
    }
    let found = if let value = item { value } else { fail f"source lock lacks {workload.input_name}" }
    let extracted = inputs_lib.safe_extract(inputs_lib.cache_require(input_cache, found)?, scratch / workload.input_name)?
    let entries = fs.children(extracted)? |> collect()
    if entries.len() != 1 or !common.is_dir(entries[0].path) {
      fail f"{workload.input_name}: invalid source layout"
    }
    let source = if workload.subdirectory == "" { entries[0].path } else { entries[0].path / workload.subdirectory }
    let workdir = scratch / workload.name
    workdir.mkdir(parents: true)?
    let build = workdir / "build"
    var command: List[Str] = [
      cmake.display(), "-S", source.display(), "-B", build.display(), "-G", "Ninja",
      f"-DCMAKE_MAKE_PROGRAM={ninja.display()}", "-DCMAKE_BUILD_TYPE=Release",
    ]
    command += workload.options
    for iteration in range(repetitions) {
      build.remove(missing_ok: true)?
      print f"{workload.name}: repetition {iteration + 1}/{repetitions}"
      let measured = measure(command, workdir, env_map)?
      var record = measured
      record = record.set("variant", "product")
      record = record.set("workload", workload.name)
      record = record.set("scenario", "initial")
      record = record.set("iteration", iteration)
      records += [record]
    }
  }
  if common.sha256_file(archive_file)? != archive_sha256 or common.sha256_file(budget_path)? != budget_digest {
    fail "benchmark inputs changed during measurement"
  }
  let applied = match benchmark_lib.apply_memory(budget_document, target.triple, archive_sha256, archive_size, records) {
    Ok(value) => value
    Err(failure) => { fail failure.message }
  }
  if applied.initialized {
    common.write_json_sorted(budget_path, applied.document)?
    print f"memory baseline established for {target.triple}; review and commit the budget"
  } else {
    let evidence = benchmark_lib.release_evidence(applied.document, target.triple, archive_sha256, archive_size, budget_digest, repetitions, records)?
    let results_dir = root / ".work/benchmark-results"
    results_dir.mkdir(parents: true)?
    common.write_json_sorted(results_dir / f"{target.triple}.json", evidence)?
    print f"size and memory budgets passed for {target.triple}; existing baseline retained"
  }
  Ok(())
}
