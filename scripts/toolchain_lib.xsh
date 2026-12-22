##! Pinned LLVM/musl toolchain installation and sysroot construction.

use common
use hashing
use inputs_lib
use regex
use targets_lib

## The required clang version line.
export const CLANG_VERSION = "clang version 23.1.5"
## The required ld.lld version.
export const LLD_VERSION = "LLD 23.1.5"
## The locked LLVM release name.
export const LLVM_RELEASE = "llvm-musl-23.1.5-dc0d9b9"
## The GitHub release target commit recorded in provenance.
export const RELEASE_TARGET_COMMIT = "dc0d9b96ab4c5ddb11e308303e0129a559f2235d"
## Every tool the pinned toolchain ships.
export const TOOLS = [
  "clang", "clang++", "ld.lld", "llvm-ar", "llvm-ranlib", "llvm-nm",
  "llvm-strip", "llvm-objcopy", "llvm-objdump", "llvm-readelf",
]
## Tools that may not be shadowed on PATH.
export const PATH_CHECKED = ["clang", "clang++", "ld.lld", "llvm-ar"]

## Install a verified toolchain archive.
export proc install(archive: Path, destination: Path) -> Result[Path, Error] {
  if common.exists(destination) {
    fail f"{destination}: already exists"
  }
  let staging = destination.parent() / f".{destination.name()}.extract"
  staging.remove(missing_ok: true)?
  defer staging.remove(missing_ok: true)
  let extracted = inputs_lib.safe_extract(archive, staging)?
  let entries = fs.children(extracted)? |> collect()
  if entries.len() == 1 and common.is_dir(entries[0].path) {
    entries[0].path.rename(to: destination)?
  } else {
    staging.rename(to: destination)?
  }
  Ok(destination)
}

proc tool_run(command: List[Str], env_map: Map[Bytes]?) -> Result[Str, Error] {
  let result = match common.attempt(command, env_map:, timeout_ms: 60000) {
    Ok(value) => value
    Err(failure) => { fail f"{command[0]}: cannot execute: {failure.message}" }
  }
  if result.code != 0 {
    fail f"{command[0]}: exit {result.code}: {result.stderr.trim()}"
  }
  Ok(result.stdout)
}

proc first_line(text: Str) -> Str {
  let lines = text.split(separator: "\n")
  if lines.len() == 0 { "" } else { lines[0] }
}

proc strictly_within(child: Path, parent: Path) -> Bool {
  let child_text = child.display()
  let parent_text = parent.display()
  if parent_text == "/" {
    return child_text != "/" and child_text.starts_with("/")
  }
  child_text.starts_with(parent_text + "/")
}

proc path_environment(env_map: Map[Bytes]?) -> Result[Str, Error] {
  if let value = env_map {
    Ok(common.environment_text(value, "PATH"))
  } else {
    env.get_or("PATH", "")?
  }
}

## Verify the toolchain layout, versions and PATH shadowing.
export proc verify(toolchain: Path, target: targets_lib.Target, environ: Map[Bytes]? = null) -> Result[Map[Any], Error] {
  let environment = match environ {
    null => common.current_environment()?
    value => value
  }
  let bin_directory = toolchain / "bin"
  if !common.is_dir(bin_directory) {
    fail f"{toolchain}: missing bin directory"
  }
  var report: Map[Any] = {}
  for name in TOOLS {
    let location = bin_directory / name
    if !common.is_file(location) {
      fail f"{location}: missing"
    }
    if !common.is_executable(location) {
      fail f"{location}: not executable"
    }
    let resolved = match location.resolve() {
      Ok(value) => value
      Err(failure) => { fail f"{location}: {failure.message}" }
    }
    let toolchain_resolved = match toolchain.resolve() {
      Ok(value) => value
      Err(failure) => { fail f"{toolchain}: {failure.message}" }
    }
    if !strictly_within(resolved, toolchain_resolved) {
      fail f"{location}: resolves outside {toolchain} ({resolved})"
    }
    report = report.set(name, resolved.display())
  }
  let clang_output = tool_run([(bin_directory / "clang").display(), "--version"], environment)?
  let clang_first = first_line(clang_output)
  if clang_first != CLANG_VERSION {
    fail f"clang version {clang_first} != {CLANG_VERSION}"
  }
  let lld_output = tool_run([(bin_directory / "ld.lld").display(), "--version"], environment)?
  let lld_first = first_line(lld_output)
  if lld_first != f"{LLD_VERSION} (compatible with GNU linkers)" {
    fail f"ld.lld version {lld_first} != {LLD_VERSION}"
  }
  let search = path_environment(environment)?
  for name in PATH_CHECKED {
    let found = match common.which(name, search) {
      Ok(value) => value
      Err(failure) => { fail failure.message }
    }
    if let location = found {
      let resolved = match Path(location).resolve() {
        Ok(value) => value
        Err(failure) => { fail f"{location}: {failure.message}" }
      }
      let toolchain_resolved = toolchain.resolve()?
      if !strictly_within(resolved, toolchain_resolved) {
        fail f"{name} resolves outside the pinned toolchain: {resolved}"
      }
    }
  }
  var result: Map[Any] = {}
  result = result.set("release", LLVM_RELEASE)
  result = result.set("release_target_commit", RELEASE_TARGET_COMMIT)
  result = result.set("clang", clang_first)
  result = result.set("lld", lld_first)
  result = result.set("target", target.triple)
  result = result.set("tools", report)
  Ok(result)
}

## Compiler and linker flags for one target and sysroot.
export pure flags(target: targets_lib.Target, sysroot: Path) -> List[Str] {
  var result: List[Str] = [f"--target={target.triple}", f"--sysroot={sysroot.display()}"]
  result += target.cpu_cflags
  result += ["-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=libunwind"]
  result
}

## C++ compiler flags including the standard library selection.
export pure cxx_flags(target: targets_lib.Target, sysroot: Path) -> List[Str] {
  var result = flags(target, sysroot)
  result += ["-stdlib=libc++"]
  result
}

## The explicit compiler tool environment variables for a toolchain.
export pure environment(toolchain: Path, target: targets_lib.Target) -> Map[Str] {
  let bin_directory = toolchain / "bin"
  var result: Map[Str] = {}
  result = result.set("CC", (bin_directory / "clang").display())
  result = result.set("CXX", (bin_directory / "clang++").display())
  result = result.set("AR", (bin_directory / "llvm-ar").display())
  result = result.set("RANLIB", (bin_directory / "llvm-ranlib").display())
  result = result.set("NM", (bin_directory / "llvm-nm").display())
  result = result.set("STRIP", (bin_directory / "llvm-strip").display())
  result = result.set("OBJCOPY", (bin_directory / "llvm-objcopy").display())
  result = result.set("READELF", (bin_directory / "llvm-readelf").display())
  result = result.set("TARGET", target.triple)
  result
}

proc sysroot_run(command: List[Str], cwd: Path, env_map: Map[Bytes]) -> Result[Unit, Error] {
  let result = match common.attempt(command, cwd:, env_map:, timeout_ms: 1800000) {
    Ok(value) => value
    Err(failure) => { fail f"{common.shell_join(command)} failed: {failure.message}" }
  }
  if result.code != 0 {
    fail f"{common.shell_join(command)} failed ({result.code}):\n{common.tail_text(result.stdout, 4000)}\n{common.tail_text(result.stderr, 4000)}"
  }
  Ok(())
}

## The ELF machine number of a file.
export proc elf_machine(location: Path) -> Result[Int, Error] {
  let data = match location.read_prefix(20) {
    Ok(value) => value
    Err(_) => { fail f"{location}: not an ELF file" }
  }
  let magic = bytes.from_ints([127, 69, 76, 70])?
  if data.len() < 20 or data.slice(0, 4) != magic {
    fail f"{location}: not an ELF file"
  }
  let order = if data.byte_at(5) == 1 { "little" } else { "big" }
  if order == "little" {
    Ok(bytes.unpack_le(data, 2, offset: 18)?)
  } else {
    Ok(bytes.unpack_be(data, 2, offset: 18)?)
  }
}

## Verify the ELF machine of a file matches the target.
export proc check_machine(location: Path, target: targets_lib.Target) -> Result[Unit, Error] {
  let found = elf_machine(location)?
  if found != target.elf_machine {
    fail f"{location}: e_machine {found} != {target.elf_machine} for {target.triple}"
  }
  Ok(())
}

proc readelf(toolchain: Path, arguments: List[Str]) -> Result[Str, Error] {
  var command: List[Str] = [(toolchain / "bin" / "llvm-readelf").display()]
  command += arguments
  let result = match common.attempt(command, timeout_ms: 60000) {
    Ok(value) => value
    Err(failure) => {
      let joined = arguments.join(separator: " ")
      fail f"llvm-readelf {joined}: {failure.message}"
    }
  }
  if result.code != 0 {
    let joined = arguments.join(separator: " ")
    fail f"llvm-readelf {joined}: {result.stderr.trim()}"
  }
  Ok(result.stdout)
}

proc soname_of(toolchain: Path, location: Path) -> Result[Str, Error] {
  let output = readelf(toolchain, ["-d", location.display()])?
  let pattern = regex.compile(r"\(SONAME\)\s+Library soname: \[([^\]]+)\]")?
  let captures = pattern.captures(output)
  if captures.len() < 2 {
    fail f"{location}: no SONAME"
  }
  Ok(captures[1])
}

proc comment_of(toolchain: Path, location: Path) -> Result[List[Str], Error] {
  let output = readelf(toolchain, ["-p", ".comment", location.display()])?
  var result: List[Str] = []
  for line in output.split(separator: "\n") {
    let found = line.find("] ")
    if found != null {
      result += [line.byte_slice((found ?? 0) + 2).trim()]
    }
  }
  Ok(result)
}

proc sysroot_jobs() -> Int {
  let count = cpu.count()
  if count < 1 { 1 } else if count > 8 { 8 } else { count }
}

## Build the target sysroot from locked musl and header inputs.
export proc build_sysroot(
  musl_archive: Path,
  linux_headers_apk: Path,
  toolchain: Path,
  target: targets_lib.Target,
  destination: Path,
  work: Path,
) -> Result[Path, Error] {
  if common.exists(destination) {
    fail f"{destination}: already exists"
  }
  work.remove(missing_ok: true)?
  work.mkdir(parents: true)?
  let source = work / "musl"
  let _ = inputs_lib.safe_extract(musl_archive, source)?
  let entries = fs.children(source)? |> collect()
  let root = if entries.len() == 1 and common.is_dir(entries[0].path) {
    entries[0].path
  } else {
    source
  }
  let bin_directory = toolchain / "bin"
  let clang = bin_directory / "clang"
  let computed = match common.attempt([clang.display(), "-print-libgcc-file-name"], timeout_ms: 60000) {
    Ok(value) => value
    Err(failure) => { fail f"{clang}: {failure.message}" }
  }
  if computed.code != 0 {
    fail f"{clang} failed ({computed.code}): {computed.stderr.trim()}"
  }
  let libcc = computed.stdout.trim()
  if !common.is_file(Path(libcc)) {
    fail f"clang printed a missing compiler runtime: {libcc}"
  }
  var env_map = common.current_environment()?
  env_map = common.environment_set(env_map, "CC", f"{clang.display()} --target={target.triple}")
  env_map = common.environment_set(env_map, "AR", (bin_directory / "llvm-ar").display())
  env_map = common.environment_set(env_map, "RANLIB", (bin_directory / "llvm-ranlib").display())
  env_map = common.environment_set(env_map, "NM", (bin_directory / "llvm-nm").display())
  env_map = common.environment_set(env_map, "LIBCC", libcc)
  let jobs = f"{sysroot_jobs()}"
  sysroot_run([(root / "configure").display(), f"--target={target.machine}", "--prefix=/usr"], root, env_map)?
  destination.mkdir(parents: true)?
  sysroot_run(["make", f"-j{jobs}", "install-headers", f"DESTDIR={destination}"], root, env_map)?
  sysroot_run(["make", f"-j{jobs}", "lib/libc.so", f"LDFLAGS=-Wl,-soname,libc.musl-{target.machine}.so.1"], root, env_map)?
  let loader = destination / target.musl_loader[1..target.musl_loader.byte_len()]
  loader.parent().mkdir(parents: true)?
  let _ = fs.copy_file(root / "lib" / "libc.so", loader, overwrite: true)?
  loader.chmod(0o755)?
  let headers = work / "linux-headers"
  let _ = inputs_lib.safe_extract(linux_headers_apk, headers)?
  let source_headers = headers / "usr" / "include"
  if !common.is_dir(source_headers) {
    fail f"{linux_headers_apk}: no usr/include tree"
  }
  let _ = fs.copy_tree(source_headers, destination / "usr" / "include", parents: true, overwrite: true, follow_symlinks: true)?
  for required in ["stdio.h", "linux/fs.h", "asm/unistd.h"] {
    if !common.is_file(destination / "usr" / "include" / required) {
      fail f"{destination}: missing header {required}"
    }
  }
  check_machine(loader, target)?
  let expected_soname = f"libc.musl-{target.machine}.so.1"
  let found_soname = soname_of(toolchain, loader)?
  if found_soname != expected_soname {
    fail f"{loader}: SONAME {found_soname} != {expected_soname}"
  }
  let comments = comment_of(toolchain, loader)?
  let listed_comments = comments.join(separator: ", ")
  for item in comments {
    if item.starts_with("GCC:") {
      fail f"{loader}: GCC compiled into the loader: {listed_comments}"
    }
  }
  if comments.len() == 0 {
    fail f"{loader}: missing .comment provenance"
  }
  work.remove(missing_ok: true)?
  Ok(destination)
}

## Extract the absolute paths from a linker trace.
export pure trace_paths(text: Str) -> List[Str] {
  var result: List[Str] = []
  for raw_line in text.split(separator: "\n") {
    let line = raw_line.trim()
    if !line.starts_with("/") {
      continue
    }
    let paren = line.find("(")
    let path_part = if paren != null { line.byte_slice(0, paren ?? 0) } else { line }
    result += [path_part.trim()]
  }
  result
}

## Verify every link input resolved from the sysroot loader, toolchain or work dir.
export proc check_link_trace(
  trace: Str,
  toolchain: Path,
  sysroot: Path,
  work: Path,
  target: targets_lib.Target,
) -> Result[Unit, Error] {
  let toolchain_resolved = match toolchain.resolve() {
    Ok(value) => value
    Err(failure) => { fail f"{toolchain}: {failure.message}" }
  }
  let sysroot_resolved = match sysroot.resolve() {
    Ok(value) => value
    Err(failure) => { fail f"{sysroot}: {failure.message}" }
  }
  let work_resolved = match work.resolve() {
    Ok(value) => value
    Err(failure) => { fail f"{work}: {failure.message}" }
  }
  let loader = match common.resolve_loose(sysroot_resolved / target.musl_loader[1..target.musl_loader.byte_len()]) {
    Ok(value) => value
    Err(failure) => { fail f"{target.musl_loader}: {failure.message}" }
  }
  for raw in trace_paths(trace) {
    let resolved = match common.resolve_loose(Path(raw)) {
      Ok(value) => value
      Err(failure) => { fail f"cannot resolve link input {raw}: {failure.message}" }
    }
    if resolved == loader {
      continue
    }
    if strictly_within(resolved, sysroot_resolved) {
      fail f"{raw}: resolved from the sysroot"
    }
    if strictly_within(resolved, toolchain_resolved) {
      continue
    }
    if strictly_within(resolved, work_resolved) {
      continue
    }
    fail f"{raw}: resolved outside the pinned toolchain"
  }
  Ok(())
}

## Verify a built sysroot and return its loader provenance.
export proc verify_sysroot(destination: Path, target: targets_lib.Target, toolchain: Path) -> Result[Map[Any], Error] {
  let loader = destination / target.musl_loader[1..target.musl_loader.byte_len()]
  if !common.is_file(loader) {
    fail f"{loader}: missing loader"
  }
  check_machine(loader, target)?
  let comments = comment_of(toolchain, loader)?
  var comment_any: List[Any] = []
  for item in comments {
    comment_any += [item]
  }
  let digest = common.digest_file(loader)?
  var report: Map[Any] = {}
  report = report.set("root", destination.display())
  report = report.set("loader", loader.display())
  report = report.set("loader_sha256", digest.sha256)
  report = report.set("soname", soname_of(toolchain, loader)?)
  report = report.set("comment", comment_any)
  Ok(report)
}
